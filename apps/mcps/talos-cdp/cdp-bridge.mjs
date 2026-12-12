import http from 'node:http';
import net from 'node:net';
import tls from 'node:tls';

const TARGET_HOST = process.env.CDP_TARGET_HOST || 'talos.tail4c7c90.ts.net';
const TARGET_PORT = Number(process.env.CDP_TARGET_PORT || '443');
const PROXY_HOST = process.env.TAILSCALE_PROXY_HOST || '127.0.0.1';
const PROXY_PORT = Number(process.env.TAILSCALE_PROXY_PORT || '1056');
const LISTEN_PORT = Number(process.env.CDP_BRIDGE_PORT || '9222');

function openTunnel() {
  return new Promise((resolve, reject) => {
    const sock = net.connect(PROXY_PORT, PROXY_HOST, () => {
      sock.write(`CONNECT ${TARGET_HOST}:${TARGET_PORT} HTTP/1.1\r\nHost: ${TARGET_HOST}:${TARGET_PORT}\r\n\r\n`);
    });
    let buf = Buffer.alloc(0);
    const onData = (chunk) => {
      buf = Buffer.concat([buf, chunk]);
      const idx = buf.indexOf('\r\n\r\n');
      if (idx === -1) return;
      sock.off('data', onData);
      const head = buf.subarray(0, idx).toString('latin1');
      if (!head.startsWith('HTTP/1.1 200') && !head.startsWith('HTTP/1.0 200')) {
        sock.destroy();
        return reject(new Error(`Proxy CONNECT failed: ${head.split('\r\n')[0]}`));
      }
      const tlsSock = tls.connect({ socket: sock, servername: TARGET_HOST });
      const extra = buf.subarray(idx + 4);
      if (extra.length) tlsSock.unshift(extra);
      tlsSock.once('secureConnect', () => resolve(tlsSock));
      tlsSock.once('error', reject);
    };
    sock.on('data', onData);
    sock.once('error', reject);
  });
}

const server = http.createServer(async (req, res) => {
  let upstream;
  try {
    upstream = await openTunnel();
  } catch (err) {
    res.writeHead(502, { 'Content-Type': 'text/plain' });
    res.end(`CDP bridge error: ${err.message}`);
    return;
  }
  const chunks = [];
  req.on('data', (c) => chunks.push(c));
  req.on('end', () => {
    const body = Buffer.concat(chunks);
    const headers = { ...req.headers, host: TARGET_HOST, connection: 'close' };
    delete headers['accept-encoding'];
    const pReq = http.request({
      createConnection: () => upstream,
      method: req.method,
      path: req.url,
      headers,
    }, (pRes) => {
      const rChunks = [];
      pRes.on('data', (c) => rChunks.push(c));
      pRes.on('end', () => {
        let out = Buffer.concat(rChunks);
        const ct = String(pRes.headers['content-type'] || '');
        if (ct.includes('json') || (req.url || '').startsWith('/json')) {
          const text = out.toString('utf8')
            .replaceAll(`wss://${TARGET_HOST}`, `ws://127.0.0.1:${LISTEN_PORT}`)
            .replaceAll(`https://${TARGET_HOST}`, `http://127.0.0.1:${LISTEN_PORT}`);
          out = Buffer.from(text, 'utf8');
        }
        const outHeaders = { ...pRes.headers, 'content-length': String(out.length) };
        delete outHeaders['transfer-encoding'];
        res.writeHead(pRes.statusCode || 502, outHeaders);
        res.end(out);
      });
    });
    pReq.on('error', (err) => {
      if (!res.headersSent) res.writeHead(502);
      res.end(err.message);
    });
    if (body.length) pReq.write(body);
    pReq.end();
  });
});

server.on('upgrade', async (req, clientSock, head) => {
  let upstream;
  try {
    upstream = await openTunnel();
  } catch {
    clientSock.destroy();
    return;
  }
  let raw = `${req.method} ${req.url} HTTP/${req.httpVersion}\r\n`;
  for (let i = 0; i < req.rawHeaders.length; i += 2) {
    const k = req.rawHeaders[i];
    const v = k.toLowerCase() === 'host' ? TARGET_HOST : req.rawHeaders[i + 1];
    raw += `${k}: ${v}\r\n`;
  }
  raw += '\r\n';
  upstream.write(raw);
  if (head?.length) upstream.write(head);
  upstream.pipe(clientSock);
  clientSock.pipe(upstream);
  upstream.on('error', () => clientSock.destroy());
  clientSock.on('error', () => upstream.destroy());
});

server.listen(LISTEN_PORT, '127.0.0.1', () => {
  console.log(`cdp-bridge listening on 127.0.0.1:${LISTEN_PORT} -> https://${TARGET_HOST}:${TARGET_PORT} via ${PROXY_HOST}:${PROXY_PORT}`);
});
