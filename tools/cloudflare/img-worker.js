// Cloudflare Worker for img.viyafaari.app (2026-12-14; img.maarukeytu.app until 2026-12-15).
// Serves the public Supabase storage files (product photos, logos, banners,
// ad videos) and keeps a copy at Cloudflare, so Supabase sends each file
// about once instead of to every visitor (Supabase's free plan counts every
// download as "Cached Egress", 5 GB a month).
//   https://img.viyafaari.app/product-images/<uid>/img_x.webp
//   -> https://jbzyphtrcgrfnleocusp.supabase.co/storage/v1/object/public/product-images/<uid>/img_x.webp
// Uploaded files always get a new name, so a copy never goes stale.
const ORIGIN = 'https://jbzyphtrcgrfnleocusp.supabase.co/storage/v1/object/public/';
const BUCKETS = ['product-images/'];          // only these public buckets
const KEEP = 60 * 60 * 24 * 365;               // a year

const cors = h => { h.set('Access-Control-Allow-Origin', '*'); h.set('Timing-Allow-Origin', '*'); return h; };

export default {
  async fetch(req, env, ctx) {
    const url = new URL(req.url);
    const path = decodeURIComponent(url.pathname.slice(1));
    if (req.method === 'OPTIONS') return new Response(null, { headers: cors(new Headers({ 'Access-Control-Allow-Methods': 'GET, HEAD', 'Access-Control-Allow-Headers': 'Range' })) });
    if (path === '__health') return new Response('ok', { headers: cors(new Headers({ 'Cache-Control': 'no-store', 'Content-Type': 'text/plain' })) });
    if (req.method !== 'GET' && req.method !== 'HEAD') return new Response('Method not allowed', { status: 405 });
    if (!BUCKETS.some(b => path.startsWith(b)) || path.includes('..')) return new Response('Not found', { status: 404 });

    const cache = caches.default;
    const key = new Request(url.origin + url.pathname, { method: 'GET' });   // no query, no headers
    let hit = await cache.match(req.headers.has('Range') ? new Request(key, { headers: { Range: req.headers.get('Range') } }) : key);
    if (hit) { const r = new Response(hit.body, hit); cors(r.headers); r.headers.set('X-Img-Cache', 'HIT'); return r; }

    const up = await fetch(ORIGIN + url.pathname.slice(1), { cf: { cacheEverything: true, cacheTtl: KEEP } });
    if (!up.ok) return new Response(up.status === 404 || up.status === 400 ? 'Not found' : 'Upstream error', { status: up.status === 400 ? 404 : up.status, headers: cors(new Headers({ 'Cache-Control': 'no-store' })) });

    const h = new Headers();
    for (const k of ['Content-Type', 'Content-Length', 'ETag', 'Last-Modified']) { const v = up.headers.get(k); if (v) h.set(k, v); }
    h.set('Cache-Control', 'public, max-age=' + KEEP + ', immutable');
    h.set('Accept-Ranges', 'bytes');
    cors(h);
    const full = new Response(up.body, { status: 200, headers: h });
    ctx.waitUntil(cache.put(key, full.clone()));
    if (req.headers.has('Range')) {
      // First request for a video was a range request: serve it whole this once.
      const r = new Response(full.body, full); r.headers.set('X-Img-Cache', 'MISS'); return r;
    }
    full.headers.set('X-Img-Cache', 'MISS');
    return req.method === 'HEAD' ? new Response(null, full) : full;
  }
};
