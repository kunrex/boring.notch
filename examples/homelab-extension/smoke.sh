#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/homelab-extension-smoke.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
bundle="${1:-dist/org.example.boringnotch.homelab.bnplugin}"
codesign --verify --strict --all-architectures "$bundle"
xcrun swiftc -swift-version 5 -strict-concurrency=complete -warnings-as-errors -parse-as-library \
  -module-name HomelabTests -target "$(uname -m)-apple-macos14.0" \
  HomelabModel.swift Homelab.swift smoke.swift -o "$scratch/homelab-smoke"
"$scratch/homelab-smoke" "$bundle"
python3 - "$bundle" <<'PY'
import json, plistlib, sys, zipfile
from pathlib import Path
bundle = Path(sys.argv[1])
info = plistlib.loads((bundle / 'Contents/Info.plist').read_bytes())
manifest = json.loads((bundle / 'Contents/Resources/manifest.json').read_text())
assert info['CFBundleIdentifier'] == manifest['id']
assert manifest['apiVersion'] == 1 and manifest['capabilities'] == ['tabs']
archive = bundle.parent / 'Homelab-development.zip'
with zipfile.ZipFile(archive) as z:
    assert {p.split('/')[0] for p in z.namelist()} == {bundle.name}
    assert z.read(bundle.name + '/Contents/MacOS/Homelab') == (bundle / 'Contents/MacOS/Homelab').read_bytes()
print('PASS: package manifest, single-root ZIP, archived binary matches signed bundle')
PY
