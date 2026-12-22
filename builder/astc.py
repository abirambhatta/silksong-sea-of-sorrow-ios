"""Optional BC -> ASTC texture conversion for iPhone GPUs without BC texture support.

This is lossy (unlike the compression step). Every texture keeps its size, mip count and
colour space; only the GPU format changes. Each converted texture is decoded again and
compared with the original, and every object that is not a converted texture must keep
its exact bytes.
"""
from pathlib import Path
from multiprocessing import Pool
import hashlib
import math
import os
import warnings

BC_BYTES = {10: 8, 12: 16, 25: 16, 26: 8, 27: 16}     # DXT1, DXT5, BC7, BC4, BC5: bytes per 4x4 block
CRUNCH = {28: 10, 29: 12}                              # DXT1Crunched, DXT5Crunched
ASTC_FORMAT = {4: 48, 5: 49, 6: 50, 8: 51, 10: 52, 12: 53}
TEXTURE_TYPES = ('Texture2D', 'Cubemap')
FALLBACK_PSNR = 35.0    # below this a texture is redone at 4x4
MIN_PSNR = 25.0
QUALITY = 60                                           # astcenc "medium"


def _contexts():
    from astc_encoder import ASTCConfig, ASTCContext, ASTCProfile
    cache = {}
    def get(block, srgb):
        key = (block, srgb)
        if key not in cache:
            profile = ASTCProfile.LDR_SRGB if srgb else ASTCProfile.LDR
            cache[key] = ASTCContext(ASTCConfig(profile, block, block, quality=QUALITY), threads=1)
        return cache[key]
    return get


