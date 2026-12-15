#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
output="${1:-dist}"
mkdir -p "$output"
output="$(cd "$output" && pwd)"
staging="$(mktemp -d "$output/.homelab-build.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
name="org.example.boringnotch.homelab.bnplugin"
bundle="$staging/$name"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
xcrun swiftc -swift-version 5 -strict-concurrency=complete -warnings-as-errors -O -emit-library \
  -module-name Homelab -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
  -target "$(uname -m)-apple-macos14.0" HomelabModel.swift Homelab.swift -o "$bundle/Contents/MacOS/Homelab"
python3 - "$bundle" <<'PY'
import json, plistlib, sys
from pathlib import Path
bundle = Path(sys.argv[1])
identifier = 'org.example.boringnotch.homelab'
(bundle / 'Contents/Info.plist').write_bytes(plistlib.dumps({
    'CFBundleIdentifier': identifier, 'CFBundleName': 'Homelab',
    'CFBundleExecutable': 'Homelab', 'CFBundlePackageType': 'BNDL',
    'CFBundleShortVersionString': '1.0.0', 'CFBundleVersion': '1',
    'LSMinimumSystemVersion': '14.0'
}))
(bundle / 'Contents/Resources/manifest.json').write_text(json.dumps({
    'id': identifier, 'name': 'Homelab', 'version': '1.0.0',
    'apiVersion': 1, 'activation': 'always', 'capabilities': ['tabs']
}, indent=2) + '\n')
PY
codesign --force --sign - "$bundle"
codesign --verify --strict --all-architectures "$bundle"
ditto -c -k --keepParent "$bundle" "$staging/Homelab-development.zip"
rm -rf "$output/$name"
mv "$bundle" "$output/$name"
mv -f "$staging/Homelab-development.zip" "$output/Homelab-development.zip"
printf 'Built %s\nZIP: %s\n' "$output/$name" "$output/Homelab-development.zip"
