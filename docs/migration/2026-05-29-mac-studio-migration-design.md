# Migration Design: Hetzner → Mac Studio M1 (native, no Docker)

**Date:** 2026-05-29
**Status:** Design — approved decisions, pending spec review
**Scope:** Infrastructure relocation only. This is **not** the "smart server" LLM rewrite
(that is a separate track described in the committed `CLAUDE.md`). The MCP server code
stays the existing `cyanheads/obsidian-mcp-server` pinned at commit `57cce88`.

---

## 1. Goal

Move the Obsidian Cloud MCP setup off the Hetzner `cx23` cloud server and onto the
always-on **Mac Studio M1** (`studio`, home), while keeping the endpoint reachable from
claude.ai and keeping the Cloudflare Worker OAuth layer untouched.

## 2. Locked decisions

| # | Decision | Choice | Rationale |
|---|----------|--------|-----------|
| 1 | Public ingress | **Cloudflare Tunnel** | Keeps `mcp-obs.ben-peter.com` unchanged → zero OAuth Worker / claude.ai reconfig. Stays in the existing CF account. Outbound-only (NAT-friendly behind the FritzBox). Drops Caddy + Let's Encrypt cleanly. (Tailscale Funnel would force a `*.ts.net` hostname and reverse the "no public internet on studio" posture.) |
| 2 | Container runtime | **None — fully native** | With CF Tunnel, Caddy is gone and the MCP server runs as native Node. The only thing that ever needed a runtime was headless Obsidian — and `studio` has a real GUI session, so native `Obsidian.app` runs directly. No Docker/colima/OrbStack. |
| 3 | Vault / Obsidian model | **Native Obsidian against the real `/Users/bp/vault`** | The real vault, Obsidian Sync, the Local REST API plugin, and the Tasks plugin are **already installed and enabled** on `studio`. The MCP server talks to that running instance on `127.0.0.1:27123`. No separate containerized vault copy. |
| 4 | Always-on / restart | **Auto-login `bp` + login items + `cloudflared` LaunchDaemon** | FileVault is **off**, so auto-login is clean. Obsidian + MCP start in `bp`'s GUI session; `cloudflared` runs as a system daemon. Endpoint returns unattended after reboot/power loss. Sleep is already disabled (`disablesleep 1`). |

## 3. Verified facts about `studio` (probed 2026-05-29)

- User `bp` (admin); `bp` currently logged in at the console (`/dev/console` owned by `bp`).
- `/Users/bp/vault` exists, live (updated daily), registered as the open Obsidian vault.
- `/Applications/Obsidian.app` installed; **not currently running**.
- `.obsidian/community-plugins.json` enables `obsidian-local-rest-api` **and** `obsidian-tasks-plugin`.
  REST API plugin dir is populated (`main.js`, `data.json`).
- Obsidian Sync configured (`.sync.lock` touched same day).
- Node `v24.11.1` installed via nvm under `bp`.
- **FileVault is OFF**; auto-login currently **not** set.
- Tailscale is installed and boot-resilient (separate openclaw concern; unrelated to this ingress).

## 4. Target architecture

```mermaid
graph LR
    claude["claude.ai"] -->|"https mcp-obs.ben-peter.com/mcp"| cfedge["Cloudflare edge<br/>(TLS, DNS — unchanged host)"]
    cfedge -->|"tunnel"| cfd["cloudflared<br/>(LaunchDaemon)"]
    cfd -->|"http 127.0.0.1:3000"| mcp["MCP server<br/>native Node 24, cyanheads@57cce88<br/>(LaunchAgent, bp)"]
    mcp -->|"http 127.0.0.1:27123"| obs["Obsidian.app (native)<br/>REST API plugin<br/>(login item, bp)"]
    obs --> vault["/Users/bp/vault"]
    obs -->|"Obsidian Sync"| sync["other devices"]
    worker["Cloudflare Worker<br/>OAuth + /introspect<br/>(UNCHANGED)"]
    cfedge -. "PRM points here" .-> worker
    mcp -. "token introspection" .-> worker
```

