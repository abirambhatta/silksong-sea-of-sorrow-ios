#!/usr/bin/env python3
"""native_imports.py records only what the Mac converter changed, using synthetic Mach-O files."""
from pathlib import Path
import hashlib, json, struct, sys, tempfile
ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tools'))
import native_imports  # noqa: E402


def macho(names, fat=False):
    cmds = b''
    for name in names:
        raw = name.encode() + b'\0'
        raw += b'\0' * (-(24 + len(raw)) % 8)
        cmds += struct.pack('<IIIIII', 0xc, 24 + len(raw), 24, 0, 0, 0) + raw
    thin = struct.pack('<IiiIIIII', 0xfeedfacf, 0x0100000c, 0, 6, len(names), len(cmds), 0, 0) + cmds
    if not fat:
        return thin
    return struct.pack('>II', 0xcafebabe, 1) + struct.pack('>IIIII', 0x0100000c, 0, 4096, len(thin), 14) + b'\0' * (4096 - 28) + thin


with tempfile.TemporaryDirectory() as temp:
    t = Path(temp)
    orig, conv = t / 'Orig.app/Contents', t / 'Game.app'
    files = {
        'MacOS/Game': (['@executable_path/../Frameworks/UnityPlayer.dylib', '/usr/lib/libSystem.B.dylib'],
                       ['@executable_path/Mac/Contents/Frameworks/UnityPlayer.dylib', '@rpath/libShim_libSystem.dylib']),
        'Frameworks/UnityPlayer.dylib': (['/usr/lib/libc++.1.dylib', '/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit'],
                                         ['/usr/lib/libc++.1.dylib', '@rpath/libShim_AppKit.dylib']),
        'PlugIns/libGalaxy.dylib': (['/usr/lib/libSystem.B.dylib'], None),
    }
    for rel, (before, after) in files.items():
        (orig / rel).parent.mkdir(parents=True, exist_ok=True)
        (orig / rel).write_bytes(macho(before, fat=rel.startswith('Frameworks')))
        if after:
            target = conv / 'Game' if rel.startswith('MacOS/') else conv / 'Mac/Contents' / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(macho(after))
    (orig / 'Resources').mkdir()
    (orig / 'Resources/readme.txt').write_text('not a binary')
    digest = hashlib.sha256((orig / 'Frameworks/UnityPlayer.dylib').read_bytes()).hexdigest()
    profile = {'executable': 'Game', 'omit_plugins': ['libGalaxy.dylib'],
               'import_aliases': [['Frameworks/UnityPlayer.dylib', '_dlsym', '_HKsym']],
               'native_sha256': {'Frameworks/UnityPlayer.dylib': digest}}
    table = {row['relative_path']: row for row in native_imports.build_table(t / 'Orig.app', conv, profile)}
    assert sorted(table) == ['Frameworks/UnityPlayer.dylib', 'MacOS/Game'], table
    assert table['Frameworks/UnityPlayer.dylib']['dependency_replacements'] == {
        '/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit': '@rpath/libShim_AppKit.dylib'}
    assert table['Frameworks/UnityPlayer.dylib']['aliases'] == {'_dlsym': '_HKsym'}
    assert table['Frameworks/UnityPlayer.dylib']['original_sha256'] == digest
    assert table['MacOS/Game']['dependency_replacements']['/usr/lib/libSystem.B.dylib'] == '@rpath/libShim_libSystem.dylib'
    # A wrong fingerprint must stop, not write a table for a different game build.
    profile['native_sha256']['Frameworks/UnityPlayer.dylib'] = '0' * 64
    try:
        native_imports.build_table(t / 'Orig.app', conv, profile)
        raise AssertionError('mismatched profile accepted')
    except SystemExit as e:
        assert 'does not match' in str(e)
    # A converted app missing a binary must stop too.
    profile['native_sha256'] = {}
    profile['omit_plugins'] = []
    try:
        native_imports.build_table(t / 'Orig.app', conv, profile)
        raise AssertionError('missing converted binary accepted')
    except SystemExit as e:
        assert 'lacks PlugIns/libGalaxy.dylib' in str(e)
print('native_imports ok')
