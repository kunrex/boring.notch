# Standalone Homelab extension

A macOS 14+ native Boring Notch tab showing host stats and Kubernetes deployment
readiness from a homelab stats API. Built with system frameworks against the public
[C ABI](../../docs/extension-api.h); nothing here is compiled into the host.

## Build and test

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer  # CLT lacks SwiftUI macros
bash examples/homelab-extension/build.sh   # → dist/org.example.boringnotch.homelab.bnplugin + Homelab-development.zip
bash examples/homelab-extension/smoke.sh   # unit fixtures, offscreen renders, dlopen of the signed bundle
```

Both take an optional output/bundle path. The build is ad-hoc signed for the current
architecture; it is a development build, not a release.

To load it, run a **Debug** Boring Notch with `BN_ALLOW_DEVELOPMENT_EXTENSIONS=1` and
pick the ZIP in **Settings → Extensions** (or use `BN_EXTENSION_TEST_DIRECTORY`, see
[extensions.md](../../docs/extensions.md)). Relaunch the host to pick up a rebuilt binary.

## Configuration

Set the **HTTPS API origin** in the extension's settings (e.g. `https://stats.example.net`
or `https://stats.example.net:8443`). It starts unset; empty disables all requests. Only
a bare HTTPS origin is accepted: no path, query, fragment or credentials. Stored in
UserDefaults as `org.example.boringnotch.homelab.baseURL`.

The extension polls two endpoints, each 30 s after its previous request completes:

- `GET /api/stats/current`: CPU, RAM, disk, network rates, process count, load1
- `GET /api/stats/services`: deployments per namespace with status, replicas, memory

Polling runs only while a Homelab tab is visible and pauses on lock, sleep and
session switch. Redirects are rejected, and any non-200 or undecodable response
shows as "Unavailable".

## Layouts

- **Regular (578×132):** a Current / Services toggle. Current shows host meters plus
  a deployment summary with the top two problems; Services shows the full scrollable
  deployment list.
- **Compact (336×132):** CPU/RAM/disk card, network card and a service-health footer.

## Data semantics

- Missing values render as `—`, never as zero.
- A response counts as fresh only if the API says `fresh` (and, for services,
  `deploymentDataFresh`) **and** its `updatedAt` is within the last 90 s.
- Stale or failed service data shows every deployment as `unknown` and hides
  replica/memory figures, so old data never looks green.
- "Healthy" means Kubernetes Deployment readiness, not HTTP uptime.
