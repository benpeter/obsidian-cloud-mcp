#!/bin/bash
# studio/start-prm.sh
set -euo pipefail
export NVM_DIR="/Users/bp/.nvm"
# shellcheck disable=SC1091
[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"
nvm use 24 >/dev/null 2>&1 || true
exec node /Users/bp/obsidian-mcp/prm-responder.mjs
