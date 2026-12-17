#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/agent-monitor-smoke.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
bundle="${1:-dist/org.example.boringnotch.agent-monitor.bnplugin}"
codesign --verify --strict --all-architectures "$bundle"
xcrun swiftc -swift-version 5 -strict-concurrency=complete -warnings-as-errors -parse-as-library \
  -module-name AgentMonitorTests -target "$(uname -m)-apple-macos14.0" \
  HubWire.swift HubClient.swift AgentMonitorModel.swift LiveHub.swift AgentMonitor.swift Fixtures.swift NeedsInput.swift smoke.swift -o "$scratch/agent-monitor-smoke"
"$scratch/agent-monitor-smoke" "$bundle" | tee "$scratch/result.log"
grep -q '^PASS: .* checks' "$scratch/result.log"
python3 - "$bundle" <<'PY'
import json, plistlib, sys, zipfile
from pathlib import Path
bundle = Path(sys.argv[1])
info = plistlib.loads((bundle / 'Contents/Info.plist').read_bytes())
manifest = json.loads((bundle / 'Contents/Resources/manifest.json').read_text())
assert info['CFBundleIdentifier'] == manifest['id'] == 'org.example.boringnotch.agent-monitor'
assert manifest['apiVersion'] == 1 and manifest['capabilities'] == ['tabs', 'liveActivities']
with zipfile.ZipFile(bundle.parent / 'AgentMonitor-development.zip') as z:
    assert {p.split('/')[0] for p in z.namelist()} == {bundle.name}
    assert z.read(bundle.name + '/Contents/MacOS/AgentMonitor') == (bundle / 'Contents/MacOS/AgentMonitor').read_bytes()
print('PASS: package identity, manifest, single-root ZIP and archived executable')
PY
bash network-tests.sh
