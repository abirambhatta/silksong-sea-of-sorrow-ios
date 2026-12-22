"""Fingerprint a supported Mac game update into a new builder profile.

Usage: python scripts/new_profile.py BASE_PROFILE NEW_ID "/path/to/Game.app" [--set key=json ...]

Copies option fields (family, aliases, pools, compression…) from BASE_PROFILE, then records the
app's version, Unity string, executable and SHA-256 of every native binary and managed DLL.
The converter directory is not copied; assemble it deliberately for the new engine build.
"""
import argparse
import json
import plistlib
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from builder.common import ROOT, sha  # noqa: E402

parser = argparse.ArgumentParser()
parser.add_argument('base')
parser.add_argument('new_id')
parser.add_argument('app', type=Path)
parser.add_argument('--set', action='append', default=[], help='key=JSON override')
args = parser.parse_args()
base = json.loads((ROOT / 'profiles' / args.base / 'manifest.json').read_text())
app = args.app.expanduser().resolve()
info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
contents = app / 'Contents'
profile = dict(base)
profile.update(id=args.new_id, version=info['CFBundleShortVersionString'], unity=info['CFBundleGetInfoString'],
               executable=info['CFBundleExecutable'])
profile['unity_short'] = info['CFBundleGetInfoString'].split('version ')[1].split(' ')[0]
for item in args.set:
    k, v = item.split('=', 1)
    profile[k] = json.loads(v)
profile['native_sha256'] = {rel: sha(contents / rel) for rel in
                            ['MacOS/' + profile['executable'], 'Frameworks/UnityPlayer.dylib', 'Frameworks/libmonobdwgc-2.0.dylib']}
profile['managed_sha256'] = {p.name: sha(p) for p in sorted((contents / 'Resources/Data/Managed').glob('*.dll'))}
missing = [n for n in profile['interpreted_only'] if n not in profile['managed_sha256']]
if missing:
    raise SystemExit('interpreted_only names not in this build: ' + ', '.join(missing))
out = ROOT / 'profiles' / args.new_id / 'manifest.json'
out.parent.mkdir(parents=True, exist_ok=True)
out.write_text(json.dumps(profile, indent=2) + '\n')
print(f'{out}: {profile["version"]} / {profile["unity_short"]} / {len(profile["managed_sha256"])} DLLs')
