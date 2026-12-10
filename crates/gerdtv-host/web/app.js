// gerdTV web player (served by gerdtv-host, src/lib.rs has the API). Plain JavaScript, no build step.
//
// How it works:
// - The session cookie (HttpOnly, set by the login link's hand-over) goes with every request; a 401 shows "Session
//   ended" for good, since only a new link from the app logs in again.
// - Sections: TV, Movies, Series, as in the app: groups (Favourites, then My list, first), a group's items as a list or tiles,
//   the section's search on top; Movies and Series show Continue watching above their groups.
// - Playing: <video src="/s/<key>">; the host answers with a redirect to the provider's stream, so the browser plays
//   it directly. Browsers without built-in HLS (Firefox) get hls.js. A refused tokenised address is tried once as
//   the provider's plain address (?plain=1); still refused: "not playable in this browser".
//
// Debugging: the browser's network panel shows /api calls (401 = session over) and the /s/ redirect's target.

'use strict';

const $ = (id) => document.getElementById(id);
const de = (navigator.language || '').toLowerCase().startsWith('de');
const T = de
  ? {
      tv: 'TV', movies: 'Filme', series: 'Serien', search: 'Suchen', favourites: 'Favoriten', watchlist: 'Meine Liste', cont: 'Weiterschauen',
      play: 'Abspielen', resume: 'Fortsetzen bei', episodes: 'Folgen', empty: 'Nichts gefunden.', left: 'noch',
      extend: '+3 Std', endedTitle: 'Sitzung beendet',
      ended: 'Öffne einen neuen Login-Link aus der gerdTV-App: Einstellungen → Geräte → Web-Player.',
      notPlayable: 'In diesem Browser nicht abspielbar. Versuche Safari oder Chrome.', now: 'Jetzt', next: 'Danach',
      busy: (a, m) => `Deine ${m === 1 ? 'Verbindung beim Anbieter ist' : `${m} Verbindungen beim Anbieter sind`} belegt (${a} von ${m}): beende die Wiedergabe auf einem anderen Gerät und versuche es noch einmal.`,
      more: 'Mehr',
    }
  : {
      tv: 'TV', movies: 'Movies', series: 'Series', search: 'Search', favourites: 'Favourites', watchlist: 'My list', cont: 'Continue watching',
      play: 'Play', resume: 'Continue at', episodes: 'Episodes', empty: 'Nothing found.', left: 'left',
      extend: '+3 h', endedTitle: 'Session ended',
      ended: 'Open a new login link from the gerdTV app: Settings → Devices → Web player.',
      notPlayable: 'Not playable in this browser. Try Safari or Chrome.', now: 'Now', next: 'Next',
      busy: (a, m) => `Your provider's ${m === 1 ? 'connection is' : `${m} connections are`} in use (${a} of ${m}): stop playback on another device and try again.`,
      more: 'More',
    };
document.querySelectorAll('[data-t]').forEach((e) => (e.textContent = T[e.dataset.t] || e.textContent));
$('search').placeholder = T.search;

const state = {
  section: 'live',
  // Each section's view stack: {type: 'groups'|'items'|'search'|'details', ...}.
  stack: [],
  tiles: { live: false, movie: true, series: true },
  // The user's lists' keys (the host's /api/listkeys): favourites (a star) and My list (a bookmark, movies and series).
  lists: { favourites: new Set(), watchlist: new Set() },
  expires: 0,
  serverOffset: 0,
};
try {
  Object.assign(state.tiles, JSON.parse(localStorage.getItem('gerdtv.tiles') || '{}'));
} catch (_) {}

async function api(path, body) {
  const r = await fetch(path, body === undefined ? {} : {
    method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(body),
  });
  if (r.status === 401) {
    sessionOver();
    throw new Error('session');
  }
  if (!r.ok) throw new Error((await r.json().catch(() => ({}))).error || r.status);
  return r.json();
}

