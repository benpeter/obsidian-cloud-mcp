// studio/prm-responder.mjs
// Serves the OAuth Protected Resource Metadata (RFC 9728) that Caddy used to serve.
// Bound to loopback; exposed publicly only via the cloudflared path-ingress rule.
import { createServer } from 'node:http';

const HOST = '127.0.0.1';
const PORT = 8081;
const WELL_KNOWN = '/.well-known/oauth-protected-resource';

const BODY = JSON.stringify({
  resource: 'https://obsidian-mcp.mostly-hallucinations.com',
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
