# GitHub control-plane setup for Zirgozar

## Important scope boundary

The current Go helper manages GitHub account authorization and repository provisioning. It can validate identity, create or discover a repository, publish only allowlisted managed files, protect existing user files, and correlate a managed workflow verification run.

It does **not** implement a complete router-side VPN data plane. It does not retrieve a deployable live session from a permitted network endpoint, establish a production transport, forward router TCP/UDP/DNS traffic, install end-to-end routes, or verify absence of traffic leaks. The experimental envelope crypto helpers are primitives and test vectors, not a tunnel. A successful GitHub workflow is not evidence that a VPN is connected.

## Provider-policy boundary

GitHub Actions are used only for repository-related source checks, testing, building, deployment and publication. Do not run a persistent user-traffic tunnel on GitHub-hosted runners, copy such a workflow into per-account repositories, rotate accounts to evade usage limits, or claim a repository variable proves zero billing.

Any actual user-traffic transport requires a separately authorized host/provider that explicitly permits the intended workload. Verify its terms, privacy, traffic handling, quotas, total cost, availability and exit behavior before integration. No paid plan or service is enabled automatically.

## GitHub App setup

1. The account owner registers a GitHub App and enables Device Flow for the client.
2. Configure only the public App client ID on the router. No App private key or client secret is needed by the Device Flow client.
3. Grant the narrowest permissions needed by the chosen operations:
   - Metadata read for identity and repository lookup.
   - Repository creation write for repository creation; Administration write is an accepted alternative for that operation.
   - Contents write for allowlisted managed files.
   - Workflows write for the workflow file.
   - Actions read for workflow/run discovery.
   - Secrets write only if a separate PAT-mode secret operation is enabled.
   - Variables write only when optional repository variables are configured.
4. The owner performs the authorization at https://github.com/login/device. Do not enter credentials or MFA codes into LuCI logs or chat.

A mock server test is not a real GitHub authorization. Real authorization remains blocked until the owner completes Device Flow and the live permission checks pass.

## OpenWrt settings

The current UCI section is zirgozar_gt_rotate.rotation. A minimal example is:

    uci set zirgozar_gt_rotate.rotation.github_client_id='Iv1.your-public-client-id'
    uci set zirgozar_gt_rotate.rotation.github_repo='gh-tunnel'
    uci set zirgozar_gt_rotate.rotation.github_branch='main'
    uci set zirgozar_gt_rotate.rotation.github_private='1'
    uci set zirgozar_gt_rotate.rotation.github_auto_provision='0'
    uci set zirgozar_gt_rotate.rotation.github_rotate='0'
    uci set zirgozar_gt_rotate.rotation.github_timeout='15'
    uci commit zirgozar_gt_rotate
    /etc/init.d/zirgozar-gt-provision restart

The current transport supports up to eight explicit direct/proxy/VPN/interface candidates through github_paths_json. Each path is independently probed and scored, with cooldown, hysteresis and recovery. github_proxy or github_interface may be added as the current high-priority path. Remote proxy URLs must use HTTPS; HTTP is permitted only for loopback. Linux interface/VPN paths use SO_BINDTODEVICE and fail closed if binding is unavailable. Invalid JSON, duplicate keys or more than eight paths are rejected. The zgz-gt-crypto github connectivity command probes and reports all configured paths.

## Device Flow and account identity

In LuCI, select an account label and start Connect. The UI displays a short-lived code and the official verification URL. The account owner must approve the request. The worker handles authorization_pending, slow_down, expiry and denial responses, then queries GitHub to store the numeric account ID and login. A duplicate identity under another local label is rejected.

The durable worker resumes authorized account provisioning after transient network failures. It does not ask for a new device code unless the previous authorization is genuinely unusable or expired.

## Provisioning behavior and status

Provisioning creates or discovers the requested repository, validates ownership and visibility, deploys only the allowlisted managed workflow/helper files, uses current content SHAs for updates, and refuses to overwrite a workflow that is not marked as Zirgozar-managed. It stores distinct job stages and correlates a verification run with a random request ID.

Do not collapse these states:
- Account data stored locally.
- Authorization verified.
- GitHub account identity verified.
- Repository provisioned and owner validated.
- Managed files published and hash-verified.
- Optional secret/variables verified.
- Workflow registered and active.
- Dispatch accepted.
- The correlated workflow run, jobs and named step completed successfully.
- VPN session and real traffic forwarding.

The final item is not implemented by this integration.

## Legacy configuration

See MIGRATION.md and docs/PR21-PR23-FEATURE-PARITY.md. The implementation imports only legacy token pairs explicitly marked github_app_device_flow and preserves the source pair. legacy_oauth_app requires a new authorization. Prior repository, branch, visibility, auto-provision and state-directory settings are bridged to the current worker. Old multi-path JSON is parsed and actively used by the restored current path manager; see the path-selection limits and safety contract above.

## Secrets, disconnect and revocation

App access/refresh tokens are stored in private local state and mirrored to a local mode-restricted token file for compatibility with local tooling. They are never returned to the LuCI browser, put in process arguments or written to public workflow output. The current App flow does not upload refreshed tokens into the GT_TOKENS_JSON Actions secret. Existing PAT-mode secrets are not overwritten automatically.

Local `disconnect LABEL` deletes local account state only; it does not revoke the grant at GitHub.

