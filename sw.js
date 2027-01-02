// Nomina: nauka bez internetu.
// Strona i opisy idą zawsze najpierw z sieci (nowa wersja widać od razu), a gdy sieci nie ma, z pamięci. Ryciny i modele 3D: najpierw z pamięci.
// Gdy rycina zmieni się pod tą samą nazwą pliku, podnieś numer w IMG (i w siec.js), a poprzedni numer wpisz w STARE:
// stare obrazy zostają jako zapas na czas bez internetu i znikają, gdy nowe się pobiorą.
// Konta (Supabase) nigdy nie przechodzą przez pamięć.
const APP = 'nomina-app-1', IMG = 'nomina-img-4', STARE = 'nomina-img-2', EXT = 'nomina-ext-1', MOJE = [APP, IMG, STARE, EXT];
const START = ['./', 'opisy.json', 'dodatki.json', 'config.js', 'manifest.webmanifest'];
const TYDZIEN = 7 * 864e5, CZEKAJ = 4000;
const BRAK = '<svg xmlns="http://www.w3.org/2000/svg" width="800" height="600" viewBox="0 0 800 600"><g fill="none" stroke="#6b7280" stroke-width="6" stroke-linecap="round" stroke-linejoin="round"><rect x="340" y="196" width="120" height="96" rx="10"/><path d="M352 276l30-34 24 24 18-18 24 28M320 312l160-136"/></g><text x="400" y="364" text-anchor="middle" font-family="system-ui,sans-serif" font-size="28" fill="#4b5563">Ta rycina nie jest pobrana</text><text x="400" y="402" text-anchor="middle" font-family="system-ui,sans-serif" font-size="22" fill="#4b5563">Pokaże się, gdy wróci internet</text></svg>';
const dobra = r => r && r.status === 200 && r.type !== 'opaque';

self.addEventListener('install', e => e.waitUntil(caches.open(APP).then(c => Promise.all(START.map(u => fetch(u, { cache: 'no-cache' }).then(r => dobra(r) && c.put(new URL(u, self.registration.scope).pathname, r)).catch(() => 0)))).then(() => self.skipWaiting())));
self.addEventListener('activate', e => e.waitUntil(caches.keys().then(L => Promise.all(L.filter(k => k.startsWith('nomina-') && !MOJE.includes(k)).map(k => caches.delete(k)))).then(() => self.clients.claim())));

async function zSieci(req, klucz) {           // sieć, a przy braku sieci (albo po 4 s czekania) ostatnia zapisana wersja
  const c = await caches.open(APP), stara = await c.match(klucz);
  const nowa = fetch(req).then(r => { if (dobra(r)) c.put(klucz, r.clone()); else if (stara && r.status >= 500) return stara; return r; });
  if (!stara) return nowa;
  let t; const czas = new Promise(r => { t = setTimeout(() => r(stara.clone()), CZEKAJ); });
  try { return await Promise.race([nowa, czas]); } catch (x) { return stara; } finally { clearTimeout(t); nowa.catch(() => 0); }
}
async function zPamieci(e, nazwa, klucz, pobierz, co) {   // pamięć, a w tle odświeżenie raz na tydzień
  const c = await caches.open(nazwa), stara = await c.match(klucz);
  const nowa = () => pobierz().then(r => { if (dobra(r)) { c.put(klucz, r.clone()); if (nazwa === IMG) caches.open(STARE).then(s => s.delete(klucz)).catch(() => 0); } return r; });
  if (stara) { if (Date.now() - (Date.parse(stara.headers.get('date')) || 0) > TYDZIEN) e.waitUntil(nowa().catch(() => 0)); return stara; }
  try { return await nowa(); } catch (x) { const s = nazwa === IMG && await caches.open(STARE).then(s => s.match(klucz)); return s ? s : co === 'image' ? new Response(BRAK, { headers: { 'content-type': 'image/svg+xml' } }) : Response.error(); }
}
self.addEventListener('fetch', e => {
  const r = e.request; if (r.method !== 'GET' || r.headers.has('range')) return;
  const u = new URL(r.url), baza = new URL(self.registration.scope);
  if (u.origin === baza.origin && u.pathname.startsWith(baza.pathname)) {
    const p = u.pathname.slice(baza.pathname.length);
    if (r.mode === 'navigate') { if (p === '' || p === 'index.html') e.respondWith(zSieci(r, baza.pathname)); return; }
    if (/^(opisy\.json|dodatki\.json|config\.js|manifest\.webmanifest)$/.test(p)) return e.respondWith(zSieci(r, u.pathname));
    if (p.startsWith('img/')) return e.respondWith(zPamieci(e, IMG, u.pathname, () => fetch(r, { cache: 'no-cache' }), r.destination));
    return;
  }
  // czcionki i biblioteka 3D: pobrane z CORS, żeby zapis nie zajmował sztucznie dużo miejsca
  if (u.hostname === 'fonts.googleapis.com' || u.hostname === 'fonts.gstatic.com' || (u.hostname === 'cdn.jsdelivr.net' && u.pathname.startsWith('/npm/three@')))
    e.respondWith(zPamieci(e, EXT, u.href, () => fetch(u.href, { mode: 'cors', credentials: 'omit' }), r.destination));
});