// Material icons (Google, CC BY 4.0): the outlines of Flutter's MaterialIcons font, 24 × 24, so the page looks like the
// app. The rail's icons are in index.html. Debugging a missing icon: the path must be in a viewBox of 0 0 24 24.
const ICON = {
  star: 'M12 17.25 18.19 21l-1.64-7.03 5.43-4.74-7.17-.61L12 2.02 9.19 8.62l-7.17.61 5.43 4.74L5.81 21z',
  starBorder: 'M21.98 9.23 14.81 8.63 12 2.02 9.19 8.63 2.02 9.23l5.43 4.74L5.81 21 12 17.25 18.19 21l-1.64-7.03zM12 15.42l-3.75 2.25.98-4.27-3.33-2.9 4.41-.38L12 6.09l1.69 4.03 4.41.38-3.33 2.9.98 4.27z',
  bookmark: 'M17 3H7c-1.1 0-1.99.9-1.99 2L5 21l7-3 7 3V5c0-1.1-.9-2-2-2z',
  bookmarkBorder: 'M17 3H7c-1.1 0-1.99.9-1.99 2L5 21l7-3 7 3V5c0-1.1-.9-2-2-2zm0 15-5-2.18L7 18V5h10v13z',
};
/// Each list's icon, filled when an item is on it.
const LIST_ICON = { favourites: ['star', 'starBorder'], watchlist: ['bookmark', 'bookmarkBorder'] };

function icon(name, cls = 'i') {
  const s = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
  s.setAttribute('viewBox', '0 0 24 24');
  s.setAttribute('class', cls);
  s.setAttribute('aria-hidden', 'true');
  const p = document.createElementNS('http://www.w3.org/2000/svg', 'path');
  p.setAttribute('d', ICON[name]);
  s.append(p);
  return s;
}

/** A list's toggle (star or bookmark) in a button: filled when the item is on it. */
function setStar(button, on, list = 'favourites') {
  button.replaceChildren(icon(LIST_ICON[list][on ? 0 : 1]));
}

/** Text led by a small star (favourites, ratings) or another list's icon. */
function starred(cls, text, list = 'favourites') {
  const e = el('div', cls);
  e.append(icon(LIST_ICON[list][0], 'mark'), text);
  return e;
}

function el(tag, cls, text) {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text !== undefined) e.textContent = text;
  return e;
}

function img(src, cls) {
  if (!src) return el('div', cls || 'ph');
  const i = el('img', cls);
  i.loading = 'lazy';
  i.alt = '';
  i.src = src;
  i.onerror = () => i.replaceWith(el('div', cls || 'ph'));
  return i;
}

function time(ts) {
  return new Date(ts * 1000).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit', hour12: false });
}

// ---- session ----

async function session() {
  const s = await api('/api/session');
  state.expires = s.expires;
  state.serverOffset = s.now - Date.now() / 1000;
  tick();
}

function tick() {
  const left = Math.max(0, state.expires - (Date.now() / 1000 + state.serverOffset));
  const h = Math.floor(left / 3600), m = Math.floor((left % 3600) / 60);
  $('left').textContent = `${h}:${String(m).padStart(2, '0')} ${T.left}`;
  if (left <= 0 && state.expires) sessionOver();
}

/// The session is over: stop what plays (its controls are under the overlay) and say so.
function sessionOver() {
  if (playing) closePlayer(false);
  $('ended').hidden = false;
}
setInterval(tick, 30000);

$('extend').onclick = async () => {
  const r = await api('/api/extend', {});
  state.expires = r.expires;
  tick();
};

// ---- navigation ----

function current() {
  return state.stack[state.stack.length - 1];
}

function go(view) {
  state.stack.push(view);
  render();
}

$('back').onclick = () => {
  state.stack.pop();
  render();
};

document.querySelectorAll('#rail [data-section]').forEach((b) => {
  b.onclick = () => {
    state.section = b.dataset.section;
    document.querySelectorAll('#rail [data-section]').forEach((x) => x.classList.toggle('active', x === b));
    $('search').value = '';
    state.stack = [{ type: 'groups' }];
    render();
  };
});

$('mode').onclick = () => {
  state.tiles[state.section] = !state.tiles[state.section];
  try {
    localStorage.setItem('gerdtv.tiles', JSON.stringify(state.tiles));
  } catch (_) {}
  render();
};

