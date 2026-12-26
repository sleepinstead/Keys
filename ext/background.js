// Keys browser extension: the only part that talks to Keys.
//
// Keys runs on this computer and owns the one database. This worker asks it for logins when a
// page or the popup needs them and keeps nothing itself except the address of Keys and this
// browser's pairing token (which is useless without the unlocked app). Passwords are never stored.

const DEFAULT_SERVER = 'http://127.0.0.1:5174';
const CLEAR_ALARM = 'keys-clear-clipboard';

class KeysError extends Error {
  constructor(message, code) {
    super(message);
    this.code = code;
  }
}

const LOOPBACK = ['127.0.0.1', 'localhost', '[::1]'];
/** Keys only ever runs on this computer: anything else in storage is ignored. */
function checkedServer(raw) {
  try {
    const url = new URL(raw);
    if (url.protocol === 'http:' && LOOPBACK.includes(url.hostname)) return url.origin;
  } catch {
    /* fall through */
  }
  return DEFAULT_SERVER;
}

// The pairing key lives in the worker's own IndexedDB, which content scripts (and so web pages,
// even a compromised one) can't reach, unlike chrome.storage.local.
function idb(mode, run) {
  return new Promise((resolve, reject) => {
    const open = indexedDB.open('keys', 1);
    open.onupgradeneeded = () => open.result.createObjectStore('kv');
    open.onerror = () => reject(open.error);
    open.onsuccess = () => {
      const tx = open.result.transaction('kv', mode);
      const req = run(tx.objectStore('kv'));
      tx.oncomplete = () => (open.result.close(), resolve(req.result));
      tx.onerror = () => (open.result.close(), reject(tx.error));
    };
  });
}
const getKey = () => idb('readonly', (s) => s.get('pairingKey'));
const setKey = (key) => idb('readwrite', (s) => (key ? s.put(key, 'pairingKey') : s.delete('pairingKey')));

