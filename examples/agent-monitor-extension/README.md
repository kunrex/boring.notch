# Agent Monitor

Boring Notch extension for the agents hub (`Homelab/agents`, contract in its
`docs/client-guide.md`). It adds an **Agents** tab with live sessions and the
questions agents are waiting on you for, and a small notch notification
(yellow dot, "Input Needed") while a `notify` question is waiting. A green
"Agent Finished" notification lasts 5 seconds after a live session changes from
working to idle; another completion restarts the timer.

## Build and test

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
bash examples/agent-monitor-extension/build.sh   # dist/*.bnplugin + dist/AgentMonitor-development.zip
bash examples/agent-monitor-extension/smoke.sh   # model, UI, bundle, then HTTP/SSE tests; renders in $TMPDIR/agent-monitor-renders
```

The tests use a local fake server, never the real hub or your Keychain. Neither
script installs the extension.

## Setup

In Boring Notch's settings for this extension:

1. **Hub URL**: an origin such as `http://agents:8080`, with no path or query.
   Press Return or **Reconnect** to apply it.
2. **Enroll**, once per hub. This registers the device with capabilities 7
   (notify + sessions + answers) and stores the secret in your login Keychain,
   keyed by hub URL. The row disappears once enrolled.

Don't repeat enrollment after an error. The hub may have registered the device
anyway, and a second enrollment creates a duplicate. If the Keychain save failed,
pressing Enroll again only retries the save.

## Behaviour worth knowing

- **Reconnecting** never gives up. The wait goes 1 s, 2 s, 4 s … up to 32 s and
  resets on every successful connect. The stream is restarted on wake, because
  a dead one may never error. Only a rejected credential stops it.
- **Available** to the hub means awake and screen unlocked. It is reported on
  every connect and on lock/unlock and sleep/wake.
- **Offline** shows `offline · stale`: the last sessions and questions stay
  visible, but answering is disabled. Reconnecting brings current sessions back,
  not questions or statuses missed in between.
- **Answers** are never retried. `accepted` turns `unconfirmed` on disconnect
  or after 30 s without a delivery status.

## Files

| File | What it holds |
| --- | --- |
| `HubWire.swift` | Hub JSON types, named exactly like the wire. |
| `HubClient.swift` | HTTP and SSE, off the main thread. |
| `LiveHub.swift` | Connection lifecycle, Keychain, enrollment, availability, settings UI. |
| `AgentMonitorModel.swift` | All tab state: sessions, questions, answers, navigation. |
| `NeedsInput.swift` | The native AppKit "Needs input" pane. |
| `AgentMonitor.swift` | SwiftUI tab, notch notification, C ABI exports. |
| `Fixtures.swift`, `smoke.*`, `network-*`, `coordinator-tests.swift` | Tests only. |