For an owner-authorized GitHub App grant revocation, the separate `github revoke LABEL` command is available in `zgz-gt-crypto`. Device Flow and normal provisioning still need only the public Client ID; the App client secret is needed only for this explicit revoke operation. The command reads the secret from a private regular file (default `/etc/zirgozar/github-app-client-secret`, mode `0600`, owned by the service user/root). The path can be overridden with `GT_GITHUB_APP_CLIENT_SECRET_FILE`. It never accepts the secret through UCI, command-line arguments, workflow secrets or LuCI forms.

Create the file without placing the secret in shell history or argv:

```sh
install -d -m 0700 /etc/zirgozar
umask 077
printf 'GitHub App client secret (input hidden): ' >&2
IFS= read -r -s ZGZ_APP_SECRET
printf '\n' >&2
printf '%s' "$ZGZ_APP_SECRET" > /etc/zirgozar/github-app-client-secret
unset ZGZ_APP_SECRET
chmod 0600 /etc/zirgozar/github-app-client-secret
```

Then run `zgz-gt-crypto github revoke LABEL` as the account owner/operator. The command requires a stored GitHub App account with a verified numeric account ID and matching configured Client ID. It refuses PAT accounts, duplicate local labels for the same App/account identity, missing or unsafe secret files, and non-matching Client IDs. It makes one HTTPS DELETE to GitHub's App grant-revocation API and does not follow redirects or automatically retry an ambiguous result. Only a confirmed HTTP 204 causes local account/token cleanup; if GitHub rejects the request or the outcome is ambiguous, local state is retained.

**Important:** this endpoint revokes the App grant for that GitHub user/App combination (including its user access/refresh tokens), not merely the selected local label. Other local labels for the same identity are therefore detected and block the operation until reconciled. The client secret is not needed for login, refresh or ordinary provisioning. Keep it out of UCI, LuCI, GitHub Actions, logs and support tickets. See [GitHub's authorization grant revocation API](https://docs.github.com/en/rest/apps/oauth-applications#delete-an-app-authorization-grant).

If this optional client-secret file is not provisioned, use GitHub account settings for owner-mediated revocation. Local `disconnect` remains available without the secret.

## Verification status

GitHub provisioning is covered by fake-server tests; real owner consent and live API provisioning have not been performed. The router-side transport/data plane, real traffic, DNS/firewall leak tests, OpenWrt system-QEMU boot and physical hardware acceptance remain BLOCKED or NOT_TESTED. The current release decision is NOT_PRODUCTION_READY.

See docs/PRODUCTION-ACCEPTANCE.md for the full gate matrix.


## Legacy command compatibility

The package installs `zgz-gt-provision` as an argv[0]-selected compatibility alias to the same `zgz-gt-crypto` executable. Supported legacy commands are `device-start`, `device-poll LABEL`, `provision`, `refresh LABEL`, `connectivity` and `version`. Device Flow and provisioning are durable queued jobs; per-job repository, token-directory, branch, visibility, rotation and public App client-ID options are stored for worker recovery. `provision` imports only an absolute-path private mode-0600 PAT file, retains the source and refuses to overwrite a different destination token. `refresh` operates on GitHub App local state only.

The shim intentionally rejects `legacy_oauth_app` conversion, custom workflow/rotator/API/state paths, blocking polling, forced early refresh and `refresh --update-secret`. Refreshed GitHub App tokens are never copied into Actions secrets. Remote GitHub App grant revocation is available through the explicit `zgz-gt-crypto github revoke LABEL` command and the LuCI confirmation action. It requires the owner's client-secret file on the router; when that file is not provisioned, the owner can still revoke through GitHub account settings. This compatibility does not implement a router data plane; this repository still has no supported session-fetch client or end-to-end traffic forwarder.


## Execution-host gate — do not mistake GitHub provisioning for a VPN host

As of 2026-12-22, this integration does not provision an execution host for user traffic. GitHub App Device Flow, repository creation, workflow publication, and account verification are control-plane operations only. The repository does not implement the Lease API server or a router-side session-fetch/data-plane client.

Do not deploy the experimental Agent on GitHub Actions: GitHub's current Additional Product Terms restrict that use, including restrictions that apply regardless of self-hosted runner use. Do not move the same workload to a Cloudflare Worker, Durable Object, TCP Socket, Quick Tunnel, or Cloudflare Tunnel: section 2.2.1(j) of the Self-Serve Subscription Agreement version applicable on this review date prohibits using its Services to provide VPN or similar proxy services. Cloudflare's successor agreement is published but takes effect January 15, 2027; both versions contain the same restriction. See the [archived prior version](https://nitpick.fyi/d/cloudflare.com/terms-c46439ae/en-us), the [successor agreement](https://www.cloudflare.com/terms-update/), and [Cloudflare's announcement](https://blog.cloudflare.com/terms-and-privacy-policy-update/). Technical support for WebSockets/TCP is not permission to provide this workload.

References:
- [GitHub Actions Additional Product Terms](https://docs.github.com/en/site-policy/github-terms/github-terms-for-additional-products-and-features).
- [Cloudflare Self-Serve Subscription Agreement](https://www.cloudflare.com/terms-update/).
- [Cloudflare Quick Tunnel limitations](https://developers.cloudflare.com/tunnel/get-started/quick-tunnels/).

A deployment can proceed only after an operator explicitly selects an external host/provider that permits the intended VPN workload and supplies/authorizes that resource. The project must then implement and test the host adapter, authenticated session protocol, router client, Xray/profile integration, fw4/nft routing, TCP/UDP/DNS policy, leak prevention and failure recovery. Until those gates are passed, report BLOCKED / NOT_PRODUCTION_READY; never report READY based on GitHub workflow success, repository provisioning, a WebSocket handshake, or a local connector health endpoint.