const b64 = (buf) => btoa(String.fromCharCode(...new Uint8Array(buf)));
const sha256 = async (text) => b64(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text)));
async function hmac(key, text) {
  const k = await crypto.subtle.importKey('raw', new TextEncoder().encode(key), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  return b64(await crypto.subtle.sign('HMAC', k, new TextEncoder().encode(text)));
}

/** The pairing key (the token's SHA-256, which is what Keys stores). An older version kept the raw token. */
async function pairingKey() {
  const key = await getKey();
  if (key) return key;
  const { token } = await chrome.storage.local.get('token');
  if (!token) return null;
  const derived = await sha256(token);
  await setKey(derived);
  await chrome.storage.local.remove('token');
  return derived;
}

async function settings() {
  const { server } = await chrome.storage.local.get('server');
  return { server: checkedServer(server ?? DEFAULT_SERVER), token: await pairingKey() };
}

/**
 * One request to Keys. Turns "not running", "not connected" and "locked" into clear codes.
 * Requests are signed (the key itself never leaves this worker), and every answer has to carry
 * Keys' proof that it holds the same key. `sensitive` requests (a password goes out) first check
 * that proof, so a program squatting on Keys' port while Keys is closed learns nothing.
 */
async function keys(path, { method = 'GET', body, sensitive = false } = {}) {
  const { server, token: stored } = await settings();
  const key = path.startsWith('/pair') ? null : stored; // pairing is how a key is obtained: nothing to sign or prove yet
  if (sensitive && key) await keys('/status');
  const url = new URL(`${server}/api/extension${path}`);
  const text = body === undefined ? undefined : JSON.stringify(body);
  const nonce = b64(crypto.getRandomValues(new Uint8Array(18))).replace(/\+/g, '-').replace(/\//g, '_');
  const headers = { 'x-keys-extension': '1', ...(text !== undefined ? { 'content-type': 'application/json' } : {}) };
  if (key) {
    const ts = String(Date.now());
    headers['x-keys-extension-auth'] = `${ts}.${nonce}.${await hmac(key, `${method}\n${url.pathname}${url.search}\n${ts}\n${nonce}\n${await sha256(text ?? '')}`)}`;
  }
  let res;
  try {
    res = await fetch(url, { method, cache: 'no-store', headers, body: text });
  } catch {
    throw new KeysError('Keys isn’t running on this computer.', 'OFFLINE');
  }
  let data = null;
  try {
    data = await res.json();
  } catch {
    /* not Keys */
  }
  // Only Keys knows the key: anything else answering here is ignored, whatever it says.
  const proven = key && res.headers.get('x-keys-proof') === (await hmac(key, `keys-server\n${nonce}`));
  if (key && !proven && data?.code !== 'NOT_PAIRED' && !(res.status === 403 && data?.code === 'FORBIDDEN')) {
    throw new KeysError('That address isn’t Keys.', 'OFFLINE');
  }
  if (!res.ok) {
    // Older versions of Keys answer, but don't know about the extension.
    // (A 403 with Keys' own code, like WRONG_SITE, is a real answer, not an old version.)
    if ((res.status === 403 && (!data?.code || data.code === 'FORBIDDEN')) || (res.status === 404 && !data?.code)) {
      throw new KeysError('This version of Keys doesn’t support the browser extension. Update Keys and restart it.', 'OUTDATED');
    }
    throw new KeysError(data?.error ?? `Keys answered ${res.status}`, data?.code ?? (res.status === 403 ? 'FORBIDDEN' : 'ERROR'));
  }
  if (!data) throw new KeysError('That address isn’t Keys.', 'OFFLINE');
  return data;
}

/** What the popup and pages need to know before showing anything. */
async function state() {
  const { token, server } = await settings();
  const unpaired = async () => {
    const { pairing, pairingExpired = false } = await chrome.storage.session.get(['pairing', 'pairingExpired']);
    const live = pairing && pairing.expiresAt > Date.now() ? pairing : null;
    return { state: 'unpaired', server, pairing: live, expired: !live && (pairingExpired || Boolean(pairing)) };
  };
  if (!token) {
    // The code may have been typed into Keys since the last look.
    const { pairing } = await chrome.storage.session.get('pairing');
    if (pairing && (await pollPairing().catch(() => null))?.status === 'approved') return state();
    // Still reachable, and new enough? Tells "not running" apart from "not connected yet".
    try {
      await keys('/status');
    } catch (e) {
      if (e.code === 'OFFLINE') return { state: 'offline', server };
      if (e.code === 'OUTDATED') return { state: 'error', server, error: e.message };
    }
    return unpaired();
  }
  try {
    const status = await keys('/status');
    return { state: status.unlocked ? 'unlocked' : 'locked', server, ...status };
  } catch (e) {
    if (e.code === 'OFFLINE') return { state: 'offline', server };
    if (e.code === 'NOT_PAIRED') return unpaired();
    return { state: 'error', server, error: e.message };
  }
}

async function startPairing() {
  const brand = navigator.userAgentData?.brands?.find((b) => !/Not.A.Brand|Chromium/i.test(b.brand))?.brand ?? 'Chromium';
  const platform = navigator.userAgentData?.platform;
  await chrome.storage.session.remove('pairingExpired');
  const pairing = await keys('/pair', { method: 'POST', body: { name: platform ? `${brand} on ${platform}` : brand } });
  await chrome.storage.session.set({ pairing });
  void watchPairing();
  return pairing;
}

/**
 * Typing the code into Keys closes the popup, so the worker asks too: Keys hands the pairing over
 * once, and only for 3 minutes. (Chrome stopping the worker is fine: it starts this again.)
 */
let watching = false;
async function watchPairing() {
  if (watching) return;
  watching = true;
  try {
    while ((await chrome.storage.session.get('pairing')).pairing) {
      await pollPairing().catch(() => {}); // Keys may be restarting
      await new Promise((resolve) => setTimeout(resolve, 2000));
    }
  } finally {
    watching = false;
  }
}

/** Checks whether the person typed the code into Keys yet. One check at a time: the answer comes only once. */
let polling = null;
const pollPairing = () => (polling ??= checkPairing().finally(() => (polling = null)));
async function checkPairing() {
  const { pairing } = await chrome.storage.session.get('pairing');
  if (!pairing) return { status: (await getKey()) ? 'approved' : 'expired' };
  const res = await keys(`/pair/${encodeURIComponent(pairing.requestId)}`);
  // Cancelled, or a new code was asked for, meanwhile.
  if ((await chrome.storage.session.get('pairing')).pairing?.requestId !== pairing.requestId) return { status: 'pending' };
  if (res.status === 'approved') {
    await chrome.storage.session.remove('pairingExpired');
    await setKey(await sha256(res.token));
    await chrome.storage.session.remove('pairing');
  } else if (res.status === 'expired') {
    await chrome.storage.session.remove('pairing');
    await chrome.storage.session.set({ pairingExpired: true });
  }
  return { status: res.status };
}

/** Opens Keys, reusing its tab if one is open. The hash tells a tab that's already in front to act again. */
async function openApp(hash) {
  hash ||= '#open';
  let appUrl;
  try {
    appUrl = (await state()).appUrl;
  } catch {
    /* fall through */
  }
  if (!appUrl) {
    const { pairing } = await chrome.storage.session.get('pairing');
    appUrl = pairing?.appUrl ?? (await settings()).server;
  }
  const origin = checkedServer(appUrl); // only ever a page on this computer
  const [existing] = await chrome.tabs.query({ url: `${origin}/*` });
  if (existing?.id !== undefined) {
    await chrome.tabs.update(existing.id, { active: true, url: `${origin}/${hash}` });
    if (existing.windowId !== undefined) await chrome.windows.update(existing.windowId, { focused: true });
  } else {
    await chrome.tabs.create({ url: `${origin}/${hash}` });
  }
}

/** Sends a message to one frame, adding the filler first if the page was open before the extension was. */
async function tell(tabId, frameId, message) {
  try {
    return await chrome.tabs.sendMessage(tabId, message, { frameId });
  } catch {
    await chrome.scripting.executeScript({ target: { tabId, frameIds: [frameId] }, files: ['content.js'] });
    return chrome.tabs.sendMessage(tabId, message, { frameId });
  }
}

/** The page and the websites embedded in it. Addresses come from the browser, never from the page. */
async function framesOf(tabId) {
  const tab = await chrome.tabs.get(tabId);
  if (!/^https?:/.test(tab.url ?? '')) throw new KeysError('This page can’t be filled.', 'NO_PAGE');
  const found = await chrome.scripting.executeScript({ target: { tabId, allFrames: true }, func: () => (window.origin === 'null' ? '' : location.href) }).catch(() => []);
  return [{ frameId: 0, url: tab.url }, ...found.filter((f) => f.frameId !== 0 && /^https?:/.test(f.result ?? '')).map((f) => ({ frameId: f.frameId, url: f.result }))];
}

/** Fills a login in the page, or in the embedded sign-in form it belongs to. Keys checks each address. */
async function fillTab(tabId, id) {
  let refused = null;
  for (const { frameId, url } of await framesOf(tabId)) {
    let creds;
    try {
      creds = await keys('/fill', { method: 'POST', body: { id, url } });
    } catch (e) {
      if (e.code !== 'WRONG_SITE') throw e;
      refused ??= e;
      continue;
    }
    refused = null;
    const res = await tell(tabId, frameId, { type: 'keys:fill', ...creds, origin: new URL(url).origin }).catch(() => null);
    if (res?.filled) return res;
  }
  if (refused) throw refused;
  return { filled: false };
}

/** The keyboard shortcut: fills the one login saved for this page, or lets the person pick. */
async function fillShortcut(tab) {
  if ((await state()).state !== 'unlocked') return chrome.action.openPopup();
  for (const { frameId, url } of await framesOf(tab.id)) {
    const { logins } = await keys(`/logins?url=${encodeURIComponent(url)}`);
    if (!logins.length) continue;
    if (logins.length === 1 && (await fillTab(tab.id, logins[0].id)).filled) return;
    if ((await tell(tab.id, frameId, { type: 'keys:menu', what: 'login' }).catch(() => null))?.shown) return;
  }
  return chrome.action.openPopup();
}
chrome.commands.onCommand.addListener((command, tab) => {
  if (command === 'fill-login' && tab?.id !== undefined) void fillShortcut(tab).catch(() => chrome.action.openPopup().catch(() => {}));
});

const MENU = { login: 'Fill login', wallet: 'Fill card or identity', password: 'Use a new password' };
chrome.runtime.onInstalled.addListener(async () => {
  await chrome.contextMenus.removeAll();
  for (const [id, title] of Object.entries(MENU)) {
    chrome.contextMenus.create({ id, title, contexts: ['editable'], documentUrlPatterns: ['https://*/*', 'http://*/*'] });
  }
});
chrome.contextMenus.onClicked.addListener((info, tab) => {
  if (!(info.menuItemId in MENU) || tab?.id === undefined) return;
  void (async () => {
    // A new password needs nothing from Keys; the others do.
    if (info.menuItemId !== 'password' && (await state()).state !== 'unlocked') return chrome.action.openPopup();
    await tell(tab.id, info.frameId ?? 0, { type: 'keys:menu', what: info.menuItemId, clicked: true });
  })().catch(() => {});
});

/** Copied passwords are wiped after Keys' own delay (at least 30 seconds, the browser's limit). */
async function scheduleClipboardClear(seconds, digest) {
  await chrome.alarms.clear(CLEAR_ALARM);
  if (!(seconds > 0) || typeof digest !== 'string' || !/^[A-Za-z0-9+/]{43}=$/.test(digest)) {
    await chrome.storage.session.remove(CLEAR_ALARM);
    return { scheduled: false };
  }
  const when = Date.now() + Math.max(30, seconds) * 1000;
  await chrome.storage.session.set({ [CLEAR_ALARM]: { when, digest } });
  await chrome.alarms.create(CLEAR_ALARM, { when });
  return { scheduled: true };
}

chrome.alarms.onAlarm.addListener(async (alarm) => {
  if (alarm.name !== CLEAR_ALARM) return;
  const { [CLEAR_ALARM]: pending } = await chrome.storage.session.get(CLEAR_ALARM);
  if (!pending || pending.when !== alarm.scheduledTime) return;
  await chrome.storage.session.remove(CLEAR_ALARM);
  const documents = await chrome.runtime.getContexts({ contextTypes: ['OFFSCREEN_DOCUMENT'], documentUrls: [chrome.runtime.getURL('offscreen.html')] });
  if (!documents.length) {
    await chrome.offscreen.createDocument({ url: 'offscreen.html', reasons: ['CLIPBOARD'], justification: 'Clear a copied password' });
  }
  try {
    await chrome.runtime.sendMessage({ type: 'keys:clear-clipboard', target: 'offscreen', digest: pending.digest });
  } finally {
    await chrome.offscreen.closeDocument().catch(() => {});
  }
});

// --------------------------------------------------------------- offering to save

const PENDING_MS = 2 * 60_000;
/** Same site for carrying a sign-in over pages: equal hosts, or one a subdomain of the other. */
const sameSite = (a, b) => Boolean(a && b) && (a === b || a.endsWith(`.${b}`) || b.endsWith(`.${a}`));

const hostOf = (url) => {
  try {
    return new URL(url).hostname.replace(/^www\./, '');
  } catch {
    return '';
  }
};

/** What a page just submitted, held per tab (in memory only) until the person answers the prompt. */
async function pendingFor(tabId, url) {
  const key = `pending:${tabId}`;
  const { [key]: p } = await chrome.storage.session.get(key);
  if (!p) return null;
  if (Date.now() - p.at > PENDING_MS) {
    await chrome.storage.session.remove(key); // don't keep a typed password around longer than needed
    return null;
  }
  // Sign-ins often hand over to another host (accounts.example.com → app.example.com, or another
  // domain entirely). Right after the sign-in, any page in this tab may ask; later, only the same site.
  // (A form embedded in another site's page also belongs to that page.)
  if (!sameSite(hostOf(p.url), hostOf(url)) && !sameSite(p.within, hostOf(url)) && Date.now() - p.at > 30_000) return null;
  return p;
}

/** Checks still running, per tab: a page that loads mid-check waits for it instead of missing the prompt. */
const checking = new Map();
const captures = new Map(); // tab → recent capture times

/** Keep a tab's captures and replies in order even if its page reloads mid-request. */
async function saveTask(tabId, run) {
  const next = (checking.get(tabId) ?? Promise.resolve()).catch(() => {}).then(run);
  checking.set(tabId, next);
  try {
    return await next;
  } finally {
    if (checking.get(tabId) === next) checking.delete(tabId);
  }
}

const pagePath = (url) => {
  const parsed = new URL(url);
  return parsed.origin + parsed.pathname;
};

/** Whether to ask on this site: the "Ask to save" switch, and sites the person said never to ask about. */
async function mayOffer(url) {
  const { askToSave = true, neverSave = [] } = await chrome.storage.local.get(['askToSave', 'neverSave']);
  return askToSave && !neverSave.includes(hostOf(url));
}

/** The parts of a page's passkey request that Keys looks at. */
const passkeyBody = (b) => {
  const word = (k) => (typeof b?.[k] === 'string' ? b[k].slice(0, 4096) : '');
  return {
    rpId: word('rpId'),
    challenge: word('challenge'),
    userHandle: word('userHandle'),
    userName: word('userName'),
    userDisplayName: word('userDisplayName'),
    credentials: Array.isArray(b?.credentials) ? b.credentials.filter((c) => typeof c === 'string' && c.length < 2048).slice(0, 200) : [],
  };
};

// What pages may ask for. Pages only ever get names and usernames for their own site; a
// password is sent to the page only after a real click on one of its own logins.
// `sender.url` is the frame's own address: a form embedded in a page only ever sees its own site's logins.
const TOP_ONLY = ['keys:page-pending', 'keys:page-save', 'keys:page-dismiss', 'keys:page-passkeys', 'keys:page-passkey-create', 'keys:page-passkey-sign'];
async function fromPage(msg, sender) {
  if (!sender.tab?.id || !sender.url || (sender.frameId !== 0 && TOP_ONLY.includes(msg.type))) throw new KeysError('Not allowed', 'FORBIDDEN');
  // A sandboxed document (opaque origin) at a site's address isn't that site.
  if (sender.origin !== undefined && sender.origin !== new URL(sender.url).origin) throw new KeysError('Not allowed', 'FORBIDDEN');
  switch (msg.type) {
    case 'keys:page-logins': {
      const s = await state();
      if (s.state !== 'unlocked') return { state: s.state };
      const { logins } = await keys(`/logins?url=${encodeURIComponent(sender.url)}`);
      return { state: 'unlocked', logins: logins.map(({ id, title, username, icon, hasTotp }) => ({ id, title, username, icon, hasTotp })) };
    }
    case 'keys:page-fill':
      return keys('/fill', { method: 'POST', body: { id: String(msg.id), url: sender.url } });
    case 'keys:page-wallet': {
      const s = await state();
      return s.state === 'unlocked' ? { state: s.state, items: (await keys('/wallet')).items } : { state: s.state };
    }
    case 'keys:page-wallet-fill':
      return keys('/wallet/fill', { method: 'POST', body: { id: String(msg.id), url: sender.url } });
    case 'keys:page-passkeys': {
      const s = await state();
      if (s.state !== 'unlocked') return { state: s.state };
      return { state: s.state, ...(await keys('/passkeys', { method: 'POST', body: { ...passkeyBody(msg.body), url: sender.url } })) };
    }
    case 'keys:page-passkey-create':
      return keys('/passkeys/create', { method: 'POST', body: { ...passkeyBody(msg.body), url: sender.url } });
    case 'keys:page-passkey-sign':
      return keys('/passkeys/sign', { method: 'POST', body: { ...passkeyBody(msg.body), url: sender.url } });
    case 'keys:page-raise':
      // A sign-in inside an embedded form went through: the page around it shows the question.
      if (sender.frameId !== 0) await chrome.tabs.sendMessage(sender.tab.id, { type: 'keys:offer' }, { frameId: 0 });
      return { ok: true };
    case 'keys:open-app':
      await openApp();
      return { ok: true };
    case 'keys:page-username': {
      // A username typed on the first step of a multi-step sign-in, for the password step that follows.
      const username = typeof msg.username === 'string' ? msg.username.slice(0, 512) : '';
      await chrome.storage.session.set({ [`user:${sender.tab.id}`]: { host: hostOf(sender.url), username, at: Date.now() } });
      return { ok: true };
    }
    case 'keys:page-captured': {
      // Typed into a sign-in or sign-up form and sent. Keep it for the prompt, which may show on the next page.
      let username = typeof msg.username === 'string' ? msg.username.slice(0, 512) : '';
      if (!username) {
        const { [`user:${sender.tab.id}`]: earlier } = await chrome.storage.session.get(`user:${sender.tab.id}`);
        if (earlier && Date.now() - earlier.at < 10 * 60_000 && sameSite(earlier.host, hostOf(sender.url))) username = earlier.username;
      }
      const password = typeof msg.password === 'string' ? msg.password.slice(0, 4096) : '';
      if (!password || !(await mayOffer(sender.url))) return { offer: null };
      const tabId = sender.tab.id;
      // A handful of checks a minute is plenty for a person; more looks like a page probing.
      const now = Date.now();
      const recent = (captures.get(tabId) ?? []).filter((t) => now - t < 60_000);
      if (recent.length >= 5) return { offer: null };
      captures.set(tabId, [...recent, now]);
      return saveTask(tabId, async () => {
        await chrome.storage.session.remove(`pending:${tabId}`);
        let check;
        try {
          // No username on the page (changing a password, say): it's the one login saved for this site.
          if (!username) {
            const { logins } = await keys(`/logins?url=${encodeURIComponent(sender.url)}`);
            if (logins.length === 1) username = logins[0].username;
          }
          check = await keys('/save/check', { method: 'POST', body: { url: sender.url, username, password }, sensitive: true });
        } catch (e) {
          // Locked (auto-lock is common): still ask; saving tells the person to unlock first.
          if (e.code !== 'LOCKED') return { offer: null }; // offline or not connected: stay quiet
          check = { status: 'new', title: null };
        }
        if (check.status === 'same') return { offer: null };
        const offer = { id: crypto.randomUUID(), status: check.status, title: check.title, username, host: hostOf(sender.url), expiresAt: Date.now() + PENDING_MS };
        await chrome.storage.session.set({ [`pending:${tabId}`]: { url: sender.url, within: hostOf(sender.tab.url), username, password, at: Date.now(), offer } });
        return { offer };
      });
    }
    case 'keys:page-pending': {
      return saveTask(sender.tab.id, async () => {
        const p = await pendingFor(sender.tab.id, sender.url);
        return { offer: p?.offer.id ? p.offer : null, samePage: !!p && pagePath(p.url) === pagePath(sender.url) };
      });
    }
    case 'keys:page-save': {
      return saveTask(sender.tab.id, async () => {
        const p = await pendingFor(sender.tab.id, sender.url);
        if (!p || !msg.offerId || p.offer.id !== msg.offerId) throw new KeysError('This save prompt is no longer current. Sign in again to save.', 'NOTHING');
        // If Keys is locked, the person can unlock and press Save again.
        const saved = await keys('/save', { method: 'POST', body: { url: p.url, username: p.username, password: p.password }, sensitive: true });
        await chrome.storage.session.remove(`pending:${sender.tab.id}`);
        return saved;
      });
    }
    case 'keys:page-dismiss': {
      return saveTask(sender.tab.id, async () => {
        const p = await pendingFor(sender.tab.id, sender.url);
        if (!p || !msg.offerId || p.offer.id !== msg.offerId) return { ok: true };
        await chrome.storage.session.remove(`pending:${sender.tab.id}`);
        if (msg.never) {
          const { neverSave = [] } = await chrome.storage.local.get('neverSave');
          await chrome.storage.local.set({ neverSave: [...new Set([...neverSave, hostOf(p.url)])].slice(-500) });
        }
        return { ok: true };
      });
    }
    case 'keys:open-popup':
      try {
        await chrome.action.openPopup();
      } catch {
        await openApp();
      }
      return { ok: true };
    default:
      throw new KeysError('Not allowed', 'FORBIDDEN');
  }
}

// What the popup may ask for.
async function fromPopup(msg) {
  switch (msg.type) {
    case 'keys:state':
      return state();
    case 'keys:pair':
      return startPairing();
    case 'keys:pair-poll':
      return pollPairing();
    case 'keys:pair-cancel':
      await chrome.storage.session.remove(['pairing', 'pairingExpired']);
      return { ok: true };
    case 'keys:unlock':
      return keys('/unlock', { method: 'POST', body: { secret: msg.secret }, sensitive: true });
    case 'keys:lock':
      return keys('/lock', { method: 'POST' });
    case 'keys:logins':
      return keys(`/logins?all=1&url=${encodeURIComponent(msg.url ?? '')}`);
    case 'keys:wallet':
      return keys('/wallet');
    case 'keys:wallet-tab': {
      // The page itself only: an embedded form gets a card when the person picks it there.
      const [{ url }] = await framesOf(msg.tabId);
      const item = await keys('/wallet/fill', { method: 'POST', body: { id: String(msg.id), url } });
      return tell(msg.tabId, 0, { type: 'keys:fill-wallet', item, origin: new URL(url).origin });
    }
    case 'keys:fill-tab':
      return fillTab(msg.tabId, msg.id);
    case 'keys:secret':
      return keys('/secret', { method: 'POST', body: { id: msg.id } });
    case 'keys:copied':
      return scheduleClipboardClear(msg.seconds, msg.digest);
    case 'keys:open-app':
      await openApp(msg.hash);
      return { ok: true };
    case 'keys:set-server': {
      const raw = /^[a-z][a-z0-9+.-]*:\/\//i.test(msg.server) ? msg.server : `http://${msg.server}`;
      const url = URL.canParse(raw) ? new URL(raw) : null;
      if (!url || !LOOPBACK.includes(url.hostname) || url.protocol !== 'http:') {
        throw new KeysError('Keys only runs on this computer: use http://127.0.0.1 or http://localhost', 'BAD_SERVER');
      }
      await chrome.storage.local.set({ server: url.origin });
      return { ok: true };
    }
    case 'keys:prefs': {
      const { askToSave = true, neverSave = [] } = await chrome.storage.local.get(['askToSave', 'neverSave']);
      // Chrome's own saving: readable only once the optional "privacy" permission is granted (it's
      // asked for when the switch is first used). Hidden if a policy or another extension controls it.
      let chromeSaving = true; // Chrome's default
      let chromeSavingControllable = true;
      if (await chrome.permissions.contains({ permissions: ['privacy'] })) {
        try {
          const setting = await chrome.privacy.services.passwordSavingEnabled.get({});
          chromeSaving = setting.value;
          chromeSavingControllable = setting.levelOfControl === 'controllable_by_this_extension' || setting.levelOfControl === 'controlled_by_this_extension';
        } catch {
          chromeSavingControllable = false;
        }
      }
      return { askToSave, chromeSaving: chromeSavingControllable ? chromeSaving : null, neverCount: neverSave.length };
    }
    case 'keys:set-prefs': {
      if (typeof msg.askToSave === 'boolean') await chrome.storage.local.set({ askToSave: msg.askToSave });
      if (msg.clearNever === true) await chrome.storage.local.remove('neverSave');
      if (typeof msg.chromeSaving === 'boolean') {
        if (!(await chrome.permissions.contains({ permissions: ['privacy'] }))) throw new KeysError('Allow Keys to change this setting first.', 'NO_PERMISSION');
        await chrome.privacy.services.passwordSavingEnabled.set({ value: msg.chromeSaving });
      }
      return { ok: true };
    }
    case 'keys:disconnect':
      try {
        await keys('/disconnect', { method: 'POST' });
      } finally {
        await setKey(null);
      }
      return { ok: true };
    default:
      throw new KeysError('Unknown request', 'ERROR');
  }
}

// Typed passwords waiting for an answer are dropped once the question lapses, even if no page asks again.
const SWEEP_ALARM = 'keys-sweep';
async function sweepPending() {
  const all = await chrome.storage.session.get(null);
  const stale = Object.entries(all).filter(([k, v]) => (k.startsWith('pending:') && Date.now() - v.at > PENDING_MS) || (k.startsWith('user:') && Date.now() - v.at > 10 * 60_000));
  if (stale.length) await chrome.storage.session.remove(stale.map(([k]) => k));
}
chrome.alarms.create(SWEEP_ALARM, { periodInMinutes: 1 });
chrome.alarms.onAlarm.addListener((alarm) => alarm.name === SWEEP_ALARM && void sweepPending());
void sweepPending();
void watchPairing(); // still waiting for a code when Chrome stopped this worker

// A closed tab's pending login goes with it.
chrome.tabs.onRemoved.addListener((tabId) => {
  captures.delete(tabId);
  void saveTask(tabId, () => chrome.storage.session.remove([`pending:${tabId}`, `user:${tabId}`])).catch(() => {});
});

chrome.runtime.onMessage.addListener((msg, sender, sendResponse) => {
  if (msg?.target === 'offscreen' || sender.id !== chrome.runtime.id) return false;
  // Content scripts report the page's address; only the extension's own pages report its origin.
  const fromExtensionPage = sender.url?.startsWith(`chrome-extension://${chrome.runtime.id}/`) ?? false;
  (fromExtensionPage ? fromPopup(msg) : fromPage(msg, sender)).then(
    (result) => sendResponse({ ok: true, result }),
    (e) => sendResponse({ ok: false, error: e.message, code: e.code ?? 'ERROR' }),
  );
  return true;
});
