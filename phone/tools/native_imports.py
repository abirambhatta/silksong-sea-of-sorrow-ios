#!/usr/bin/env python3
"""Derive a phone native-import table from an original Mac app and its Mac-builder conversion.

Usage: python3 phone/tools/native_imports.py ORIGINAL.app CONVERTED_Game.app PROFILE_manifest.json OUT.json

The Mac builder (profiles/<id>/converter/tools/convert_app.py) decides per system library whether
iOS provides it or a project shim replaces it, using the iOS SDK. Rather than re-deriving that
decision, this reads both apps' load commands and records exactly what the converter changed, so
the phone reproduces the verified Mac conversion. Pure Python; never executes either app.
"""
import hashlib
import json
import struct
import sys
from pathlib import Path

LOAD_COMMANDS = {0xc, 0x18 | 0x80000000, 0x1f | 0x80000000, 0x23 | 0x80000000}  # load, weak, reexport, upward
MAGICS = (b'\xcf\xfa\xed\xfe', b'\xca\xfe\xba\xbe', b'\xca\xfe\xba\xbf')
CPU_ARM64 = 0x0100000c


def is_macho(path):
    with open(path, 'rb') as f:
        return f.read(4) in MAGICS


def arm64_slice(data):
    magic = data[:4]
    if magic == b'\xcf\xfa\xed\xfe':
        return data
    if magic in (b'\xca\xfe\xba\xbe', b'\xca\xfe\xba\xbf'):
        wide = magic == b'\xca\xfe\xba\xbf'
        count = struct.unpack_from('>I', data, 4)[0]
        stride = 32 if wide else 20
        for i in range(count):
            at = 8 + i * stride
            cpu = struct.unpack_from('>I', data, at)[0]
            if wide:
                offset, size = struct.unpack_from('>QQ', data, at + 8)
            else:
                offset, size = struct.unpack_from('>II', data, at + 8)
            if cpu == CPU_ARM64:
                return data[offset:offset + size]
    raise ValueError('no arm64 slice')


def dylibs(path):
    """Ordered dylib names from LC_LOAD_DYLIB-family commands of the arm64 slice."""
    data = arm64_slice(Path(path).read_bytes())
    if data[:4] != b'\xcf\xfa\xed\xfe' or struct.unpack_from('<I', data, 4)[0] != CPU_ARM64:
        raise ValueError(f'{path}: not a little-endian arm64 Mach-O')
    ncmds, sizeofcmds = struct.unpack_from('<II', data, 16)
    pos, end, names = 32, 32 + sizeofcmds, []
    for _ in range(ncmds):
        cmd, size = struct.unpack_from('<II', data, pos)
        if size < 8 or pos + size > end:
            raise ValueError(f'{path}: invalid load commands')
        if cmd in LOAD_COMMANDS:
            name_offset = struct.unpack_from('<I', data, pos + 8)[0]
            raw = data[pos + name_offset:pos + size]
            names.append(raw.split(b'\0', 1)[0].decode())
        pos += size
    return names


def converted_path(converted, relative, executable):
    return converted / executable if relative == 'MacOS/' + executable else converted / 'Mac/Contents' / relative


def build_table(original, converted, profile):
    contents = original / 'Contents'
    executable = profile['executable']
    omitted = profile.get('omit_plugins', [])
    aliases = {}
    for rel, old, new in profile.get('import_aliases', []):
        aliases.setdefault(rel, {})[old] = new
    table = []
    for path in sorted(p for p in contents.rglob('*') if p.is_file() and not p.is_symlink()):
        relative = path.relative_to(contents).as_posix()
        if '/_CodeSignature/' in '/' + relative or not is_macho(path):
            continue
        if any(relative == 'PlugIns/' + name or relative.startswith('PlugIns/' + name + '/') for name in omitted):
            continue
        target = converted_path(converted, relative, executable)
        if not target.is_file():
            raise SystemExit(f'Converted app lacks {relative}; build the Mac work app for this exact profile first')
        before, after = dylibs(path), dylibs(target)
        if len(before) != len(after):
            raise SystemExit(f'{relative}: dependency count changed ({len(before)} -> {len(after)}); refusing to guess')
        replacements = {old: new for old, new in zip(before, after) if old != new}
        table.append({'relative_path': relative, 'original_sha256': hashlib.sha256(path.read_bytes()).hexdigest(),
                      'dependency_replacements': replacements, 'aliases': aliases.pop(relative, {})})
    if aliases:
        raise SystemExit('Profile import aliases name missing binaries: ' + ', '.join(aliases))
    expected = profile.get('native_sha256', {})
    recorded = {row['relative_path']: row['original_sha256'] for row in table}
    wrong = [rel for rel, digest in expected.items() if recorded.get(rel) != digest]
    if wrong:
        raise SystemExit('Original app does not match the profile: ' + ', '.join(wrong))
    return table


def main(argv):
    if len(argv) != 5:
        raise SystemExit(__doc__)
    original, converted, manifest, out = (Path(a).expanduser().resolve() for a in argv[1:])
    table = build_table(original, converted, json.loads(manifest.read_text()))
    out.write_text(json.dumps(table, indent=1) + '\n')
    print(f'{out}: {len(table)} native files')


if __name__ == '__main__':
    main(sys.argv)
