# Vikunja Kanban tab (read-only)

A Boring Notch tab that shows one [Vikunja](https://vikunja.io) Kanban view as
horizontal task cards, with the server's own buckets, labels, priorities and
progress. It never writes to Vikunja. Native SwiftUI, macOS 14+.

## Build and install

From the repository root:

```sh
bash examples/vikunja-extension/build.sh   # → dist/Vikunja.zip
bash examples/vikunja-extension/smoke.sh   # optional tests
```

Install `dist/Vikunja.zip` from **Settings → Extensions**. The default build is
ad-hoc signed, so the host must allow development extensions: Debug builds need
`BN_ALLOW_DEVELOPMENT_EXTENSIONS=1`, and personal Release builds need
[the compile-time opt-in](../../docs/extensions.md#personal-optimized-release-opt-in).
To sign with a Developer ID, set `BN_SIGN_IDENTITY='Developer ID Application: …'`
before building. Notarize separately before you distribute it. Restart the host
after replacing an installed build.

## Setup

1. In the extension's settings, enter your server URL and an API token, then
   **Save**. The token needs read access to projects, project views and tasks.
2. Open the Vikunja tab and use the compact dropdown immediately next to
   **Vikunja** at the top left. Its **Projects** and **Saved filters** sections
   select the board source; the title truncates to fit the notch. Use **Refresh
   projects and saved filters** in that menu to rediscover sources.
3. If the source has one Kanban view, it is used automatically. If it has more,
   pick a **Kanban view** in extension settings. Sources without a Kanban view or
   configured buckets show setup guidance; configure them in Vikunja first.

The URL can be the server root, a reverse-proxy path, or the full `/api/v1`
route. It must be HTTPS. Leave the token field blank to keep the saved token for
the same server. Changing servers requires entering a token again. To delete the
token, clear the URL and Save.

## What it does

- Uses three GET routes (paginated as needed), with `Authorization: Bearer <token>`:
  - `{api}/projects` (includes saved-filter virtual projects)
  - `{api}/projects/{id}/views`
  - `{api}/projects/{id}/views/{view}/tasks`
- Refreshes every 60 seconds while the tab is visible. It pauses on lock, sleep
  and inactive sessions.
- Stores the token in the Keychain (service `org.example.boringnotch.vikunja`).
  The URL and the selected project or saved filter and view are stored in
  UserDefaults, bound to the normalized API route.
- Refuses all redirects, so the token is never forwarded to another server.
  Uses an ephemeral session with no cookies or cache.
- If a refresh fails, keeps showing the last good board and marks it stale.

## Limitations

- Views whose saved filter mentions `bucket_id` are not supported. For those
  views the server returns a flat task list instead of buckets. Pick another view.
- Kanban views with no bucket configuration show setup instructions, not columns.
- Limits: 1,000 pages per request and 10 MB per response. Exceeding either is an
  error, not a silently truncated board.
- Saved filters use the virtual project IDs returned by `/projects`, not a
  separate filter-list endpoint. Verified in upstream v0.24.6 and `main`:
  [`Project.ReadAll` adds saved-filter projects](https://github.com/go-vikunja/vikunja/blob/v0.24.6/pkg/models/project.go),
  and [`saved_filters.go`](https://github.com/go-vikunja/vikunja/blob/v0.24.6/pkg/models/saved_filters.go)
  maps them to `-filterID - 1` and creates default project views. IDs below `-1`
  are saved filters; Favorites (`-1`) is excluded. Repeated virtual entries do
  not affect real-project pagination. No ID conversion is performed locally.
- Checked against Vikunja v0.24.6 and the then-current `main` source. Not tested
  against every release or a live server.
