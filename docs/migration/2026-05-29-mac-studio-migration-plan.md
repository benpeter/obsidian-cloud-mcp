# Hetzner → Mac Studio Migration Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Relocate the Obsidian Cloud MCP endpoint from the Hetzner `cx23` Docker host to the always-on Mac Studio M1 (`studio`), running everything natively (no container runtime), reachable from claude.ai via a Cloudflare Tunnel, with the Cloudflare Worker OAuth layer and the `mcp-obs.ben-peter.com` hostname unchanged.

**Architecture:** `cloudflared` (system LaunchDaemon) tunnels `mcp-obs.ben-peter.com` to a native Node MCP server (`cyanheads/obsidian-mcp-server@57cce88`, LaunchAgent) on `127.0.0.1:3000`, which talks to native `Obsidian.app` + Local REST API plugin on `127.0.0.1:27123` against the real `/Users/bp/vault`. A ~20-line static responder serves the OAuth Protected Resource Metadata that Caddy used to serve. Auto-login for `bp` + login items make it survive reboots. The full design is in `docs/migration/2026-05-29-mac-studio-migration-design.md`.

**Tech Stack:** macOS launchd, cloudflared, Node 24 (nvm), Obsidian + Local REST API plugin, Cloudflare DNS/Tunnel API, Hetzner Cloud API.

---

## Execution corrections (discovered 2026-05-29 during run — supersede the tasks below)

1. **Hostname:** `obsidian-mcp.mostly-hallucinations.com` (ben-peter.com DNS isn't on Cloudflare). See Phase D note.
2. **MCP source (Task 6):** the deployed server is **`benpeter/obsidian-mcp-server` @ `92ebb79`** (introspection
   PR #33 + Hono fix PR #32), **not** `cyanheads@57cce88` (which lacks the `introspection` auth mode and made
   the server refuse to start). Commit `92ebb79` is not cleanly re-fetchable from the fork; the working tree was
   reproduced by copying the source out of the running Hetzner container, then `npm ci && npm run build`.
3. **cloudflared (Task 9):** `cloudflared service install` produced a no-op daemon (bare `cloudflared`).
   Replaced with our own LaunchDaemon `studio/launchd/com.benpeter.cloudflared.plist`
   (`/Library/LaunchDaemons/com.benpeter.cloudflared.plist`, root:wheel 644).
4. **Wrappers:** pinned to an absolute node path (`/Users/bp/.nvm/versions/node/v24.11.1/bin/node`) for launchd determinism.
5. **Status:** Phases A, B0, B, C(partial) done — all three services run as persistent daemons and the public
   endpoint returns `401` + PRM. Remaining: reboot recovery test (Task 10 Step 3), claude.ai cutover (Task 12 Step 4),
   then Phase E.

## Conventions & facts (read once)

- This repo lives on the local machine (`silver-air`). All remote commands target `studio` via the
  pre-configured SSH alias `ssh studio` (user `bp`). Verify with: `ssh studio hostname` → `studio`.
- Hetzner stays **running** until the soak passes (Phase E). Hetzner IP for rollback: `188.245.154.124`.
- Secrets live in `~/.secrets` on the local machine (`source ~/.secrets`): `CLOUDFLARE_API_TOKEN`,
  `TF_VAR_zone_id` (Cloudflare zone for ben-peter.com), `HCLOUD_TOKEN` (Hetzner).
- Studio paths created by this plan:
  - `/Users/bp/obsidian-mcp/` — server clone, wrapper, env, responder, logs
  - `/Users/bp/.cloudflared/` — tunnel credentials + config
  - `/Users/bp/Library/LaunchAgents/` — user LaunchAgents
- **Steps marked 🟡 NEEDS BEN are interactive** (browser auth / console GUI). Pause and hand off; do
  not attempt to automate them. Suggest Ben run them via the `! <command>` prompt prefix where noted.
- Known hostnames (verified 2026-05-29): MCP host `mcp-obs.ben-peter.com`; Worker
  `https://obsidian-mcp-oauth-proxy.benpeter.workers.dev` (introspection at `/introspect`).

---

## Phase A — Repo artifacts (local, on a branch)

### Task 0: Create the working branch

**Files:** none

- [ ] **Step 1: Branch off main**

Run:
```bash
cd /Users/ben/github/benpeter/obsidian-cloud-mcp
git checkout -b migrate/mac-studio
```
Expected: `Switched to a new branch 'migrate/mac-studio'`

- [ ] **Step 2: Confirm clean-ish status**

Run: `git status -s | grep -v '^??' | head`
Expected: only the smart-server-track tracked modifications already present (docker-compose, terraform, workflows). Do **not** stage or revert those here; they are removed in Phase E.

---

### Task 1: PRM static responder

**Files:**
- Create: `studio/prm-responder.mjs`

- [ ] **Step 1: Write the responder** (Node built-ins only, no dependencies)

```javascript
// studio/prm-responder.mjs
// Serves the OAuth Protected Resource Metadata (RFC 9728) that Caddy used to serve.
// Bound to loopback; exposed publicly only via the cloudflared path-ingress rule.
import { createServer } from 'node:http';

const HOST = '127.0.0.1';
const PORT = 8081;
const WELL_KNOWN = '/.well-known/oauth-protected-resource';

const BODY = JSON.stringify({
  resource: 'https://mcp-obs.ben-peter.com',
  authorization_servers: ['https://obsidian-mcp-oauth-proxy.benpeter.workers.dev'],
  bearer_methods_supported: ['header'],
  scopes_supported: ['mcp'],
});

createServer((req, res) => {
  if (req.method === 'GET' && req.url === WELL_KNOWN) {
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(BODY);
    return;
  }
  res.writeHead(404, { 'Content-Type': 'text/plain' });
  res.end('Not Found');
}).listen(PORT, HOST, () => {
  console.log(`PRM responder listening on http://${HOST}:${PORT}${WELL_KNOWN}`);
});
```

- [ ] **Step 2: Smoke-test it locally**

Run:
```bash
node studio/prm-responder.mjs &
sleep 1
curl -s http://127.0.0.1:8081/.well-known/oauth-protected-resource; echo
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8081/anything-else
kill %1
```
Expected: first curl prints the JSON; second prints `404`.

- [ ] **Step 3: Commit**

```bash
git add studio/prm-responder.mjs
git commit -m "feat(studio): add OAuth Protected Resource Metadata responder"
```

---

### Task 2: cloudflared tunnel config template

**Files:**
- Create: `studio/cloudflared/config.yml`

- [ ] **Step 1: Write the config template** (tunnel id filled in during Task 5)

```yaml
# studio/cloudflared/config.yml
# Deployed to /Users/bp/.cloudflared/config.yml on studio.
# Replace __TUNNEL_ID__ with the id from `cloudflared tunnel create` (Task 5).
tunnel: __TUNNEL_ID__
credentials-file: /Users/bp/.cloudflared/__TUNNEL_ID__.json