### What each Hetzner container becomes

| Hetzner (Docker) | Mac Studio (native) |
|------------------|---------------------|
| `caddy` (HTTPS, reverse proxy, ACME) | **Deleted.** `cloudflared` does ingress + TLS at the CF edge. The one thing Caddy uniquely served — the Protected Resource Metadata at `/.well-known/oauth-protected-resource` — moves to a ~15-line local responder behind a path-based ingress rule (the MCP server itself 404s on it — confirmed; see §6). |
| `obsidian` (`linuxserver/obsidian` + KasmVNC) | **Deleted.** Native `Obsidian.app` under `bp`'s GUI session. No web-VNC. |
| `obsidian-mcp` (built `cyanheads@57cce88`) | **Native Node process.** Clone `cyanheads@57cce88`, `npm ci && npm run build`, run `node dist/index.js` under a LaunchAgent. |

## 5. Ingress + certs (Cloudflare Tunnel)

> **UPDATE 2026-05-29 (during execution):** `ben-peter.com` DNS is hosted at **domaindiscount24**, NOT
> Cloudflare — so `cloudflared tunnel route dns` cannot manage `mcp-obs.ben-peter.com`. Decision: host
> the MCP endpoint at a **new hostname on an existing Cloudflare zone**:
> **`obsidian-mcp.mostly-hallucinations.com`**. The hostname below changes accordingly. Consequences:
> (a) the Worker needs **no change** (verified: it has no hardcoded resource/audience for the MCP host);
> (b) the cutover is **simpler and safer** — the new hostname is created fresh and tested in parallel
> while the old Hetzner endpoint keeps serving; "cutover" = re-point the claude.ai connector to the new
> URL; rollback = keep using the old connector. There is **no production A-record flip** (§9/Plan Task 12
> are simplified at execution time).

1. Install on `studio`: `brew install cloudflared`.
2. `cloudflared tunnel login` (one-time browser auth; **needs Ben** — see §11).
3. Create a named tunnel, e.g. `cloudflared tunnel create obsidian-mcp-studio`. This writes
   a credentials JSON under `~/.cloudflared/`.
4. Config `~/.cloudflared/config.yml`:
   ```yaml
   tunnel: <tunnel-id>
   credentials-file: /Users/bp/.cloudflared/<tunnel-id>.json
   ingress:
     - hostname: mcp-obs.ben-peter.com
       service: http://127.0.0.1:3000
     - service: http_status:404
   ```
5. `cloudflared tunnel route dns obsidian-mcp-studio mcp-obs.ben-peter.com` — creates/updates
   the CNAME in Cloudflare DNS pointing the existing hostname at the tunnel (**this is the
   cutover flip**; see §9).
6. `sudo cloudflared service install` → installs a system **LaunchDaemon** that runs the
   tunnel at boot, independent of GUI login.

**TLS:** terminated at the Cloudflare edge on `mcp-obs.ben-peter.com` (CF-managed). No
Let's Encrypt, no port 80/443 inbound on studio, no FritzBox port-forwarding.

## 6. Protected Resource Metadata (the one Caddy job to re-home) — RESOLVED

**Investigated 2026-05-29 against the live deployment:** the MCP server returns **404** for
`/.well-known/oauth-protected-resource`; **Caddy is the sole source** (response carries
`server: Caddy`). So the pinned `cyanheads@57cce88` does **not** serve PRM — it must be
re-homed on the Mac side. Caddy returned exactly:
```json
{ "resource": "https://mcp-obs.ben-peter.com",
  "authorization_servers": ["https://obsidian-mcp-oauth-proxy.benpeter.workers.dev"],
  "bearer_methods_supported": ["header"],
  "scopes_supported": ["mcp"] }
```
`cloudflared` cannot emit a static body itself (ingress maps to services, not literals), so:

