// Builds one small page per approved item (i/<id>/index.html) and per store
// (s/<id>/index.html) so a shared link shows that item's photo, name and
// price in WhatsApp, Viber, Facebook, X... Those apps read the page's og:
// tags without running JavaScript, and the app itself is one static page,
// so every link used to show the same generic preview. Each page sends
// people straight on to the app (?item= / ?store=). Pages for items that
// are gone are removed. Each page also gets its own preview picture
// (p.jpg beside it: at most 600 px, plain "baseline" JPEG on white), because
// WhatsApp on iPhone shows no picture for WebP and often none for large or
// progressive JPEGs, which is what the shops upload. A picture is only
// remade when the item's photo changes (data-src in the page). Needs the
// sharp package (npm i --no-save sharp); without it the page points at the
// photo itself. Run by .github/workflows/share-pages.yml (every
// 10 minutes) or by hand: node tools/build-share-pages.mjs
// Uses the public (anon) key, which only sees approved, unpaused items.
import { readFileSync, writeFileSync, mkdirSync, rmSync, readdirSync, existsSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const SITE = 'https://viyafaari.app/';
const html = readFileSync(join(ROOT, 'index.html'), 'utf8');
const SB_URL = (html.match(/const SUPABASE_URL = "([^"]+)"/) || [])[1];
const SB_KEY = (html.match(/const SUPABASE_ANON_KEY = "([^"]+)"/) || [])[1];
if (!SB_URL || !SB_KEY) throw new Error('Supabase URL / key not found in index.html');
const FALLBACK_IMG = SITE + 'icons/icon-512.png';
let sharp = null;
try { sharp = (await import('sharp')).default; } catch (e) { console.log('sharp not installed: pages use the photo itself'); }
const PREVIEW_SIDE = 600;

// Makes <dir>/<id>/p.jpg from the photo at src, unless the page there was
// already made from the same src. Returns {img, w, h, src} for the page.
async function previewFor(dir, id, src) {
  if (!sharp || !src || src === FALLBACK_IMG) return { img: src };
  const folder = join(ROOT, dir, id), out = join(folder, 'p.jpg'), pageFile = join(folder, 'index.html');
  const url = `${SITE}${dir}/${id}/p.jpg`;
  if (existsSync(out) && existsSync(pageFile)) {
    const old = readFileSync(pageFile, 'utf8');
    const m = old.match(/<meta name="mx-photo" data-src="([^"]*)" data-w="(\d+)" data-h="(\d+)">/);
    if (m && m[1] === esc(src)) return { img: url, w: +m[2], h: +m[3], src };
  }
  try {
    // through the photo CDN, so Supabase's storage downloads aren't used
    const r = await fetch(String(src).replace(/^https:\/\/jbzyphtrcgrfnleocusp\.supabase\.co\/storage\/v1\/object\/public\//, 'https://img.viyafaari.app/'));
    if (!r.ok) throw new Error('HTTP ' + r.status);
    const buf = Buffer.from(await r.arrayBuffer());
    const { data, info } = await sharp(buf, { animated: false }).rotate().flatten({ background: '#ffffff' })
      .resize(PREVIEW_SIDE, PREVIEW_SIDE, { fit: 'inside', withoutEnlargement: true })
      .jpeg({ quality: 76, progressive: false, mozjpeg: false }).toBuffer({ resolveWithObject: true });
    mkdirSync(folder, { recursive: true }); writeFileSync(out, data);
    return { img: url, w: info.width, h: info.height, src };
  } catch (e) {
    console.log(`preview ${dir}/${id}: ${e.message}`);
    return { img: src };
  }
}
// Runs fn over list, n at a time.
async function pool(list, n, fn) {
  let i = 0;
  await Promise.all(Array.from({ length: n }, async () => { while (i < list.length) { const k = i++; await fn(list[k]); } }));
}

async function selectAll(table, cols, filter = '') {
  const out = [];
  for (let from = 0; ; from += 1000) {
    const r = await fetch(`${SB_URL}/rest/v1/${table}?select=${cols}${filter}&order=id`, {
      headers: { apikey: SB_KEY, Authorization: `Bearer ${SB_KEY}`, Range: `${from}-${from + 999}` } });
    if (!r.ok) throw new Error(`${table}: HTTP ${r.status} ${await r.text()}`);
    const rows = await r.json(); out.push(...rows);
    if (rows.length < 1000) return out;
  }
}
const esc = s => String(s == null ? '' : s).replace(/&/g, '&amp;').replace(/"/g, '&quot;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
const money = n => 'MVR ' + Number(n || 0).toFixed(2);
const clip = (s, n) => { s = String(s || '').replace(/\s+/g, ' ').trim(); return s.length > n ? s.slice(0, n - 1) + '…' : s; };
const safeId = id => /^[A-Za-z0-9_-]{1,80}$/.test(id);

function page({ title, desc, img, w, h, src, url, target, type }) {
  return `<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${esc(title)} | Viyafaari</title>
<meta name="description" content="${esc(desc)}">
<meta property="og:type" content="${type}">
<meta property="og:site_name" content="Viyafaari.app">
<meta property="og:title" content="${esc(title)}">
<meta property="og:description" content="${esc(desc)}">
<meta property="og:image" content="${esc(img)}">
${w ? `<meta property="og:image:type" content="image/jpeg">
<meta property="og:image:width" content="${w}">
<meta property="og:image:height" content="${h}">
<meta name="mx-photo" data-src="${esc(src)}" data-w="${w}" data-h="${h}">
` : ''}<meta property="og:url" content="${esc(url)}">
<meta name="twitter:card" content="summary_large_image">
<meta name="twitter:title" content="${esc(title)}">
<meta name="twitter:description" content="${esc(desc)}">
<meta name="twitter:image" content="${esc(img)}">
<link rel="canonical" href="${esc(url)}">
<script>location.replace(${JSON.stringify(target)});</script>
</head><body style="font-family:system-ui,sans-serif;padding:24px">
<p><a href="${esc(target)}">Open ${esc(title)} on Viyafaari</a></p>
</body></html>
`;
}

function syncDir(dir, pages) {
  const base = join(ROOT, dir);
  mkdirSync(base, { recursive: true });
  let written = 0, removed = 0;
  for (const [id, body] of pages) {
    const f = join(base, id, 'index.html');
    if (existsSync(f) && readFileSync(f, 'utf8') === body) continue;
    mkdirSync(join(base, id), { recursive: true }); writeFileSync(f, body); written++;
  }
  for (const name of readdirSync(base)) if (!pages.has(name) || !safeId(name)) { rmSync(join(base, name), { recursive: true, force: true }); removed++; }
  return { written, removed, total: pages.size };
}

const stores = await selectAll('businesses', 'id,name,logo_url,storefront');
const storeById = new Map(stores.map(b => [b.id, b]));
const items = await selectAll('items', 'id,business_id,name,price,discount_percent,image_url,images,listing_type,description,approval_status,paused',
  '&approval_status=eq.approved');

const itemPages = new Map();
await pool(items, 8, async it => {
  if (it.paused || !safeId(it.id)) return;
  const biz = storeById.get(it.business_id);
  const price = Number(it.price || 0) * (1 - Number(it.discount_percent || 0) / 100);
  const type = it.listing_type || 'buy_now';
  const priceText = type === 'auction' ? 'Auction' : type === 'rental' ? `${money(price)} to rent` : money(price);
  const img = it.image_url || (Array.isArray(it.images) && it.images[0]) || FALLBACK_IMG;
  const desc = [priceText, biz ? `at ${biz.name}` : '', clip(it.description, 140)].filter(Boolean).join(' · ');
  const pv = await previewFor('i', it.id, img);
  itemPages.set(it.id, page({ title: clip(it.name, 90), desc, ...pv, url: `${SITE}i/${it.id}/`, target: `../../?item=${encodeURIComponent(it.id)}`, type: 'product' }));
});
const storePages = new Map();
await pool(stores, 8, async b => {
  if (!safeId(b.id)) return;
  const slide = b.storefront && Array.isArray(b.storefront.slides) && b.storefront.slides.find(s => s && s.image);
  const img = b.logo_url || (slide && slide.image) || FALLBACK_IMG;
  const n = items.filter(i => i.business_id === b.id && !i.paused).length;
  const pv = await previewFor('s', b.id, img);
  storePages.set(b.id, page({ title: b.name, desc: `${n} item${n === 1 ? '' : 's'} on Viyafaari.app, the market of every island.`, ...pv, url: `${SITE}s/${b.id}/`, target: `../../?store=${encodeURIComponent(b.id)}`, type: 'website' }));
});
console.log('items', JSON.stringify(syncDir('i', itemPages)), 'stores', JSON.stringify(syncDir('s', storePages)));
// sitemap.xml lists Home, every store and every item, so Google can find them
// (2026-12-16, the owner's ask: the app didn't show up in Google search).
{
  const urls = [SITE, ...[...storePages.keys()].sort().map(id => `${SITE}s/${id}/`), ...[...itemPages.keys()].sort().map(id => `${SITE}i/${id}/`)];
  const xml = '<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n'
    + urls.map(u => `<url><loc>${u}</loc></url>`).join('\n') + '\n</urlset>\n';
  const out = join(ROOT, 'sitemap.xml');
  if (!existsSync(out) || readFileSync(out, 'utf8') !== xml) writeFileSync(out, xml);
  console.log('sitemap', urls.length);
}