let searchTimer;
$('search').oninput = () => {
  clearTimeout(searchTimer);
  searchTimer = setTimeout(() => {
    const q = $('search').value.trim();
    // A new search replaces the last one, and a page opened from it (typing there starts over).
    while (state.stack.length > 1 && ['search', 'details'].includes(current().type)) state.stack.pop();
    if (q) state.stack.push({ type: 'search', q });
    render();
  }, 200);
};

// Typing anywhere starts the search, as in the app.
document.addEventListener('keydown', (e) => {
  if (!$('player').hidden) {
    if (e.key === 'Escape') closePlayer();
    return;
  }
  if (document.activeElement === $('search') || e.ctrlKey || e.metaKey || e.altKey) return;
  if (e.key.length === 1 && /\S/.test(e.key)) $('search').focus();
  if (e.key === 'Escape' && state.stack.length > 1) $('back').click();
});

async function render() {
  const view = current();
  const names = { live: T.tv, movie: T.movies, series: T.series };
  $('back').hidden = state.stack.length <= 1;
  $('title').textContent = view.title || names[state.section];
  const c = $('content');
  const token = (render.token = (render.token || 0) + 1);
  const out = el('div');
  try {
    if (view.type === 'groups') await groups(out);
    else if (view.type === 'items') await items(out, view);
    else if (view.type === 'search') await search(out, view);
    else if (view.type === 'details') await details(out, view);
  } catch (e) {
    if (e.message !== 'session') out.append(el('p', 'empty', String(e.message || e)));
  }
  if (token !== render.token) return; // a newer view started meanwhile
  c.replaceChildren(out);
  c.scrollTop = 0;
  // Which view shows, once it has loaded ("movie:items"): for tests, and a hint when debugging.
  document.body.dataset.ready = `${state.section}:${view.type}`;
}

// ---- lists ----

async function groups(out) {
  if (state.section !== 'live') {
    const cont = (await api('/api/continue')).filter((h) => state.section === 'movie' ? h.key.startsWith('movie:') : !h.key.startsWith('movie:'));
    if (cont.length) {
      const shelf = el('div', 'shelf');
      shelf.append(el('h2', '', T.cont));
      shelf.append(list(cont, true));
      out.append(shelf);
    }
  }
  const cats = await api(`/api/categories?kind=${state.section}`);
  const rows = el('div', 'rows');
  for (const g of cats) {
    const r = el('div', 'row');
    r.tabIndex = 0;
    const t = el('div', 't');
    t.append(g.list ? starred('n', T[g.list], g.list) : el('div', 'n', g.title));
    r.append(t, el('div', 'c', String(g.count)));
    r.onclick = () => go({ type: 'items', title: g.list ? T[g.list] : g.title, category: g.id, list: g.list });
    r.onkeydown = (e) => e.key === 'Enter' && r.click();
    rows.append(r);
  }
  out.append(rows);
}

/// The host serves a group 200 items at a time: a More row at the end loads the next 200 into the same list.
const PAGE = 200;

async function items(out, view) {
  const q = view.list ? `list=${view.list}` : `category=${encodeURIComponent(view.category)}`;
  const hits = await api(`/api/items?kind=${state.section}&${q}&offset=0`);
  if (!hits.length) return out.append(el('p', 'empty', T.empty));
  const box = list(hits);
  out.append(box);
  let offset = hits.length;
  if (view.list || hits.length < PAGE) return;
  const more = el('button', 'primary more', T.more);
  more.onclick = async () => {
    more.disabled = true;
    const next = await api(`/api/items?kind=${state.section}&${q}&offset=${offset}`);
    offset += next.length;
    for (const child of [...list(next).children]) box.append(child);
    more.disabled = false;
    if (next.length < PAGE) more.remove();
  };
  out.append(more);
}

async function search(out, view) {
  const hits = await api(`/api/search?kind=${state.section}&q=${encodeURIComponent(view.q)}`);
  out.append(hits.length ? list(hits) : el('p', 'empty', T.empty));
}