ingress:
  # PRM is static and served by the local responder (the MCP server 404s on it).
  # `path` is a regex; the dot is escaped. First matching rule wins, so this precedes /mcp.
  - hostname: mcp-obs.ben-peter.com
    path: /\.well-known/oauth-protected-resource
    service: http://127.0.0.1:8081
  - hostname: mcp-obs.ben-peter.com
    service: http://127.0.0.1:3000
  - service: http_status:404
```

- [ ] **Step 2: Commit**

```bash
git add studio/cloudflared/config.yml
git commit -m "feat(studio): add cloudflared tunnel config template"
```

---

### Task 3: MCP run wrapper, env template, and launchd plists

**Files:**
- Create: `studio/start-mcp.sh`
- Create: `studio/start-prm.sh`
- Create: `studio/mcp.env.example`
- Create: `studio/launchd/com.benpeter.obsidian-mcp.plist`
- Create: `studio/launchd/com.benpeter.obsidian-prm.plist`
- Create: `studio/launchd/com.benpeter.obsidian-launch.plist`

- [ ] **Step 1: MCP wrapper** (resolves Node via nvm, loads env, waits for Obsidian, execs server)

```bash
# studio/start-mcp.sh
#!/bin/bash
set -euo pipefail

export NVM_DIR="/Users/bp/.nvm"
# shellcheck disable=SC1091
[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"
nvm use 24 >/dev/null 2>&1 || true

# Load env (incl. OBSIDIAN_API_KEY); mcp.env is deployed separately and not committed.
set -a
# shellcheck disable=SC1091
. /Users/bp/obsidian-mcp/mcp.env
set +a

# Wait up to ~60s for the Obsidian REST API to come up after login.
for _ in $(seq 1 30); do
  if curl -fsS -o /dev/null "http://127.0.0.1:27123/" 2>/dev/null; then break; fi
  sleep 2
done

cd /Users/bp/obsidian-mcp/server
exec node dist/index.js
```

- [ ] **Step 2: PRM wrapper**

```bash
# studio/start-prm.sh
#!/bin/bash
set -euo pipefail
export NVM_DIR="/Users/bp/.nvm"
# shellcheck disable=SC1091
[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"
nvm use 24 >/dev/null 2>&1 || true
exec node /Users/bp/obsidian-mcp/prm-responder.mjs
```

- [ ] **Step 3: Env template** (no secrets committed)

```bash
# studio/mcp.env.example
# Copy to /Users/bp/obsidian-mcp/mcp.env on studio and fill OBSIDIAN_API_KEY (Task 7). chmod 600.
MCP_AUTH_MODE=introspection
MCP_TRANSPORT_TYPE=http
MCP_HTTP_HOST=127.0.0.1
MCP_HTTP_PORT=3000
MCP_LOG_LEVEL=info
OBSIDIAN_BASE_URL=http://127.0.0.1:27123
OBSIDIAN_VERIFY_SSL=false
OBSIDIAN_API_KEY=__FILL_FROM_DATA_JSON__
TOKEN_INTROSPECTION_URL=https://obsidian-mcp-oauth-proxy.benpeter.workers.dev/introspect
```

- [ ] **Step 4: MCP LaunchAgent**

```xml
<!-- studio/launchd/com.benpeter.obsidian-mcp.plist -->
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.benpeter.obsidian-mcp</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>/Users/bp/obsidian-mcp/start-mcp.sh</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>StandardOutPath</key><string>/Users/bp/obsidian-mcp/logs/mcp.out.log</string>
  <key>StandardErrorPath</key><string>/Users/bp/obsidian-mcp/logs/mcp.err.log</string>
</dict>
</plist>
```

- [ ] **Step 5: PRM LaunchAgent**

```xml
<!-- studio/launchd/com.benpeter.obsidian-prm.plist -->
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.benpeter.obsidian-prm</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>/Users/bp/obsidian-mcp/start-prm.sh</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>StandardOutPath</key><string>/Users/bp/obsidian-mcp/logs/prm.out.log</string>
  <key>StandardErrorPath</key><string>/Users/bp/obsidian-mcp/logs/prm.err.log</string>
</dict>
</plist>
```

- [ ] **Step 6: Obsidian auto-launch LaunchAgent** (opens the app in `bp`'s GUI session at login)

```xml
<!-- studio/launchd/com.benpeter.obsidian-launch.plist -->
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.benpeter.obsidian-launch</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/bin/open</string>
    <string>-a</string>
    <string>/Applications/Obsidian.app</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><false/>
</dict>
</plist>
```

- [ ] **Step 7: Make wrappers executable and lint**

Run:
```bash
chmod +x studio/start-mcp.sh studio/start-prm.sh
shellcheck studio/start-mcp.sh studio/start-prm.sh
```
Expected: shellcheck exits 0 (the `# shellcheck disable` directives cover the nvm/env sourcing).

- [ ] **Step 8: Commit**

```bash
git add studio/start-mcp.sh studio/start-prm.sh studio/mcp.env.example studio/launchd/
git commit -m "feat(studio): add MCP/PRM run wrappers, env template, and launchd agents"
```

---

### Task 4: Studio runbook

**Files:**
- Create: `studio/README.md`

- [ ] **Step 1: Write the runbook**

```markdown
# Studio deployment (Obsidian Cloud MCP, native)

Replaces the Hetzner Docker host. Everything runs natively on `studio` as user `bp`.

## Components
- `cloudflared` — system LaunchDaemon, tunnels `mcp-obs.ben-peter.com` → `127.0.0.1:3000`
  (and `/.well-known/oauth-protected-resource` → `127.0.0.1:8081`). Config: `~/.cloudflared/config.yml`.
- MCP server — `cyanheads/obsidian-mcp-server@57cce88`, native Node 24, LaunchAgent
  `com.benpeter.obsidian-mcp`. Source: `/Users/bp/obsidian-mcp/server`. Env: `/Users/bp/obsidian-mcp/mcp.env`.
- PRM responder — `com.benpeter.obsidian-prm` (`/Users/bp/obsidian-mcp/prm-responder.mjs`).
- Obsidian — native `Obsidian.app`, REST API plugin on `127.0.0.1:27123`, vault `/Users/bp/vault`.
  Auto-opened by `com.benpeter.obsidian-launch` at login; `bp` auto-logs-in.

## Health checks
```bash
curl -s http://127.0.0.1:27123/ ; echo                         # {"status":"OK"} — REST API up
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3000/mcp   # 401 — MCP up, auth enforced
curl -s http://127.0.0.1:8081/.well-known/oauth-protected-resource   # PRM JSON
curl -s -o /dev/null -w '%{http_code}\n' https://mcp-obs.ben-peter.com/mcp  # 401 via tunnel
```

## Restart
```bash
launchctl kickstart -k gui/$(id -u bp)/com.benpeter.obsidian-mcp     # MCP server
launchctl kickstart -k gui/$(id -u bp)/com.benpeter.obsidian-prm     # PRM responder
sudo launchctl kickstart -k system/com.cloudflare.cloudflared        # tunnel
```

## Logs
- MCP: `/Users/bp/obsidian-mcp/logs/mcp.{out,err}.log`
- PRM: `/Users/bp/obsidian-mcp/logs/prm.{out,err}.log`
- cloudflared: `sudo launchctl print system/com.cloudflare.cloudflared` (and its configured log path)

## Upgrade the MCP server
```bash
cd /Users/bp/obsidian-mcp/server && git fetch && git checkout <new-sha> && npm ci && npm run build
launchctl kickstart -k gui/$(id -u bp)/com.benpeter.obsidian-mcp
```
```

- [ ] **Step 2: Commit**

```bash
git add studio/README.md
git commit -m "docs(studio): add native deployment runbook"
```

---

## Phase B0 — Front-loaded interactive setup (🟡 NEEDS BEN — do all at once, up front)

Batch every interactive step that has **no dependency** on the automated work, so Ben is interrupted
once at the start instead of repeatedly. The only interactive steps that **cannot** move here are
verifications of finished work: the reboot recovery check (Task 10 Step 3), the claude.ai end-to-end
test (Task 12 Step 4), and the Hetzner-teardown / smart-server-disposition confirmations (Tasks 13, 15).
Everything else happens now. (`sudo` over `ssh studio` is passwordless, so daemon install and reboot are
**not** interactive and stay in their automated tasks.)

Run Phase A first (repo artifacts), then this batch, then the automated tasks run uninterrupted to cutover.

- [ ] **B0.1 — Obsidian + REST API ready.** Open `Obsidian.app` on studio with vault `/Users/bp/vault`.
  Ensure Local REST API → non-encrypted HTTP server is enabled on `127.0.0.1:27123`. Verify:
  ```bash
  ssh studio 'curl -s http://127.0.0.1:27123/ ; echo'
  ```
  Expected: `{"status":"OK"...}`. (Satisfies Task 7 Step 1.)

- [ ] **B0.2 — Enable auto-login for `bp`.** System Settings → Users & Groups → Automatically log in as
  → `bp` (enter password). This is the one step that needs the account password / GUI. Verify:
  ```bash
  ssh studio 'sudo defaults read /Library/Preferences/com.apple.loginwindow autoLoginUser'
  ```
  Expected: `bp`. (Satisfies Task 10 Step 1.)

- [ ] **B0.3 — Install cloudflared, authenticate, create the tunnel.**
  ```bash
  ssh studio 'eval "$(/opt/homebrew/bin/brew shellenv)" && brew install cloudflared && cloudflared --version'
  ```
  Then the browser auth (Ben runs via the `!` prefix):
  ```
  ! ssh studio '/opt/homebrew/bin/cloudflared tunnel login'
  ```
  Then create the tunnel and **record the UUID**:
  ```bash
  ssh studio '/opt/homebrew/bin/cloudflared tunnel create obsidian-mcp-studio'
  ssh studio '/opt/homebrew/bin/cloudflared tunnel list'
  ```
  Expected: `cert.pem` written, `Created tunnel ... with id <UUID>`. (Satisfies Task 5.)

> After B0.1–B0.3, the executor runs Tasks 6, 8, 9, 11 with **no further interruption** until the
> cutover gate (Task 12 Step 4). Tasks 5, 7 Step 1, and 10 Step 1 are already done here — when reached,
> just confirm their verify commands still pass.

---

## Phase B — Provision studio

### Task 5: Install cloudflared and create the tunnel — *(done in Phase B0; verify only)*

**Files:** none (remote studio state)

- [ ] **Step 1: Install cloudflared on studio**

Run:
```bash
ssh studio 'eval "$(/opt/homebrew/bin/brew shellenv)" && brew install cloudflared && cloudflared --version'
```
Expected: prints a `cloudflared version 2026.x.x` line.

- [ ] **Step 2: 🟡 NEEDS BEN — authenticate cloudflared (browser)**

This opens a browser for Cloudflare login + zone authorization. Have Ben run it on studio (or via
Screen Sharing). Suggest Ben paste into his prompt:
```
! ssh studio '/opt/homebrew/bin/cloudflared tunnel login'
```
Expected: writes `/Users/bp/.cloudflared/cert.pem`. Verify: `ssh studio 'ls -l ~/.cloudflared/cert.pem'`.

- [ ] **Step 3: Create the named tunnel**

Run:
```bash
ssh studio '/opt/homebrew/bin/cloudflared tunnel create obsidian-mcp-studio'
ssh studio '/opt/homebrew/bin/cloudflared tunnel list'
```
Expected: prints `Created tunnel obsidian-mcp-studio with id <UUID>` and a credentials file
`~/.cloudflared/<UUID>.json`. **Record the UUID** — it's needed in Task 9.

---

### Task 6: Clone and build the MCP server natively

**Files:** none (remote studio state)

- [ ] **Step 1: Clone at the pinned commit and build**

Run:
```bash
ssh studio 'bash -lc "
  set -e
  mkdir -p /Users/bp/obsidian-mcp/logs
  cd /Users/bp/obsidian-mcp
  rm -rf server
  git clone https://github.com/cyanheads/obsidian-mcp-server.git server
  cd server
  git checkout 57cce8836261b6014e8f82c9b100896cf87e48b3
  nvm use 24 || true
  npm ci
  npm run build
  ls dist/index.js
"'
```
Expected: ends by printing `dist/index.js`.
**If `git checkout` fails** (commit not in default clone): run
`cd server && git fetch origin pull/33/head && git checkout 57cce8836261b6014e8f82c9b100896cf87e48b3`,
then `npm ci && npm run build`.
**If `npm ci`/`build` fails on Node 24:** `nvm install 20 && nvm use 20`, re-run `npm ci && npm run build`,
and change `nvm use 24` → `nvm use 20` in `studio/start-mcp.sh` (re-deploy in Task 8).

---

### Task 7: Configure the Obsidian REST API and capture the key

**Files:** none (remote studio state)

- [ ] **Step 1: 🟡 NEEDS BEN — ensure Obsidian is running with the vault open**

The REST API plugin is already installed + enabled (verified 2026-05-29). It only serves while
Obsidian runs. Have Ben open Obsidian on studio (vault `/Users/bp/vault`) if not already open.
Verify the loopback API is up:
```bash
ssh studio 'curl -s http://127.0.0.1:27123/ ; echo'
```
Expected: `{"status":"OK"...}`. If connection refused, the insecure HTTP server is off — proceed to Step 2.

- [ ] **Step 2: Read the plugin config (key + binding)**

Run:
```bash
ssh studio 'cat "/Users/bp/vault/.obsidian/plugins/obsidian-local-rest-api/data.json"'
```
Expected: JSON containing `apiKey`, and binding fields. Confirm an HTTP (non-TLS) server on port
`27123` bound to loopback. The relevant keys are typically `apiKey`, `enableInsecureServer`
(must be `true`), `insecureServerPort` (`27123`), and `bindingHost`.
**If the insecure server is disabled or bound elsewhere:** 🟡 NEEDS BEN — in Obsidian → Settings →
Local REST API, enable the non-encrypted HTTP server on `27123` (binding host `127.0.0.1` is fine
for native — no `0.0.0.0` needed since the MCP server is on the same host). Re-run Step 1 to confirm `OK`.

- [ ] **Step 3: Record the API key** for Task 8 (do not print it into committed files or logs).

Run (writes only to the operator's terminal):
```bash
ssh studio 'python3 -c "import json,sys;print(json.load(open(\"/Users/bp/vault/.obsidian/plugins/obsidian-local-rest-api/data.json\"))[\"apiKey\"])"'
```
Expected: a hex string. Keep it for the next task.

---

### Task 8: Deploy artifacts to studio and start the local services

**Files:** none (copies committed artifacts to studio)

- [ ] **Step 1: Copy artifacts**

Run:
```bash
cd /Users/ben/github/benpeter/obsidian-cloud-mcp
scp studio/prm-responder.mjs studio/start-mcp.sh studio/start-prm.sh studio/mcp.env.example \
    studio:/Users/bp/obsidian-mcp/
ssh studio 'chmod +x /Users/bp/obsidian-mcp/start-mcp.sh /Users/bp/obsidian-mcp/start-prm.sh'
scp studio/launchd/com.benpeter.obsidian-mcp.plist \
    studio/launchd/com.benpeter.obsidian-prm.plist \
    studio/launchd/com.benpeter.obsidian-launch.plist \
    studio:/Users/bp/Library/LaunchAgents/
```
Expected: all files copied without error.

- [ ] **Step 2: Create the env file with the real key** (replace `PASTE_KEY` with Task 7's key)

Run:
```bash
ssh studio 'cp /Users/bp/obsidian-mcp/mcp.env.example /Users/bp/obsidian-mcp/mcp.env && chmod 600 /Users/bp/obsidian-mcp/mcp.env'
ssh studio 'sed -i "" "s|__FILL_FROM_DATA_JSON__|PASTE_KEY|" /Users/bp/obsidian-mcp/mcp.env'
ssh studio 'grep -c "__FILL_FROM_DATA_JSON__" /Users/bp/obsidian-mcp/mcp.env'
```
Expected: final command prints `0` (placeholder replaced). (`sed -i ""` is the BSD/macOS in-place form.)

- [ ] **Step 3: Load the PRM and MCP LaunchAgents**

Run:
```bash
ssh studio 'launchctl bootstrap gui/$(id -u) /Users/bp/Library/LaunchAgents/com.benpeter.obsidian-prm.plist || launchctl kickstart -k gui/$(id -u)/com.benpeter.obsidian-prm'
ssh studio 'launchctl bootstrap gui/$(id -u) /Users/bp/Library/LaunchAgents/com.benpeter.obsidian-mcp.plist || launchctl kickstart -k gui/$(id -u)/com.benpeter.obsidian-mcp'
sleep 5
```
Expected: no error output.

- [ ] **Step 4: Verify the local services** (this is the test for Phase B)

Run:
```bash
ssh studio 'curl -s http://127.0.0.1:8081/.well-known/oauth-protected-resource; echo'
ssh studio 'curl -s -o /dev/null -w "mcp=%{http_code}\n" http://127.0.0.1:3000/mcp'
```
Expected: PRM JSON printed; `mcp=401`.
**If `mcp` is not 401:** check `ssh studio 'tail -30 /Users/bp/obsidian-mcp/logs/mcp.err.log'`. A
connection error to `27123` means Obsidian/REST API is down (Task 7); a config error means a missing
env var in `mcp.env`.

---

### Task 9: Configure and install the cloudflared tunnel service

**Files:** none (renders the committed template onto studio)

- [ ] **Step 1: Render config.yml with the tunnel UUID** (replace `UUID` with Task 5's id)

Run:
```bash
cd /Users/ben/github/benpeter/obsidian-cloud-mcp
sed 's/__TUNNEL_ID__/UUID/g' studio/cloudflared/config.yml | ssh studio 'cat > /Users/bp/.cloudflared/config.yml'
ssh studio 'cat /Users/bp/.cloudflared/config.yml'
```
Expected: printed config shows the UUID in both `tunnel:` and `credentials-file:` and no `__TUNNEL_ID__` left.

- [ ] **Step 2: Validate ingress rules**

Run:
```bash
ssh studio '/opt/homebrew/bin/cloudflared tunnel ingress validate'
ssh studio '/opt/homebrew/bin/cloudflared tunnel ingress rule https://mcp-obs.ben-peter.com/.well-known/oauth-protected-resource'
ssh studio '/opt/homebrew/bin/cloudflared tunnel ingress rule https://mcp-obs.ben-peter.com/mcp'
```
Expected: `Validating rules... OK`; the first rule-match resolves to `http://127.0.0.1:8081`, the
second to `http://127.0.0.1:3000`. **This is the verification of the path-regex** flagged in the design.
If the well-known path matches `:3000` instead of `:8081`, fix the regex in `studio/cloudflared/config.yml`
(commit the fix), re-render, and re-validate.

- [ ] **Step 3: Install cloudflared as a system service** (automated — `bp` is a passwordless sudoer, so `ssh studio 'sudo ...'` is non-interactive)

Run:
```bash
ssh studio 'sudo /opt/homebrew/bin/cloudflared service install'
sleep 5
ssh studio 'sudo launchctl print system/com.cloudflare.cloudflared | grep -E "state|program" | head'
```
Expected: the daemon is `running`. (`service install` copies `~/.cloudflared/config.yml` + credentials
into the daemon context. If it instead uses a token, re-run as
`sudo cloudflared --config /Users/bp/.cloudflared/config.yml service install`.)

---

## Phase C — Always-on

### Task 10: Auto-login and Obsidian auto-launch; reboot test

**Files:** none

- [ ] **Step 1: 🟡 NEEDS BEN — enable auto-login for `bp`**

FileVault is off, so this is clean. Have Ben set it at the console / Screen Sharing:
**System Settings → Users & Groups → Automatically log in as → `bp`** (enter password).
Verify afterward:
```bash
ssh studio 'sudo defaults read /Library/Preferences/com.apple.loginwindow autoLoginUser'
```
Expected: prints `bp`.

- [ ] **Step 2: Confirm the Obsidian-launch agent is loaded**

Run:
```bash
ssh studio 'launchctl print gui/$(id -u)/com.benpeter.obsidian-launch >/dev/null 2>&1 && echo loaded || launchctl bootstrap gui/$(id -u) /Users/bp/Library/LaunchAgents/com.benpeter.obsidian-launch.plist'
```
Expected: `loaded` (or it bootstraps without error).

- [ ] **Step 3: 🟡 NEEDS BEN — reboot and verify unattended recovery**

This proves the always-on goal. Have Ben reboot studio:
```
! ssh studio 'sudo shutdown -r now'
```
Wait ~3 minutes, then verify everything came back **without anyone logging in**:
```bash
sleep 180
ssh studio 'curl -s http://127.0.0.1:27123/ >/dev/null && echo restapi_ok; curl -s -o /dev/null -w "mcp=%{http_code}\n" http://127.0.0.1:3000/mcp; curl -s http://127.0.0.1:8081/.well-known/oauth-protected-resource >/dev/null && echo prm_ok'
```
Expected: `restapi_ok`, `mcp=401`, `prm_ok`. If any fail, inspect the logs (Task 8 Step 4) and the
auto-login setting before proceeding to cutover.

---

## Phase D — Cutover

> **UPDATE 2026-05-29:** Hostname is **`obsidian-mcp.mostly-hallucinations.com`** (not
> `mcp-obs.ben-peter.com` — that domain's DNS isn't on Cloudflare). Because the new hostname is
> **fresh**, Tasks 11–12 are simpler than written below: there is **no existing A-record to delete/flip**.
> Instead: (1) `cloudflared tunnel route dns obsidian-mcp-studio obsidian-mcp.mostly-hallucinations.com`
> creates the record; (2) verify `401` + PRM on `https://obsidian-mcp.mostly-hallucinations.com`;
> (3) 🟡 NEEDS BEN — in claude.ai, **add/replace the connector** with `https://obsidian-mcp.mostly-hallucinations.com/mcp`
> and run a read+write test. **Rollback** = simply keep the existing `mcp-obs.ben-peter.com` connector
> (Hetzner stays up untouched until decommission). The temp-hostname dance in Task 11 is unnecessary —
> test the real new hostname directly. The A-record delete/recreate commands in Task 12/Rollback below
> are obsolete; use the CNAME-only flow just described.

### Task 11: Verify the tunnel end-to-end on a temporary hostname

**Files:** none

- [ ] **Step 1: Route a temp hostname to the tunnel** (does not touch production DNS)

Run:
```bash
ssh studio '/opt/homebrew/bin/cloudflared tunnel route dns obsidian-mcp-studio studio-mcp-test.ben-peter.com'
sleep 10
```
Expected: confirms the route was added. (Add the temp hostname to `config.yml`'s ingress only if needed;
`route dns` + the existing `mcp-obs` rule won't match the temp host, so add a temporary duplicate rule
for `studio-mcp-test.ben-peter.com` → `:3000` and `:8081`, re-render, kickstart the daemon. Remove it in Step 3.)

- [ ] **Step 2: Verify through Cloudflare → tunnel → studio**

Run:
```bash
curl -s -o /dev/null -w 'mcp=%{http_code}\n' https://studio-mcp-test.ben-peter.com/mcp
curl -s https://studio-mcp-test.ben-peter.com/.well-known/oauth-protected-resource; echo
```
Expected: `mcp=401`; PRM JSON identical to the design (`resource: https://mcp-obs.ben-peter.com`).
This proves TLS, tunnel, path routing, and auth all work over the public path.

- [ ] **Step 3: Tear down the temp route**

Run:
```bash
source ~/.secrets
REC=$(curl -s -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" \
  "https://api.cloudflare.com/client/v4/zones/$TF_VAR_zone_id/dns_records?name=studio-mcp-test.ben-peter.com" \
  | python3 -c 'import json,sys;print(json.load(sys.stdin)["result"][0]["id"])')
curl -s -X DELETE -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" \
  "https://api.cloudflare.com/client/v4/zones/$TF_VAR_zone_id/dns_records/$REC" >/dev/null && echo deleted
```
Expected: `deleted`. Also remove any temporary ingress rule added in Step 1 and re-validate (Task 9 Step 2).

---

### Task 12: Flip production DNS and verify from claude.ai

**Files:** none

- [ ] **Step 1: Save the current production DNS record (for rollback)**

Run:
```bash
source ~/.secrets
curl -s -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" \
  "https://api.cloudflare.com/client/v4/zones/$TF_VAR_zone_id/dns_records?name=mcp-obs.ben-peter.com" \
  | tee /tmp/mcp-obs-dns-backup.json | python3 -m json.tool | grep -E '"(id|type|content|proxied)"'
```
Expected: shows the current `A` record → `188.245.154.124`, `proxied:false`. Backup saved to
`/tmp/mcp-obs-dns-backup.json`. **Keep this file until the soak passes.**

- [ ] **Step 2: Delete the A record, then route the real hostname to the tunnel**

Run:
```bash
source ~/.secrets
REC=$(python3 -c 'import json;print(json.load(open("/tmp/mcp-obs-dns-backup.json"))["result"][0]["id"])')
curl -s -X DELETE -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" \
  "https://api.cloudflare.com/client/v4/zones/$TF_VAR_zone_id/dns_records/$REC" >/dev/null && echo a_record_deleted
ssh studio '/opt/homebrew/bin/cloudflared tunnel route dns obsidian-mcp-studio mcp-obs.ben-peter.com'
sleep 15
```
Expected: `a_record_deleted`, then a confirmation that the CNAME route was added (proxied).

- [ ] **Step 3: Verify the production endpoint now flows through studio**

Run:
```bash
curl -s -o /dev/null -w 'mcp=%{http_code}\n' https://mcp-obs.ben-peter.com/mcp
curl -sI https://mcp-obs.ben-peter.com/mcp | grep -i '^server:'
curl -s https://mcp-obs.ben-peter.com/.well-known/oauth-protected-resource; echo
```
Expected: `mcp=401`; the `server:` header is **no longer `Caddy`** (now Cloudflare/cloudflared);
PRM JSON correct.

- [ ] **Step 4: 🟡 NEEDS BEN — end-to-end test from claude.ai**

The connector URL is unchanged (`https://mcp-obs.ben-peter.com/mcp`). Have Ben open claude.ai, confirm
the Obsidian MCP connector re-authenticates (it may prompt a fresh OAuth round trip) and lists tools,
then run one **read** (e.g. fetch a known note) and one **write** (e.g. create a scratch note) and
confirm the write appears in `/Users/bp/vault` (and syncs to other devices).
Verify the write server-side:
```bash
ssh studio 'ls -lt /Users/bp/vault | head'
```
Expected: the new note is present. **If this fails, roll back immediately (see Rollback below).**

---

### Rollback (if Task 12 fails at any point)

Re-create the original A record from the backup and the endpoint returns to Hetzner (still running):
```bash
source ~/.secrets
# Remove the tunnel CNAME for mcp-obs:
REC=$(curl -s -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" \
  "https://api.cloudflare.com/client/v4/zones/$TF_VAR_zone_id/dns_records?name=mcp-obs.ben-peter.com" \
  | python3 -c 'import json,sys;print(json.load(sys.stdin)["result"][0]["id"])')
curl -s -X DELETE -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" \
  "https://api.cloudflare.com/client/v4/zones/$TF_VAR_zone_id/dns_records/$REC" >/dev/null
# Re-create the original A record → Hetzner:
curl -s -X POST -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" -H "Content-Type: application/json" \
  "https://api.cloudflare.com/client/v4/zones/$TF_VAR_zone_id/dns_records" \
  -d '{"type":"A","name":"mcp-obs.ben-peter.com","content":"188.245.154.124","proxied":false,"ttl":300}'
```
Then verify `curl -sI https://mcp-obs.ben-peter.com/mcp | grep -i server` shows `Caddy` again.

---

## Phase E — Decommission & repo cleanup (only after a multi-day soak passes)

### Task 13: Tear down the Hetzner server

**Files:** none

- [ ] **Step 0 (PREREQUISITE — do before destroy): preserve the MCP server source.**
The only pristine copy of `benpeter/obsidian-mcp-server@92ebb79` is studio's working tree
(`/Users/bp/obsidian-mcp/server`) and the Hetzner container. Before teardown, vendor it into this repo
(commit `server/src`, `package.json`, `package-lock.json`, `tsconfig.json`, build scripts — no `node_modules`/`dist`)
**or** push it as a tag to the `benpeter/obsidian-mcp-server` fork. Confirm the chosen preservation is committed/pushed.

- [ ] **Step 1: 🟡 NEEDS BEN — confirm intent to destroy**

Destructive and irreversible. Confirm the soak passed (incl. the Task 10 reboot test and steady
claude.ai use for several days) **and Step 0 preservation is done** before proceeding.

- [ ] **Step 2: Delete the Hetzner server via API** (no local tfstate; the API is the reliable path)

Run:
```bash
source ~/.secrets
SID=$(curl -s -H "Authorization: Bearer $HCLOUD_TOKEN" 'https://api.hetzner.cloud/v1/servers' \
  | python3 -c 'import json,sys
d=json.load(sys.stdin)
for s in d["servers"]:
    print(s["id"], s["name"], s["public_net"]["ipv4"]["ip"] if s["public_net"]["ipv4"] else "")')
echo "Servers: $SID"
```
Expected: lists the obsidian server (IP `188.245.154.124`). Identify its id, then:
```bash
source ~/.secrets
curl -s -X DELETE -H "Authorization: Bearer $HCLOUD_TOKEN" "https://api.hetzner.cloud/v1/servers/<ID>"
```
Expected: returns an `action` JSON with `status: running`/`success`. Confirm it's gone:
`curl -s -H "Authorization: Bearer $HCLOUD_TOKEN" https://api.hetzner.cloud/v1/servers | python3 -m json.tool | grep -c '"id"'`.
Also delete the now-unused Primary IP and firewall if they remain (GET `/v1/primary_ips`, `/v1/firewalls`
and DELETE by id). **Alternative:** run the `destroy.yml` GitHub workflow if it can still resolve state.

---

### Task 14: Retire Hetzner IaC and update the README

**Files:**
- Delete: `terraform/`, `docker/`, `scripts/cloud-init.yml`, `scripts/setup-mcp.sh`, `scripts/health-check.sh`, `mcp-server/Dockerfile`
- Delete: `.github/workflows/{deploy,update,configure-api-key,toggle-gui,destroy}.yml`
- Modify: `README.md` (architecture → native studio + tunnel)

- [ ] **Step 1: Remove the Hetzner-specific tracked files**

Run:
```bash
cd /Users/ben/github/benpeter/obsidian-cloud-mcp
git rm -r terraform docker scripts/cloud-init.yml scripts/setup-mcp.sh scripts/health-check.sh mcp-server/Dockerfile \
  .github/workflows/deploy.yml .github/workflows/update.yml .github/workflows/configure-api-key.yml \
  .github/workflows/toggle-gui.yml .github/workflows/destroy.yml
```
Expected: each path is staged for deletion. (Some appear in the pre-existing tracked modifications;
`git rm` supersedes those.)

- [ ] **Step 2: Rewrite the README architecture section**

Replace the Hetzner/Docker architecture, the mermaid diagrams, and the Hetzner workflow/cost tables in
`README.md` with the native studio + Cloudflare Tunnel architecture. Source the accurate description from
`docs/migration/2026-05-29-mac-studio-migration-design.md` §4 and `studio/README.md`. Keep the Cloudflare
Worker (OAuth) and authentication-flow sections — they are unchanged. Update the "Costs" table (drop
Hetzner cx23 + IPv4; the studio is owned hardware).

- [ ] **Step 3: Commit**

```bash
git add -A
git commit -m "chore: retire Hetzner IaC; document native Mac Studio deployment"
```

---

### Task 15: Preserve the smart-server WIP, then clear the working tree

**Files:** the untracked `mcp-server/src/`, `mcp-server/dist/`, `mcp-server/system-prompt.md`, `mcp-server/package*.json`, `mcp-server/tsconfig.json`, `mcp-server/.dockerignore`, `CLAUDE.md`

- [ ] **Step 1: 🟡 NEEDS BEN — confirm disposition of the smart-server track**

The smart-server work (Feb 2026, untracked, never committed) is orthogonal. Confirm whether to
**preserve on a branch** (recommended; it has no git history) before clearing it from this branch.

- [ ] **Step 2: Preserve it on a dedicated branch**

Run:
```bash
cd /Users/ben/github/benpeter/obsidian-cloud-mcp
git stash -u   # stash the migration branch's working state if any remains
git checkout -b smart-server-wip-archive
git add mcp-server/src mcp-server/dist mcp-server/system-prompt.md mcp-server/package.json \
        mcp-server/package-lock.json mcp-server/tsconfig.json mcp-server/.dockerignore CLAUDE.md
git commit -m "archive: smart-server MVP (Feb 2026, never deployed) for future reference"
git checkout migrate/mac-studio
git stash pop || true
```
Expected: the smart-server files are committed on `smart-server-wip-archive`. They remain in the
working tree on `migrate/mac-studio` as untracked (now safely recoverable); leave them or remove per
Ben's preference.

- [ ] **Step 3: Open the PR for the migration branch**

🟡 NEEDS BEN — confirm before pushing. Then:
```bash
git push -u origin migrate/mac-studio
gh pr create --fill --base main
```

---

## Self-review notes (coverage vs design)

- Ingress + certs → Tasks 5, 9, 11, 12 (cloudflared, TLS at edge, path-routing verified).
- PRM re-homing (design §6) → Tasks 1, 8, 9 Step 2 (responder + path-ingress + regex validation).
- Native MCP server, pin `57cce88`, exact env (design §7) → Tasks 3, 6, 8.
- Introspection ported as-is, unauthenticated, no dead `.env` keys (design §7) → `mcp.env` in Task 3.
- Vault model: real `/Users/bp/vault` via native Obsidian + REST API (design §3, decision 3) → Task 7.
- Always-on: auto-login + login items + cloudflared daemon (design §8) → Tasks 9, 10.
- What stays unchanged: Worker + hostname (design §11) → no Worker tasks; DNS-only flip in Task 12.
- Terraform/Actions fate + Hetzner teardown (design §10) → Tasks 13, 14.
- Cutover + rollback (design §9) → Tasks 11, 12 + Rollback block.
- Smart-server disposition → Task 15.