def _psnr(a, b):
    import array
    x, y = array.array('B', a), array.array('B', b)
    step = max(1, len(x) // 400000)
    total = count = 0
    for i in range(0, len(x), step):
        d = x[i] - y[i]
        total += d * d
        count += 1
    return 99.0 if total == 0 else 10 * math.log10(255 * 255 / (total / count))


def _half(pixels, w, h):
    """Box-filter a BGRA image to the next mip size (only for crunched textures)."""
    from PIL import Image
    img = Image.frombytes('RGBA', (w, h), pixels)
    return img.resize((max(1, w // 2), max(1, h // 2)), Image.BOX).tobytes()


def transcode(raw, fmt, w, h, mips, images, srgb, block, encoder):
    """Returns (astc bytes, worst mip-0 PSNR), or raises ValueError if the layout is unexpected."""
    import texture2ddecoder as dec
    from astc_encoder import ASTCImage, ASTCType, ASTCSwizzle
    decode = {10: dec.decode_bc1, 12: dec.decode_bc3, 25: dec.decode_bc7, 26: dec.decode_bc4, 27: dec.decode_bc5}
    ctx = encoder(block, srgb)
    swizzle = ASTCSwizzle.from_str('bgra')
    out, worst = bytearray(), 99.0
    if fmt in CRUNCH:
        if images != 1:
            raise ValueError('crunched texture with several images')
        base = dec.unpack_unity_crunch(raw)
        bc, need = CRUNCH[fmt], ((w + 3) // 4) * ((h + 3) // 4) * BC_BYTES[CRUNCH[fmt]]
        if len(base) < need:
            raise ValueError('crunched base level too short')
        pixels = decode[bc](base[:need], w, h)
        mw, mh = w, h
        for mip in range(mips):
            if mip:
                pixels, mw, mh = _half(pixels, mw, mh), max(1, mw // 2), max(1, mh // 2)
            enc = ctx.compress(ASTCImage(ASTCType.U8, mw, mh, data=pixels), swizzle)
            if mip == 0:
                worst = min(worst, _psnr(pixels, dec.decode_astc(enc, mw, mh, block, block)))
            out += enc
        return bytes(out), worst
    sizes = [((max(1, w >> m) + 3) // 4) * ((max(1, h >> m) + 3) // 4) * BC_BYTES[fmt] for m in range(mips)]
    if sum(sizes) * images != len(raw):
        raise ValueError(f'data size {len(raw)} does not match {images}x{sum(sizes)}')
    pos = 0
    for image in range(images):
        for mip in range(mips):
            mw, mh = max(1, w >> mip), max(1, h >> mip)
            pixels = decode[fmt](raw[pos:pos + sizes[mip]], mw, mh)
            pos += sizes[mip]
            enc = ctx.compress(ASTCImage(ASTCType.U8, mw, mh, data=pixels), swizzle)
            if len(enc) != ((mw + block - 1) // block) * ((mh + block - 1) // block) * 16:
                raise RuntimeError('unexpected ASTC size')
            if mip == 0:
                worst = min(worst, _psnr(pixels, dec.decode_astc(enc, mw, mh, block, block)))
            out += enc
    return bytes(out), worst


def _write_stream(buf, offset, size, data):
    """Put converted data where the original was if it fits (zeroing the rest), else append."""
    if len(data) <= size:
        buf[offset:offset + len(data)] = data
        buf[offset + len(data):offset + size] = bytes(size - len(data))
        return offset
    start = len(buf) + (-len(buf) % 16)
    buf.extend(bytes(start - len(buf)))
    buf.extend(data)
    return start


def _convert_serialized(sf, streams, block, encoder, rows):
    """Convert BC textures of one SerializedFile. streams maps resS name -> bytearray (edited in place)."""
    originals, changed = {}, {}
    for obj in sf.objects.values():
        originals[obj.path_id] = hashlib.sha256(obj.get_raw_data()).hexdigest()
        if obj.type.name not in TEXTURE_TYPES:
            continue
        tree = obj.read_typetree()
        fmt = tree['m_TextureFormat']
        if fmt not in BC_BYTES and fmt not in CRUNCH:
            continue
        row = {'name': tree['m_Name'], 'format': fmt, 'width': tree['m_Width'], 'height': tree['m_Height'],
               'mips': tree['m_MipCount'], 'images': tree['m_ImageCount']}
        stream = tree['m_StreamData']
        if stream['size']:
            name = stream['path'].rsplit('/', 1)[-1]
            if name not in streams:
                row['skipped'] = 'stream file not found: ' + name
                rows.append(row)
                continue
            raw = bytes(streams[name][stream['offset']:stream['offset'] + stream['size']])
        else:
            raw = bytes(tree['image data'])
        used = block
        try:
            args = (raw, fmt, tree['m_Width'], tree['m_Height'], tree['m_MipCount'], tree['m_ImageCount'],
                    tree['m_ColorSpace'] == 1)
            data, quality = transcode(*args, block, encoder)
            if quality < FALLBACK_PSNR and block > 4:
                used = 4
                data, quality = transcode(*args, 4, encoder)
        except ValueError as e:
            row['skipped'] = str(e)
            rows.append(row)
            continue
        if quality < MIN_PSNR:
            raise RuntimeError(f'ASTC quality too low for {row["name"]}: {quality:.1f} dB')
        if stream['size']:
            stream['offset'] = _write_stream(streams[name], stream['offset'], stream['size'], data)
            stream['size'] = len(data)
        else:
            tree['image data'] = data
        tree['m_TextureFormat'] = ASTC_FORMAT[used]
        tree['m_CompleteImageSize'] = len(data) // tree['m_ImageCount']
        obj.save_typetree(tree)
        changed[obj.path_id] = ASTC_FORMAT[used]
        row.update(block=f'{used}x{used}', psnr=round(quality, 1), bytes_before=len(raw), bytes_after=len(data))
        rows.append(row)
    return originals, changed


def _verify(new_bytes, originals, changed, block, label):
    import UnityPy
    from UnityPy.files import SerializedFile
    from UnityPy.streams import EndianBinaryReader
    sf = SerializedFile(EndianBinaryReader(new_bytes), name=label)
    if set(sf.objects) != set(originals):
        raise RuntimeError(f'object list changed in {label}')
    for pid, obj in sf.objects.items():
        if pid in changed:
            if obj.read_typetree()['m_TextureFormat'] != changed[pid]:
                raise RuntimeError(f'converted texture not saved in {label}')
        elif hashlib.sha256(obj.get_raw_data()).hexdigest() != originals[pid]:
            raise RuntimeError(f'unrelated object changed in {label}')


def convert_bundle(path, block, unity):
    import UnityPy
    from UnityPy.files import SerializedFile
    from UnityPy.streams import EndianBinaryReader
    UnityPy.config.FALLBACK_UNITY_VERSION = unity
    encoder = _contexts()
    bundle = next(iter(UnityPy.load(str(path)).files.values()))
    streams = {}
    for name, node in bundle.files.items():
        if not isinstance(node, SerializedFile):
            streams[name] = bytearray(node.bytes if hasattr(node, 'bytes') else node.reader.bytes)
    rows, new_nodes = [], {}
    for name, node in list(bundle.files.items()):
        if isinstance(node, SerializedFile):
            originals, changed = _convert_serialized(node, streams, block, encoder, rows)
            if changed:
                data = node.save()
                _verify(data, originals, changed, block, name)
                new_nodes[name] = data
    if not new_nodes:
        return {'path': str(path), 'textures': rows}
    flags = {name: getattr(node, 'flags', 0) for name, node in bundle.files.items()}
    for name in list(bundle.files):
        data = new_nodes.get(name, bytes(streams[name]) if name in streams else None)
        if data is None:
            node = bundle.files[name]
            data = node.reader.bytes if hasattr(node, 'reader') else node.bytes
        reader = EndianBinaryReader(data)
        reader.flags = flags[name]
        bundle.files[name] = reader
    expected = {name: hashlib.sha256(r.bytes).hexdigest() for name, r in bundle.files.items()}
    candidate = path.with_suffix(path.suffix + '.astc')
    candidate.write_bytes(bundle.save(packer='lz4hc'))
    check = next(iter(UnityPy.load(str(candidate)).files.values()))
    actual = {name: hashlib.sha256(n.reader.bytes if hasattr(n, 'reader') else n.bytes).hexdigest()
              for name, n in check.files.items()}
    if actual != expected:
        candidate.unlink()
        raise RuntimeError(f'bundle did not round-trip: {path.name}')
    os.replace(candidate, path)
    return {'path': str(path), 'textures': rows}


def convert_loose(path, block, unity):
    import UnityPy
    UnityPy.config.FALLBACK_UNITY_VERSION = unity
    encoder = _contexts()
    env = UnityPy.load(str(path))
    sf = next(iter(env.files.values()))
    streams = {}
    side = path.parent / (path.name + '.resS')
    if side.exists():
        streams[side.name] = bytearray(side.read_bytes())
    rows = []
    originals, changed = _convert_serialized(sf, streams, block, encoder, rows)
    if changed:
        data = sf.save()
        _verify(data, originals, changed, block, path.name)
        for name, buf in streams.items():
            tmp = path.parent / (name + '.astc')
            tmp.write_bytes(buf)
            os.replace(tmp, path.parent / name)
        tmp = path.with_suffix(path.suffix + '.astc')
        tmp.write_bytes(data)
        os.replace(tmp, path)
    return {'path': str(path), 'textures': rows}


def _job(args):
    kind, path, block, unity = args
    warnings.simplefilter('ignore')
    return (convert_bundle if kind == 'bundle' else convert_loose)(Path(path), block, unity)


def convert(data, profile, block, report, jobs=None):
    from .common import write_json
    if block not in ASTC_FORMAT:
        raise ValueError('ASTC block size must be one of ' + ', '.join(f'{b}x{b}' for b in ASTC_FORMAT))
    loose = [p for p in sorted(data.iterdir()) if p.is_file() and p.suffix not in ('.resS', '.resource', '.json')
             and p.name.startswith(('sharedassets', 'level', 'resources.assets', 'globalgamemanagers'))]
    work = [('bundle', str(p), block, profile['unity_short']) for p in sorted(data.rglob('*.bundle'))]
    work += [('loose', str(p), block, profile['unity_short']) for p in loose]
    if (data / 'data.unity3d').exists():
        raise ValueError('ASTC conversion of a packed data.unity3d is not supported yet')
    results = []
    with Pool(jobs or max(1, (os.cpu_count() or 4) - 2)) as pool:
        for i, row in enumerate(pool.imap_unordered(_job, work, chunksize=1)):
            results.append(row)
            if (i + 1) % 50 == 0 or i + 1 == len(work):
                done = sum(1 for r in results for t in r['textures'] if 'psnr' in t)
                print(f'ASTC: {i+1}/{len(work)} files, {done} textures converted', flush=True)
    textures = [t for r in results for t in r['textures']]
    converted = [t for t in textures if 'psnr' in t]
    summary = {'block': f'{block}x{block}', 'quality': QUALITY, 'lossless': False,
               'converted': len(converted), 'skipped': [t for t in textures if 'skipped' in t],
               'worst_psnr_db': min((t['psnr'] for t in converted), default=None),
               'bytes_before': sum(t['bytes_before'] for t in converted),
               'bytes_after': sum(t['bytes_after'] for t in converted),
               'files': [r for r in results if r['textures']]}
    write_json(report, summary)
    return summary
