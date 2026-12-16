// SPDX-License-Identifier: GPL-3.0-only
// Test-only wire fixtures, shaped exactly like Homelab/agents/docs/client-guide.md.
// Not compiled into the extension.
enum Fixtures {
    static let connected = #"{"client_id":"6f0c2d0e-5c1b-4d4e-9a57-0d1f2b3c4d5e"}"#

    // Hosts sort by name then ID; sessions sort by ID, as the hub sends them.
    static let snapshot = #"""
    {"revision":12,"hosts":[
      {"id":"0b6f8a52-91d4-4c1e-8f53-2a7d9e4b6c10","name":"homelab","sessions":[
        {"id":"3096bc58-a089-43e7-a05f-a55e328cb502","host_id":"0b6f8a52-91d4-4c1e-8f53-2a7d9e4b6c10","agent":"codex","state":"needs_input","summary":"Bump cloudflared chart","updated_at":"2026-12-16T11:57:02.120044Z"},
        {"id":"7c1e9a04-2b6d-4f1a-9e3c-5d8b7a6f4e21","host_id":"0b6f8a52-91d4-4c1e-8f53-2a7d9e4b6c10","agent":"pi","state":"idle","summary":"","updated_at":"2026-12-16T11:48:00Z"}]},
      {"id":"5d2c7e19-3a8b-4f6d-b1e0-9c4a2f7d8e31","name":"laptop","sessions":[
        {"id":"b817ad32-6c4e-4d2a-8f1b-3e9a7c5d2f43","host_id":"5d2c7e19-3a8b-4f6d-b1e0-9c4a2f7d8e31","agent":"pi","state":"needs_input","summary":"Write release notes","updated_at":"2026-12-16T11:54:00.5Z"},
        {"id":"e2a7c4d1-8b3f-4e6a-9d2c-1f5b8a7e6d54","host_id":"5d2c7e19-3a8b-4f6d-b1e0-9c4a2f7d8e31","agent":"pi","state":"paused","summary":"Index research notes","updated_at":"2026-12-16T11:20:00Z"}]},
      {"id":"9a4e1c7b-5f2d-4b8a-a6e3-7d1c9b2f5a62","name":"workstation","sessions":[
        {"id":"3096bc58-a089-43e7-a05f-a55e328cb501","host_id":"9a4e1c7b-5f2d-4b8a-a6e3-7d1c9b2f5a62","agent":"claude","state":"needs_input","summary":"Migrate n8n workflows","updated_at":"2026-12-16T11:59:00.482913Z"},
        {"id":"d450ab28-4e7c-4a1b-b9d6-2c8f3e1a7b65","host_id":"9a4e1c7b-5f2d-4b8a-a6e3-7d1c9b2f5a62","agent":"pi","state":"working","summary":"Refactor auth middleware","updated_at":"2026-12-16T11:59:56.000001Z"}]}
    ]}
    """#

    // interaction_request events: Q1 for the claude session, Q2 (notify:true) for codex.
    static let interactionRequests = #"""
    [
      {"request":{"id":"45c32f80-06e6-45f5-a0ee-610f669cc401","session_id":"3096bc58-a089-43e7-a05f-a55e328cb501","prompt":"Which environment should I deploy the n8n workflow migration to?","actions":[{"id":"pick","kind":"choose","params":{"choices":[{"id":"dev","label":"Development — deploy to the isolated development namespace first. Run the workflow smoke checks with synthetic events before touching shared infrastructure."},{"id":"stg","label":"Staging — use the production-like staging namespace and replay a sanitized sample of webhook traffic. Keep the current deployment available for comparison and verify every downstream integration before promotion."},{"id":"prod","label":"Production — roll out during the maintenance window, preserve the previous deployment for rollback, and monitor queue depth, webhook latency, and execution failures throughout the change. Stop the rollout if any integration fails its health check."}]}},{"id":"reply","kind":"reply_text","params":{}}]},"notify":false},
      {"request":{"id":"45c32f80-06e6-45f5-a0ee-610f669cc402","session_id":"3096bc58-a089-43e7-a05f-a55e328cb502","prompt":"The cloudflared chart renames the tunnel secret. What should the new secret be called?\n\nThe migration has to preserve the existing tunnel credentials while the deployment is replaced. I have checked the chart templates and the secret is referenced by both the deployment and the diagnostic job.\n\nThe old release will remain available until the new pods become healthy. The secret must exist before the rollout begins, and the diagnostic job must use the same name as the deployment.\n\nPlease review the naming convention for this cluster, including namespace ownership and whether an existing secret should be reused. No credentials should appear in the release notes or the values committed to the repository.","actions":[{"id":"pick","kind":"choose","params":{"choices":[{"id":"release","label":"Use cloudflared-tunnel-token — create a release-owned secret with this name, reference it from both consumers, and keep the previous secret until the rollout and diagnostic job finish successfully."},{"id":"shared","label":"Reuse the shared tunnel-credentials secret — verify namespace ownership and read permissions first. Document the dependency so a later chart uninstall cannot accidentally remove credentials still used by another release."},{"id":"hold","label":"Hold the migration — keep the current chart and secret name unchanged while I review the cluster naming convention."}]}},{"id":"reply","kind":"reply_text"}]},"notify":true}
    ]
    """#

    // notification event: another device holds the action role for this one.
    static let notification = #"{"session_id":"b817ad32-6c4e-4d2a-8f1b-3e9a7c5d2f43","request_id":"45c32f80-06e6-45f5-a0ee-610f669cc403","prompt":"Can I force-push the release-notes branch?"}"#
}
