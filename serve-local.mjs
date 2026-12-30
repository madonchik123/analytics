// Zero-dependency local server for the Roblox Analytics Dashboard.
// Serves index.html and acts as a stateless CORS relay for:
//   1. GET  /cloud/v2/universes/:id/data-stores/:store/entries/:key
//   2. POST /analytics-benchmark/v1/universes/:id/benchmarks
//   3. POST /analytics-query-api/v1/universes/:id/metrics
//   4. GET  /analytics-query-api/v1/universes/:id/operations/metrics/:opId
// Usage: node serve-local.mjs   -> open http://localhost:8787

import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const PORT = Number(process.env.PORT || 8787);
const DS_PATH = /^\/cloud\/v2\/universes\/(\d+)\/data-stores\/([A-Za-z0-9_.-]{1,50})\/entries\/([A-Za-z0-9_.-]{1,80})$/;
const BM_PATH = /^\/analytics-benchmark\/v1\/universes\/(\d+)\/benchmarks$/;
const QA_POST = /^\/analytics-query-api\/v1\/universes\/(\d+)\/metrics$/;
const QA_POLL = /^\/analytics-query-api\/v1\/universes\/(\d+)\/operations\/metrics\/([A-Za-z0-9_.-]{1,120})$/;

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
  'Access-Control-Allow-Headers': 'x-api-key, Content-Type',
};

function readBody(req, limit = 4096) {
  return new Promise((resolve, reject) => {
    let size = 0;
    const chunks = [];
    req.on('data', (c) => {
      size += c.length;
      if (size > limit) { reject(new Error('Body too large')); req.destroy(); return; }
      chunks.push(c);
    });
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    req.on('error', reject);
  });
}

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url || '/', `http://localhost:${PORT}`);

  if (url.pathname === '/' || url.pathname === '/index.html') {
    const html = fs.readFileSync(path.join(__dirname, 'index.html'));
    res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
    res.end(html);
    return;
  }

  if (
    url.pathname.startsWith('/cloud/') ||
    url.pathname.startsWith('/analytics-benchmark/') ||
    url.pathname.startsWith('/analytics-query-api/')
  ) {
    if (req.method === 'OPTIONS') {
      res.writeHead(204, corsHeaders);
      res.end();
      return;
    }

    const isGet = req.method === 'GET' && (DS_PATH.test(url.pathname) || QA_POLL.test(url.pathname));
    const isPost = req.method === 'POST' && (BM_PATH.test(url.pathname) || QA_POST.test(url.pathname));
    if (!isGet && !isPost) {
      res.writeHead(403, { ...corsHeaders, 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ error: 'Endpoint not allowed' }));
      return;
    }

    const apiKey = String(req.headers['x-api-key'] || process.env.ROBLOX_OPEN_CLOUD_API_KEY || '').trim();
    if (!apiKey) {
      res.writeHead(401, { ...corsHeaders, 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ error: 'Missing x-api-key header' }));
      return;
    }

    try {
      const fetchOpts = {
        method: req.method,
        headers: {
          'x-api-key': apiKey,
          Accept: 'application/json',
          ...(isPost ? { 'Content-Type': 'application/json' } : {}),
        },
        ...(isPost ? { body: await readBody(req) } : {}),
      };
      const upstream = await fetch(`https://apis.roblox.com${url.pathname}`, fetchOpts);
      const text = await upstream.text();
      res.writeHead(upstream.status, { ...corsHeaders, 'Content-Type': 'application/json' });
      res.end(text);
    } catch (err) {
      res.writeHead(502, { ...corsHeaders, 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ error: err.message }));
    }
    return;
  }

  res.writeHead(404);
  res.end('Not found');
});

server.listen(PORT, () => {
  console.log(`Analytics dashboard: http://localhost:${PORT}`);
});
