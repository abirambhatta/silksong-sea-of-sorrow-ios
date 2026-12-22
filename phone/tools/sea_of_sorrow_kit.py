#!/usr/bin/env python3
"""Build the Silksong 1.1.33339 (Sea of Sorrow) support kit without any game files.

Sea of Sorrow ships the same UnityPlayer, Mono runtime, input library version and plugins as Hollow
Knight 1.5.12620; only its main program and Burst bundle differ, and neither needs further system
symbols. So the kit reuses the Hollow Knight shims of the 1.0 release, and rebuilds the shims whose
hand-written source differs in the 1.1.33339 profile (launcher, controls, resolution, frame rate).
Every system symbol the release shim offers must also be offered by the rebuilt one.

Used by repack_release.py. Needs Xcode; uses the profile's own converter for stub generation.
"""
import json
import plistlib
import shutil
import subprocess
import sys
from pathlib import Path

SOS = 'silksong-1.1.33339'
REPO = Path(__file__).resolve().parents[2]
PHONE = REPO / 'phone'
# Shim name -> (Mac library, iOS framework it re-exports), as recorded in the release shims.
REBUILD = {'AppKit': ('/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit', 'UIKit'),
           'CoreGraphics': ('/System/Library/Frameworks/CoreGraphics.framework/Versions/A/CoreGraphics', 'CoreGraphics'),
           'CoreVideo': ('/System/Library/Frameworks/CoreVideo.framework/Versions/A/CoreVideo', 'CoreVideo')}
PROJECT_PREFIXES = ('_HK', '_Hollow', '_Shim')  # our own helpers, not system API
FRAMEWORKS = ['Foundation', 'UIKit', 'QuartzCore', 'CoreGraphics', 'Metal', 'GameController', 'AVFoundation', 'AudioToolbox']


def sources(name, profile=SOS):
    folder = REPO / 'profiles' / profile / 'converter/shim/overrides'
    return {p.name: p.read_bytes().replace(b'\r\n', b'\n') for p in folder.glob('*')
            if p.stem == name or p.stem.startswith(name + '_')}


def check_reused(shims):
    """A reused shim must have identical hand-written source in both profiles."""
    for shim in shims:
        name = shim.name[len('libShim_'):-len('.dylib')]
        if name not in REBUILD and sources(name) != sources(name, 'hollow-knight'):
            raise SystemExit(f'{name} differs between the profiles; add it to REBUILD')


def exports(dylib):
    return set(subprocess.check_output(['xcrun', 'nm', '-gUj', str(dylib)], text=True).split())


def rebuild(name, release_shim, out, work):
    sys.path.insert(0, str(REPO / 'profiles' / SOS / 'converter/tools'))
    import convert_app as converter  # asks xcrun for the iOS SDK on import
    converter.TMP = str(work)
    mac_library, reexport = REBUILD[name]
    classes, own = converter.handwritten(name)
    system = {s for s in exports(release_shim) if not s.startswith(PROJECT_PREFIXES)}
    missing = system - own
    kinds = converter.classify({mac_library: missing}) if missing else {}
    stubs = work / f'Shim_{name}.m'
    stubs.write_text(converter.gen_stub_source(name, missing, {s: kinds[(mac_library, s)] for s in missing}, classes))
    command = ['xcrun', '--sdk', 'iphoneos', 'clang', '-O2', '-target', 'arm64-apple-ios17.0', '-fobjc-arc', '-dynamiclib',
               '-install_name', f'@rpath/libShim_{name}.dylib', '-Wno-incompatible-library-redeclaration',
               '-Wno-arc-performSelector-leaks']
    for framework in FRAMEWORKS:
        command += ['-framework', framework]
    command += [f'-Wl,-reexport_framework,{reexport}', str(stubs), *converter.overrides(name), '-o', str(out)]
    subprocess.run(command, check=True)
    lost = system - exports(out)
    if lost:
        raise SystemExit(f'Rebuilt {name} shim lacks: ' + ', '.join(sorted(lost)))
    print(f'{name}: {len(system)} system symbols kept, {len(missing)} generated stubs')


def add(app, work):
    """Add profiles and support for Sea of Sorrow to an extracted release app."""
    support, profiles = app / 'BuilderSupport', app / 'Profiles'
    kit = support / 'Games' / SOS
    manifest = json.loads((REPO / 'profiles' / SOS / 'manifest.json').read_text())
    hollow = json.loads((REPO / 'profiles/hollow-knight/manifest.json').read_text())
    table = json.loads((PHONE / 'Toolchain/sos-all-native-imports.json').read_text())
    hashes = {row['relative_path']: row['original_sha256'] for row in table}
    if any(hashes.get(path) != digest for path, digest in manifest['native_sha256'].items()):
        raise SystemExit('The Sea of Sorrow import table does not match its profile')
    for path in ['Frameworks/UnityPlayer.dylib', 'Frameworks/libmonobdwgc-2.0.dylib']:
        if hollow['native_sha256'][path] != manifest['native_sha256'][path]:
            raise SystemExit(path + ' is not the Hollow Knight one; the reused kit does not apply')
    (kit / 'GameFrameworks').mkdir(parents=True)
    shims = sorted((support / 'GameFrameworks').glob('libShim_*.dylib'))
    check_reused(shims)
    needed = {new.split('/')[-1] for row in table for new in row['dependency_replacements'].values() if '/libShim_' in new}
    absent = needed - {shim.name for shim in shims}
    if absent:
        raise SystemExit('Release kit lacks ' + ', '.join(sorted(absent)))
    for shim in shims:
        name = shim.name[len('libShim_'):-len('.dylib')]
        if name in REBUILD:
            rebuild(name, shim, kit / 'GameFrameworks' / shim.name, work)
        else:
            shutil.copy2(shim, kit / 'GameFrameworks' / shim.name)
    # Compiler frameworks fall back to the shared Hollow Knight ones (GameBuilder.m), same Mono runtime.
    shutil.copytree(REPO / 'assets/silksong', kit / 'SilksongControls')
    for name in ['GameBase.plist', 'HKInputBridge.dll']:
        shutil.copy2(support / name, kit / name)
    plistlib.loads((kit / 'GameBase.plist').read_bytes())
    shutil.copy2(support / 'Games/silksong/SilksongTypeBridge.s', kit / 'SilksongTypeBridge.s')
    shutil.copy2(REPO / 'profiles' / SOS / 'manifest.json', profiles / (SOS + '.json'))
    shutil.copy2(PHONE / 'Toolchain/hk-mono-imports.json', profiles / (SOS + '-mono-imports.json'))
    # Last: the home screen offers the game when this file exists.
    shutil.copy2(PHONE / 'Toolchain/sos-all-native-imports.json', profiles / (SOS + '-native.json'))
