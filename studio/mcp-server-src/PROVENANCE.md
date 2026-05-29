# MCP server source — provenance

This is the **exact source** the studio deployment runs (built to `dist/` then `node dist/index.js`).

- **Origin:** `benpeter/obsidian-mcp-server` @ commit `92ebb79d962b2b0518ba0b63194b6bd6d415011f`
  (Ben's fork: carries the `MCP_AUTH_MODE=introspection` strategy — PR #33 — plus the Hono
  `ERR_HTTP_HEADERS_SENT` fix — PR #32).
- **NOT** `cyanheads/obsidian-mcp-server` upstream — upstream has no `introspection` auth mode
  (it refuses to start with `MCP_AUTH_MODE=introspection`), and the upstream pin `57cce88` in the
  old Hetzner `Dockerfile` was inaccurate vs. what actually ran.
- **Why vendored here:** commit `92ebb79` is not cleanly re-fetchable from the fork, and the only
  pristine copies were the Hetzner production container (deleted 2026-05-29) and studio's working
  tree. This tree was copied out of the running Hetzner container on 2026-05-29 to guarantee a
  recoverable copy in version control. Excludes `node_modules/`, `dist/`, `logs/`, `.git/`.

## Build / run
```bash
npm ci && npm run build          # produces dist/index.js
node dist/index.js               # with env from studio/mcp.env.example (introspection mode)
```
On studio this lives at `/Users/bp/obsidian-mcp/server` and is launched by
`com.benpeter.obsidian-mcp` (LaunchAgent) via `studio/start-mcp.sh`.
