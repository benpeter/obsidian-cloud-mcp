# Studio deployment (Obsidian Cloud MCP, native)

Replaces the Hetzner Docker host. Everything runs natively on `studio` as user `bp`.

## Components
- `cloudflared` — system LaunchDaemon, tunnels `obsidian-mcp.mostly-hallucinations.com` → `127.0.0.1:3000`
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
curl -s -o /dev/null -w '%{http_code}\n' https://obsidian-mcp.mostly-hallucinations.com/mcp  # 401 via tunnel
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