/// Rows or tiles for items; live rows get now/next.
function list(hits, shelf) {
  const tiles = shelf || state.tiles[state.section];
  const box = el('div', tiles ? 'tiles' : 'rows');
  const live = [];
  for (const h of hits) {
    const e = el('div', tiles ? 'tile' : 'row');
    e.tabIndex = 0;
    if (tiles) {
      e.append(img(h.logo), el('div', 'n', h.title));
    } else {
      const t = el('div', 't');
      t.append(state.lists.favourites.has(h.key) ? starred('n', h.title) : el('div', 'n', h.title));
      const sub = el('div', 's');
      t.append(sub);
      if (h.key.startsWith('live:')) live.push([h.key, sub]);
      e.append(img(h.logo), t);
    }
    if (h.duration) {
      const p = el('div', 'progress');
      const i = el('i');
      i.style.width = `${Math.min(100, (100 * h.position) / h.duration)}%`;
      p.append(i);
      e.append(p);
    }
    e.onclick = () => open(h);
    e.onkeydown = (ev) => ev.key === 'Enter' && e.click();
    box.append(e);
  }
  if (live.length) nowNext(live);
  return box;
}

async function nowNext(pairs) {
  const nn = await api(`/api/nownext?keys=${pairs.map((p) => encodeURIComponent(p[0])).join(',')}`);
  nn.forEach((x, i) => {
    if (x.now) pairs[i][1].textContent = `${time(x.now.start)} ${x.now.title}${x.next ? ` · ${time(x.next.start)} ${x.next.title}` : ''}`;
  });
}

function open(h) {
  if (h.key.startsWith('live:') || h.key.startsWith('episode:') || h.position) return play(h, h.position || 0);
  go({ type: 'details', title: h.title, item: h });
}

async function details(out, view) {
  const h = view.item;
  const d = await api(`/api/details?key=${encodeURIComponent(h.key)}`);
  const box = el('div', 'details');
  box.append(img(h.logo, 'poster'));
  const info = el('div', 'info');
  info.append(el('h2', '', h.title));
  const meta = el('p', 'meta', [d.release, d.genre, d.duration ? `${Math.round(d.duration / 60)} min` : ''].filter(Boolean).join(' · '));
  if (d.rating) meta.append(meta.textContent ? ' · ' : '', icon('star', 'mark'), ` ${d.rating}`);
  info.append(meta);
  info.append(el('p', '', d.plot));
  if (d.cast) info.append(el('p', 'meta', d.cast));
  if (h.key.startsWith('movie:')) {
    const play1 = el('button', 'primary', T.play);
    play1.onclick = () => play(h, 0);
    info.append(play1);
    if (d.resume) {
      const r = el('button', 'primary', `${T.resume} ${Math.floor(d.resume / 60)} min`);
      r.onclick = () => play(h, d.resume);
      info.append(r);
    }
  }
  // The star, and on a movie or series My list's bookmark beside it.
  for (const list of h.key.startsWith('live:') ? ['favourites'] : ['favourites', 'watchlist']) {
    const b = el('button', 'fav');
    b.id = `list-${list}`;
    b.setAttribute('aria-label', T[list]);
    setStar(b, state.lists[list].has(h.key), list);
    b.onclick = async () => {
      await toggle(list, h.key);
      setStar(b, state.lists[list].has(h.key), list);
    };
    info.append(b);
  }
  box.append(info);
  out.append(box);
  if (h.key.startsWith('series:')) {
    out.append(el('h2', '', T.episodes));
    out.append(list(await api(`/api/episodes?key=${encodeURIComponent(h.key)}`)));
  }
}

async function toggle(list, key) {
  const on = !state.lists[list].has(key);
  await api('/api/list', { list, key, on });
  if (on) state.lists[list].add(key);
  else state.lists[list].delete(key);
}

// ---- player ----

const video = $('video');
let playing = null;
let hls = null;
let saveTimer = null;
/// The pending seek to where a movie was left (removed when the player closes, so it can't seek the next stream).
let resumeSeek = null;

function nativeHls() {
  return video.canPlayType('application/vnd.apple.mpegurl') !== '';
}

function loadHlsJs() {
  if (window.Hls) return Promise.resolve();
  return new Promise((ok, fail) => {
    const s = document.createElement('script');
    s.src = '/hls.min.js';
    s.onload = ok;
    s.onerror = fail;
    document.head.append(s);
  });
}

