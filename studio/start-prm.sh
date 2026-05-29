#!/bin/bash
# studio/start-prm.sh
set -euo pipefail
# Absolute node path for deterministic launchd execution. Pinned to the nvm default.
exec /Users/bp/.nvm/versions/node/v24.11.1/bin/node /Users/bp/obsidian-mcp/prm-responder.mjs
