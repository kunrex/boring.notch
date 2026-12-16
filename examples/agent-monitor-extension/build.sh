#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
output="${1:-dist}"
mkdir -p "$output"
output="$(cd "$output" && pwd)"
staging="$(mktemp -d "$output/.agent-monitor-build.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
name="org.example.boringnotch.agent-monitor.bnplugin"
bundle="$staging/$name"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
xcrun swiftc -swift-version 5 -strict-concurrency=complete -warnings-as-errors -O -emit-library \
  -module-name AgentMonitor -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
  -target "$(uname -m)-apple-macos14.0" HubWire.swift HubClient.swift AgentMonitorModel.swift LiveHub.swift NeedsInput.swift AgentMonitor.swift \
  -o "$bundle/Contents/MacOS/AgentMonitor"
python3 - "$bundle" <<'PY'
import json, plistlib, sys
from pathlib import Path
bundle = Path(sys.argv[1])
identifier = 'org.example.boringnotch.agent-monitor'
(bundle / 'Contents/Info.plist').write_bytes(plistlib.dumps({
    'CFBundleIdentifier': identifier, 'CFBundleName': 'Agent Monitor',
    'CFBundleExecutable': 'AgentMonitor', 'CFBundlePackageType': 'BNDL',
    'CFBundleShortVersionString': '1.0.0', 'CFBundleVersion': '1',
    'LSMinimumSystemVersion': '14.0'
}))
(bundle / 'Contents/Resources/manifest.json').write_text(json.dumps({
    'id': identifier, 'name': 'Agent Monitor', 'version': '1.0.0',
    'apiVersion': 1, 'activation': 'always', 'capabilities': ['tabs', 'liveActivities']
}, indent=2) + '\n')
PY
codesign --force --sign - "$bundle"
codesign --verify --strict --all-architectures "$bundle"
ditto -c -k --keepParent "$bundle" "$staging/AgentMonitor-development.zip"
rm -rf "$output/$name"
mv "$bundle" "$output/$name"
mv -f "$staging/AgentMonitor-development.zip" "$output/AgentMonitor-development.zip"
printf 'Built %s\nZIP: %s\n' "$output/$name" "$output/AgentMonitor-development.zip"
