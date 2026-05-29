#!/bin/bash
# studio/start-mcp.sh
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
