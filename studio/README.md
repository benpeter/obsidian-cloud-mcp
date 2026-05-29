# Studio deployment (Obsidian Cloud MCP, native)

Replaces the Hetzner Docker host. Everything runs natively on `studio` as user `bp`.

## Components
- `cloudflared` — system LaunchDaemon `com.benpeter.cloudflared` (we manage it ourselves; the built-in
  `cloudflared service install` produced a no-op on macOS). Tunnels
  `obsidian-mcp.mostly-hallucinations.com` → `127.0.0.1:3000` and
  `/.well-known/oauth-protected-resource` → `127.0.0.1:8081`. Config: `/Users/bp/.cloudflared/config.yml`;
  credentials: `/Users/bp/.cloudflared/<tunnel-id>.json`. Tunnel name `obsidian-mcp-studio`.
- MCP server — native Node, LaunchAgent `com.benpeter.obsidian-mcp` (wrapper `start-mcp.sh`, absolute
  node path). Source: `/Users/bp/obsidian-mcp/server`. Env: `/Users/bp/obsidian-mcp/mcp.env` (chmod 600).
- PRM responder — LaunchAgent `com.benpeter.obsidian-prm` (`start-prm.sh` → `prm-responder.mjs`).
- Obsidian — native `Obsidian.app`, Local REST API plugin on `127.0.0.1:27123`, vault `/Users/bp/vault`.
  Auto-opened by `com.benpeter.obsidian-launch` at login; `bp` auto-logs-in (FileVault off).

## MCP server source provenance (IMPORTANT)
The server is **`benpeter/obsidian-mcp-server` @ `92ebb79`** (Ben's fork carrying the introspection
auth mode = PR #33, plus the Hono headers fix = PR #32). It is **NOT** `cyanheads/obsidian-mcp-server`
upstream — upstream has no `introspection` mode, and commit `92ebb79` is not cleanly re-fetchable from
the fork. The current `/Users/bp/obsidian-mcp/server` tree was reproduced by copying the source out of
the running Hetzner production container. **Before decommissioning Hetzner, preserve this source**
(vendor it into the repo or push a tag to the fork) — otherwise the only pristine copy is studio's
working tree.

## Health checks
```bash
curl -s http://127.0.0.1:27123/ ; echo                         # {"status":"OK"} — REST API up
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3000/mcp   # 401 — MCP up, auth enforced
curl -s http://127.0.0.1:8081/.well-known/oauth-protected-resource   # PRM JSON
curl -s -o /dev/null -w '%{http_code}\n' https://obsidian-mcp.mostly-hallucinations.com/mcp  # 401 via tunnel
```

## Restart
```bash
launchctl kickstart -k gui/$(id -u bp)/com.benpeter.obsidian-mcp      # MCP server
launchctl kickstart -k gui/$(id -u bp)/com.benpeter.obsidian-prm      # PRM responder
sudo launchctl kickstart -k system/com.benpeter.cloudflared           # tunnel
```

## Logs
- MCP: `/Users/bp/obsidian-mcp/logs/mcp.{out,err}.log`
- PRM: `/Users/bp/obsidian-mcp/logs/prm.{out,err}.log`
- cloudflared: `/Library/Logs/com.benpeter.cloudflared.{out,err}.log`

## Upgrade the MCP server
```bash
cd /Users/bp/obsidian-mcp/server && git fetch && git checkout <new-sha> && npm ci && npm run build
launchctl kickstart -k gui/$(id -u bp)/com.benpeter.obsidian-mcp
```
Note: `start-mcp.sh`/`start-prm.sh` pin an absolute node path (`/Users/bp/.nvm/versions/node/v24.11.1/bin/node`).
If the nvm node version changes, update that path in both wrappers.
