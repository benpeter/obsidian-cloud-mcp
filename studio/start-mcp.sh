#!/bin/bash
# studio/start-mcp.sh
set -euo pipefail

# Absolute node path for deterministic launchd execution (no shell init / nvm resolution).
# Pinned to the installed nvm default; update if the node version changes (see studio/README.md).
NODE=/Users/bp/.nvm/versions/node/v24.11.1/bin/node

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
exec "$NODE" dist/index.js
