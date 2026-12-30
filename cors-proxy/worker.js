// Stateless CORS relay for the static Analytics Dashboard (GitHub Pages).
// Zero database, zero storage. Works with any Roblox universe and DataStore name.
// Allowed endpoints:
//   GET  /cloud/v2/universes/:id/data-stores/:store/entries/:key
//   POST /analytics-benchmark/v1/universes/:id/benchmarks
//
// Optional Worker env vars / secrets:
//   UNIVERSE_ID     - lock relay to a single universe ID
//   ALLOWED_STORES  - comma-separated DataStore whitelist (e.g. "Analytics_v1,Analytics_test_v1")
//   ALLOWED_ORIGIN  - restrict CORS origin (e.g. "https://user.github.io")
//   ROBLOX_API_KEY  - optional server-side key so browsers don't have to store one

const DS_PATH = /^\/cloud\/v2\/universes\/(\d+)\/data-stores\/([A-Za-z0-9_.-]{1,50})\/entries\/([A-Za-z0-9_.-]{1,80})$/;
const BM_PATH = /^\/analytics-benchmark\/v1\/universes\/(\d+)\/benchmarks$/;

export default {
  async fetch(request, env) {
    const origin = request.headers.get('Origin') || '*';
    const cors = {
      'Access-Control-Allow-Origin': env.ALLOWED_ORIGIN || origin,
      'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
      'Access-Control-Allow-Headers': 'x-api-key, Content-Type',
      'Access-Control-Max-Age': '86400',
      'Vary': 'Origin',
    };

    if (request.method === 'OPTIONS') {
      return new Response(null, { status: 204, headers: cors });
    }

    const url = new URL(request.url);
    const dsMatch = request.method === 'GET' ? url.pathname.match(DS_PATH) : null;
    const bmMatch = request.method === 'POST' ? url.pathname.match(BM_PATH) : null;
    if (!dsMatch && !bmMatch) {
      return new Response(JSON.stringify({ error: 'Endpoint not allowed' }), {
        status: 403,
        headers: { ...cors, 'Content-Type': 'application/json' },
      });
    }

    const uniId = (dsMatch || bmMatch)[1];
    if (env.UNIVERSE_ID && uniId !== String(env.UNIVERSE_ID).trim()) {
      return new Response(JSON.stringify({ error: 'Universe not allowed' }), {
        status: 403,
        headers: { ...cors, 'Content-Type': 'application/json' },
      });
    }

    if (dsMatch && env.ALLOWED_STORES) {
      const allowed = String(env.ALLOWED_STORES).split(',').map((s) => s.trim()).filter(Boolean);
      if (allowed.length && !allowed.includes(dsMatch[2])) {
        return new Response(JSON.stringify({ error: 'DataStore not allowed' }), {
          status: 403,
          headers: { ...cors, 'Content-Type': 'application/json' },
        });
      }
    }

    const apiKey = (env.ROBLOX_API_KEY || request.headers.get('x-api-key') || '').trim();
    if (!apiKey) {
      return new Response(JSON.stringify({ error: 'Missing x-api-key header' }), {
        status: 401,
        headers: { ...cors, 'Content-Type': 'application/json' },
      });
    }

    let body;
    if (bmMatch) {
      const raw = await request.text();
      if (raw.length > 4096) {
        return new Response(JSON.stringify({ error: 'Payload too large' }), {
          status: 413,
          headers: { ...cors, 'Content-Type': 'application/json' },
        });
      }
      body = raw;
    }

    const upstream = await fetch(`https://apis.roblox.com${url.pathname}`, {
      method: request.method,
      headers: {
        'x-api-key': apiKey,
        Accept: 'application/json',
        ...(bmMatch ? { 'Content-Type': 'application/json' } : {}),
      },
      ...(bmMatch ? { body } : {}),
    });

    const respBody = await upstream.text();
    const cache = bmMatch
      ? 'public, max-age=300'
      : url.pathname.includes('/live_')
        ? 'public, max-age=10'
        : 'public, max-age=20';

    return new Response(respBody, {
      status: upstream.status,
      headers: {
        ...cors,
        'Content-Type': upstream.headers.get('Content-Type') || 'application/json',
        'Cache-Control': cache,
      },
    });
  },
};
