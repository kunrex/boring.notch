#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/agent-monitor-network.XXXXXX")"
pid=""
cleanup() { if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi; rm -rf "$scratch"; }
trap cleanup EXIT
python3 network-fixture.py "$scratch/port" >"$scratch/server.log" 2>&1 &
pid=$!
for ((i=0; i<100; i++)); do [[ -s "$scratch/port" ]] && break; sleep .05; done
[[ -s "$scratch/port" ]] || { printf 'Fixture failed to start\n'; exit 1; }
read -r port < "$scratch/port" || true
xcrun swiftc -swift-version 5 -strict-concurrency=complete -warnings-as-errors -parse-as-library \
  -module-name AgentMonitorNetworkTests -target "$(uname -m)-apple-macos14.0" \
  HubWire.swift HubClient.swift AgentMonitorModel.swift LiveHub.swift coordinator-tests.swift network-tests.swift -o "$scratch/network-tests"
"$scratch/network-tests" "http://127.0.0.1:$port"