async function play(h, from) {
  playing = { item: h, plain: false, from };
  $('player').hidden = false;
  $('error').hidden = true;
  $('now').textContent = h.title;
  $('next').textContent = '';
  setStar($('fav'), state.lists.favourites.has(h.key));
  await start();
  if (h.key.startsWith('live:')) {
    const [x] = await api(`/api/nownext?keys=${encodeURIComponent(h.key)}`).catch(() => [{}]);
    if (x && x.now) $('now').textContent = `${h.title} · ${time(x.now.start)} ${x.now.title}`;
    if (x && x.next) $('next').textContent = `${T.next} ${time(x.next.start)} ${x.next.title}`;
  } else {
    clearInterval(saveTimer);
    saveTimer = setInterval(saveProgress, 15000);
  }
}

async function start() {
  const p = playing;
  const src = `/s/${encodeURIComponent(p.item.key)}${p.plain ? '?plain=1' : ''}`;
  stopHls();
  clearResumeSeek();
  const live = p.item.key.startsWith('live:');
  if (live && !nativeHls()) {
    try {
      await loadHlsJs();
    } catch (_) {
      return failed();
    }
    // Closed (or another item started) while hls.js loaded: nothing to start.
    if (playing !== p) return;
    if (!window.Hls || !window.Hls.isSupported()) return failed();
    hls = new window.Hls();
    hls.on(window.Hls.Events.ERROR, (_, d) => d.fatal && retryOrFail());
    hls.loadSource(src);
    hls.attachMedia(video);
  } else {
    video.src = src;
  }
  if (p.from) {
    resumeSeek = () => {
      resumeSeek = null;
      video.currentTime = p.from;
    };
    video.addEventListener('loadedmetadata', resumeSeek, { once: true });
  }
  video.play().catch(() => {});
}

video.onerror = () => playing && retryOrFail();

function clearResumeSeek() {
  if (resumeSeek) video.removeEventListener('loadedmetadata', resumeSeek);
  resumeSeek = null;
}

function retryOrFail() {
  if (!playing) return;
  if (!playing.plain) {
    playing.plain = true;
    start();
  } else failed();
}

// A refused stream is often the account's limit (another device or the app plays): say so instead of blaming the
// browser. Debugging: /api/busy answers {busy, active, max} from the panel's active_cons and max_connections.
async function failed() {
  const p = playing;
  $('error').textContent = T.notPlayable;
  $('error').hidden = false;
  const b = await api('/api/busy').catch(() => ({}));
  if (b.busy && playing === p) $('error').textContent = T.busy(b.active, b.max);
}

function stopHls() {
  if (hls) {
    hls.destroy();
    hls = null;
  }
}

function saveProgress() {
  if (!playing || playing.item.key.startsWith('live:') || !video.duration || !isFinite(video.duration)) {
    return Promise.resolve();
  }
  return api('/api/progress', { key: playing.item.key, position: Math.floor(video.currentTime), duration: Math.floor(video.duration) }).catch(() => {});
}

/// Stops and hides the player; `refresh`: then the view behind it shows the new position (after it was saved).
async function closePlayer(refresh = true) {
  const saved = saveProgress();
  clearInterval(saveTimer);
  stopHls();
  clearResumeSeek();
  video.removeAttribute('src');
  video.load();
  playing = null;
  $('player').hidden = true;
  // Only the groups view shows positions (Continue watching): a list keeps its loaded pages and scroll.
  if (!refresh || current().type !== 'groups') return;
  await saved;
  render();
}

$('close').onclick = () => closePlayer();
$('fav').onclick = async () => {
  if (!playing) return;
  await toggle('favourites', playing.item.key);
  setStar($('fav'), state.lists.favourites.has(playing.item.key));
};

// ---- start ----

(async () => {
  try {
    await session();
    const keys = await api('/api/listkeys');
    for (const list in state.lists) state.lists[list] = new Set(keys[list] || []);
    state.stack = [{ type: 'groups' }];
    render();
  } catch (_) {
    $('ended').hidden = false;
  }
})();
