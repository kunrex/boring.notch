#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/vikunja-extension-smoke.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
bundle="${1:-dist/org.example.boringnotch.vikunja.bnplugin}"
codesign --verify --strict --all-architectures "$bundle"
xcrun swiftc -swift-version 5 -strict-concurrency=complete -warnings-as-errors -parse-as-library \
  -module-name VikunjaTests -target "$(uname -m)-apple-macos14.0" \
  VikunjaModel.swift Vikunja.swift smoke.swift -o "$scratch/vikunja-smoke"
"$scratch/vikunja-smoke" "$bundle"
python3 - "$bundle" <<'PY'
import json, plistlib, sys, zipfile
from pathlib import Path
bundle = Path(sys.argv[1])
info = plistlib.loads((bundle / 'Contents/Info.plist').read_bytes())
manifest = json.loads((bundle / 'Contents/Resources/manifest.json').read_text())
assert info['CFBundleIdentifier'] == manifest['id']
assert manifest['apiVersion'] == 1 and manifest['capabilities'] == ['tabs']
with zipfile.ZipFile(bundle.parent / 'Vikunja.zip') as z:
    assert {p.split('/')[0] for p in z.namelist()} == {bundle.name}
    assert z.read(bundle.name + '/Contents/MacOS/Vikunja') == (bundle / 'Contents/MacOS/Vikunja').read_bytes()
print('PASS: manifest, single-root ZIP, archived binary matches signed bundle')
PY