- **B1 (chosen) — tiny local static responder + path-based ingress.** A ~15-line responder
  (Bun is already installed on studio) bound to `127.0.0.1:8081` serving only that path, with
  a path-matched `cloudflared` ingress rule ahead of the `/mcp` rule:
  ```yaml
  ingress:
    - hostname: mcp-obs.ben-peter.com
      path: /.well-known/oauth-protected-resource
      service: http://127.0.0.1:8081
    - hostname: mcp-obs.ben-peter.com
      service: http://127.0.0.1:3000
    - service: http_status:404
  ```
  Self-contained, fully on studio, no `cyanheads` code change (keeps the pin). Runs as its own
  small LaunchAgent. **Verify** `cloudflared` ingress `path` regex semantics for the installed
  version at implementation time.
- **B2 (alternative) — Cloudflare-edge static response.** A Worker route / Snippet on
  `mcp-obs.ben-peter.com/.well-known/oauth-protected-resource` returns the JSON at the edge;
  studio then only serves `/mcp`. Zero extra studio process, but adds CF config. Keep as
  fallback if the path-ingress route is fiddly.
- Not chosen: patching `cyanheads` to serve PRM (breaks the "purely infrastructural, keep the
  pin" goal — that belongs to the smart-server rewrite).

## 7. Native MCP server

- Clone `cyanheads/obsidian-mcp-server` at **`57cce88`** (preserve pin — keep the migration
  purely infrastructural, no behavior drift).
- **Version bump considered and rejected (investigated 2026-05-29).** The `introspection` mode
  is **not upstream** — PR #33 is still **open/unmerged** (last touched 2026-02-05), and the
  latest release **v3.2.2** lists only `none`/`jwt`/`oauth` (the v3.x refactor moved the auth
  tree). `57cce88` is the commit carrying that PR. Upgrading would *drop the auth mode this
  architecture depends on* unless PR #33 is rebased onto v3.2.2 and the whole token chain
  re-tested — a real project, and **throwaway** since the smart-server rewrite replaces this
  server entirely. Keep the pin; treat any bump as separate work.
- `npm ci && npm run build`; run `node dist/index.js`.
- Env contract = **the live Hetzner container env** (source of truth), adapted for native:

  | Var | Hetzner value | Mac Studio value |
  |-----|---------------|------------------|
  | `MCP_AUTH_MODE` | `introspection` | unchanged |
  | `MCP_TRANSPORT_TYPE` | `http` | unchanged |
  | `MCP_HTTP_HOST` | `0.0.0.0` | `127.0.0.1` (tunnel is local) |
  | `MCP_HTTP_PORT` | `3000` | unchanged |
  | `MCP_LOG_LEVEL` | `info` | unchanged |
  | `OBSIDIAN_BASE_URL` | `http://obsidian:27123` | `http://127.0.0.1:27123` |
  | `OBSIDIAN_VERIFY_SSL` | `false` | `false` (or drop; plain HTTP) |
  | `OBSIDIAN_API_KEY` | (secret) | from studio's REST API plugin `data.json` |
  | `TOKEN_INTROSPECTION_URL` | `https://obsidian-mcp-oauth-proxy.benpeter.workers.dev/introspect` | unchanged |

- **Introspection auth — RESOLVED (read the middleware source 2026-05-29).** The introspection
  call is **unauthenticated** in the live deployment. `tokenIntrospectionMiddleware.js` adds
  HTTP Basic client auth **only if both** `TOKEN_INTROSPECTION_CLIENT_ID` *and*
  `TOKEN_INTROSPECTION_CLIENT_SECRET` are set; the live container sets **neither**, so it sends
  a bare `POST` with just `token=…`. The Worker's `/introspect` accepts that. → Port exactly:
  set `MCP_AUTH_MODE`, `TOKEN_INTROSPECTION_URL`, and the Obsidian + transport vars; set **no**
  introspection secret. The `.env` keys `MCP_PROXY_SECRET` / `OAUTH_ISSUER_URL` /
  `OAUTH_AUDIENCE` are **dead config** — not passed into the container; drop them.
- **Security posture (tested 2026-05-29, unchanged by the move):**
  - *Layer 1 — vault access control: solid.* Every `/mcp` request needs a Bearer token,
    validated via introspection; no token → `401`. Tokens come only from GitHub OAuth + email
    whitelist. Reused Worker + same hostname → identical protection after the move.
  - *Layer 2 — the `/introspect` endpoint itself: open.* `POST /introspect` with a junk token
    returns `200 {"active":false}` with or without credentials — it ignores auth. This is a
    token-validity **oracle only** (no vault access; real tokens still required downstream).
    The `INTROSPECTION_SECRET` protection described in `CLAUDE.md`/README is **not deployed**.
- **Layer-2 hardening — DEFERRED (decided 2026-05-29, out of scope).** Port the open behavior
  as-is. Closing it later is a coordinated change: the deployed middleware only sends HTTP
  **Basic** `client_id:client_secret` (not the Bearer scheme the docs describe), so hardening
  means setting `TOKEN_INTROSPECTION_CLIENT_ID` + `_SECRET` on the MCP side **and** making the
  Worker require Basic creds. Track as a follow-up or fold into the smart-server rewrite.

### REST API plugin (native)

- Bind to `127.0.0.1:27123`, plain HTTP, insecure server enabled — same as Docker but
  loopback-only instead of `0.0.0.0` (no longer crossing a container boundary, so not exposed).
- Confirm `OBSIDIAN_API_KEY` matches the plugin's `data.json` key.

## 8. Always-on / restart

| Component | Mechanism | Starts at |
|-----------|-----------|-----------|
| `cloudflared` | system **LaunchDaemon** (`cloudflared service install`) | boot |
| Auto-login `bp` | System Settings → Users → auto-login (clean: FileVault off) | boot → GUI session |
| `Obsidian.app` | login item (or LaunchAgent) in `bp`'s session | login |
| MCP server | **LaunchAgent** under `bp` (`KeepAlive`, resolves Node via login shell / absolute nvm path) | login |
| Sleep | already `disablesleep 1` via existing `pmset` (openclaw setup) | n/a |

Boot sequence after power loss: daemon `cloudflared` comes up (gets connection-refused until
MCP is up, retries) → `bp` auto-logs-in → Obsidian + MCP LaunchAgents start → endpoint live.

**Note (from openclaw runbook):** the MCP server only needs Node + network; it could be a
LaunchDaemon, but a LaunchAgent under `bp` is simplest because Obsidian must be in `bp`'s GUI
session anyway and Node is installed under `bp`.

## 9. Cutover sequence (zero forced downtime)

Run both in parallel, flip DNS only after the Mac side is verified green.

1. **Stand up studio** fully (cloudflared tunnel created but **not yet routed to the live
   hostname**; test via the tunnel's `*.cfargotunnel.com` or a temporary hostname).
2. **Verify on studio (local):**
   - `curl -s http://127.0.0.1:27123/` → `{"status":"OK"}` (REST API up)
   - `curl -s http://127.0.0.1:3000/mcp` → `401` (MCP up, auth enforced = healthy)
3. **Verify through the tunnel** on the temp hostname: `401` on `/mcp`, PRM JSON on
   `/.well-known/oauth-protected-resource`.
4. **Flip DNS:** `cloudflared tunnel route dns ... mcp-obs.ben-peter.com`. Cloudflare updates
   the CNAME from the Hetzner A-record to the tunnel. (Hetzner stays running.)
5. **Verify end-to-end from claude.ai:** the existing connector (`https://mcp-obs.ben-peter.com/mcp`)
   re-auths via the unchanged Worker and lists tools. Confirm a read and a write round-trip.
6. **Soak** for a few days (incl. at least one studio reboot to prove auto-restart).
7. **Decommission Hetzner** (see §10).

## 10. Fate of Terraform + GitHub Actions + Hetzner

- **Retire** the Hetzner-specific workflows: `deploy.yml`, `update.yml`,
  `configure-api-key.yml`, `toggle-gui.yml`.
- **Decommission the Hetzner box.** Because there is **no local tfstate** (state lived only
  in GitHub Actions, and the state artifact upload was removed during the security audit),
  `terraform destroy` locally will likely find nothing. Tear down via:
  - the **`destroy.yml` workflow** if it can still resolve state, **or**
  - the **Hetzner Cloud console / API** directly (`HCLOUD_TOKEN` in `~/.secrets`) — delete
    the server + IPv4 + firewall. This is the reliable path. **Flag for Ben.**
- After teardown: remove `terraform/`, `scripts/cloud-init.yml`, the Hetzner workflows, and
  the Caddy/Docker-Compose Hetzner artifacts.
- **Replace the deploy path** with a thin, documented **studio setup script + runbook**
  (hand-managed home box — no IaC). Lean by design: install cloudflared, clone+build the MCP
  server, drop the LaunchAgent/LaunchDaemon plists, configure Obsidian. Add a
  `.claude/memory` entry for studio ops mirroring the existing Hetzner runbook.

## 11. What stays unchanged

- **Cloudflare Worker** (OAuth 2.1, PKCE, CSRF, DCR, email whitelist, cookie security,
  `/introspect`). No code change.
- **The hostname `mcp-obs.ben-peter.com`** → Worker resource metadata, allowed origins, and
  the **claude.ai connector URL** are all untouched. Only the DNS record type/target changes
  (A-record → tunnel CNAME).
- **Token introspection contract** between MCP server and Worker.
- The **GitHub OAuth app** and its callback URL.

## 12. Secrets / inputs needed from Ben

| Item | Why | When |
|------|-----|------|
| `cloudflared tunnel login` (browser) | One-time CF auth on studio | §5 step 2 |
| `OBSIDIAN_API_KEY` | From studio REST API plugin `data.json` (or regenerate + update) | §7 |
| Confirm auto-login + FileVault-off security trade-off | Physical access = full access on this home box | already accepted (decision 4) |
| Hetzner teardown method | `destroy.yml` vs Hetzner API directly | §10 |
| Obsidian Sync stays logged in on studio | Source of vault freshness | already true |

## 13. Risks & open items

- **Obsidian must stay running** in `bp`'s session for the MCP server to function. If Obsidian
  crashes or `bp`'s session ends, the endpoint 500s on vault ops. Mitigate with a LaunchAgent
  keep-alive / health check (and the soak test in §9.6).
- **Shared live vault:** MCP writes land directly in `/Users/bp/vault` (the same vault used on
  `studio` and synced to other devices). This is intended, but means no isolation from daily
  use; Obsidian Sync handles multi-device merge as normal.
- **PRM re-homing** (§6) — *resolved:* local responder + path ingress (B1). Residual: confirm
  `cloudflared` ingress `path` regex syntax for the installed version when building the config.
- **Introspection auth env** (§7) — *resolved:* unauthenticated call; port `TOKEN_INTROSPECTION_URL`
  only, drop the dead `.env` keys. No residual.
- Tailscale tailnet key expiry (2026-11-09) is an **openclaw** concern, not this ingress — noted
  only so it isn't conflated.

## 14. Out of scope

- The "smart server" LLM rewrite (the untracked `obsidian-smart-mcp-server` in `mcp-server/src/`
  — official MCP SDK + Anthropic SDK; Phase-1 MVP only: `manage_task` + `raw_vault_operation`;
  never committed/deployed).
- Anthropic API key wiring (only relevant to the rewrite).

**Forward-compatibility note:** the smart server still uses the Obsidian **Local REST API**
(`obsidian-client.ts`, same as cyanheads — it does **not** do direct file access). So the native
architecture here works for both servers; a later cyanheads → smart-server swap is just changing
which `node dist/index.js` the MCP LaunchAgent runs — same tunnel, Obsidian, and introspection
auth. The migration and the rewrite are orthogonal.
