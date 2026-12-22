#!/usr/bin/env python3
"""Put a freshly compiled builder app into the project-authored kit of the 1.0 release IPA.

Usage: python3 phone/tools/repack_release.py RELEASE.ipa SHA256 BUILT_HollowLoader.app OUT.ipa [--no-sign]

Building the full builder needs the LLVM toolchain and support apps made from your own game copy
(see phone/tools/build.py). The public 1.0 release already contains that kit for Hollow Knight
1.5.12620 and Silksong 1.0.30000, and none of it is game data. This keeps the release's
BuilderSupport/, Branding/ and Info.plist, and replaces the app code, profiles and templates with
the newly built ones. sea_of_sorrow_kit.py then adds Silksong 1.1.33339.
"""
import hashlib
import plistlib
import shutil
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

import sea_of_sorrow_kit

APP = 'Payload/HollowLoader.app/'
FROM_BUILD = ['HollowLoader', 'Profiles', 'ExportTemplate', 'Notices']  # everything compiled or copied from source
MACHO = (b'\xcf\xfa\xed\xfe', b'\xca\xfe\xba\xbe')


def extract(ipa, into):
    with zipfile.ZipFile(ipa) as z:
        for info in z.infolist():
            name = info.filename
            if not name.startswith(APP) or '..' in name.split('/') or name.startswith('/'):
                raise SystemExit(f'Unexpected path in release IPA: {name}')
        z.extractall(into)
    return Path(into) / APP


def repack(release, digest, built, out, sign=True):
    if hashlib.sha256(release.read_bytes()).hexdigest() != digest:
        raise SystemExit('Release IPA does not match the pinned SHA-256; refusing to repack')
    with tempfile.TemporaryDirectory() as temp:
        app = extract(release, temp)
        if not (app / 'BuilderSupport/CompilerFrameworks/libHollowToolchain.dylib').is_file():
            raise SystemExit('Release IPA has no builder kit')
        for name in FROM_BUILD:
            target, source = app / name, built / name
            if not source.exists():
                raise SystemExit(f'Built app lacks {name}')
            if target.is_dir():
                shutil.rmtree(target)
            elif target.exists():
                target.unlink()
            (shutil.copytree if source.is_dir() else shutil.copy2)(source, target)
        # The compiler-stage app is a copy of the builder itself (see build.py).
        shutil.copy2(built / 'HollowLoader', app / 'BuilderSupport/CompilerRunner')
        work = Path(temp) / 'sea-of-sorrow'
        work.mkdir()
        sea_of_sorrow_kit.add(app, work)
        shutil.rmtree(app / '_CodeSignature', ignore_errors=True)  # stale after replacing files
        info = plistlib.loads((app / 'Info.plist').read_bytes())
        info.update(CFBundleShortVersionString='1.2.0', CFBundleVersion='6')
        (app / 'Info.plist').write_bytes(plistlib.dumps(info))
        if sign:  # ad-hoc, as build.py does; LiveContainer signs again on import
            for f in sorted(app.rglob('*')):
                if f.is_file() and f.read_bytes()[:4] in MACHO:
                    subprocess.run(['codesign', '-f', '-s', '-', str(f)], check=True, capture_output=True)
        out.parent.mkdir(parents=True, exist_ok=True)
        with zipfile.ZipFile(out, 'w', zipfile.ZIP_DEFLATED, compresslevel=9) as z:
            for f in sorted(app.rglob('*')):
                if f.is_file():
                    entry = zipfile.ZipInfo.from_file(f, APP + f.relative_to(app).as_posix())
                    if f.read_bytes()[:4] in MACHO:
                        entry.external_attr = 0o100755 << 16
                    z.writestr(entry, f.read_bytes(), zipfile.ZIP_DEFLATED, 9)
    with zipfile.ZipFile(out) as z:
        assert z.testzip() is None
        return len(z.infolist())


def main(argv):
    sign = '--no-sign' not in argv
    args = [a for a in argv[1:] if a != '--no-sign']
    if len(args) != 4:
        raise SystemExit(__doc__)
    release, digest, built, out = Path(args[0]), args[1].lower(), Path(args[2]), Path(args[3])
    count = repack(release, digest, built, out, sign)
    print(f'{out}: {count} files, {out.stat().st_size} bytes')


if __name__ == '__main__':
    main(sys.argv)
