import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import express from 'express';
import { getPublicSuffix } from 'tldts';
import type { NextFunction, Request, Response } from 'express';
import { tidyOnUnlock } from './backups.ts';
import { randomId, randomToken, safeEqual } from './crypto.ts';
import type { QuickUnlock } from './pin.ts';
import { SESSION_HEADER } from './security.ts';
import type { SessionManager } from './session.ts';
import { configDir } from './storage.ts';
import type { Storage } from './storage.ts';
import { HttpError, requireString } from './validate.ts';
import type { Vault } from './vault.ts';
import { createPasskey, originFor, signWith } from './passkeys.ts';
import { codeFor } from '../shared/totp.ts';
import { detailSubtitle } from '../shared/details.ts';
import type { BrowserPairing } from '../shared/types.ts';

/**
 * The browser extension's door into Keys. The extension never keeps passwords: it asks this
 * server, which reads the same database the app uses, and only while the vault is unlocked.
 *
 * A browser has to be paired once: the extension shows a short code and the person types it
 * into the unlocked app. The extension then holds a random token; only its hash is stored, in
 * browsers.json in this computer's settings folder (per vault), never in the database file: a
 * shared or planted file can't bring pairings with it. Same file and format as the desktop app.
 */

export const EXTENSION_HEADER = 'x-keys-extension';
/** `<timestamp>.<nonce>.<HMAC>`: the extension proves it holds the pairing key without sending it. */
export const EXTENSION_AUTH_HEADER = 'x-keys-extension-auth';
/** HMAC of the request's nonce: Keys proves it is Keys before the extension trusts an answer or sends a password. */
export const EXTENSION_PROOF_HEADER = 'x-keys-proof';
const SKEW_MS = 2 * 60_000;

const PAIR_TTL_MS = 3 * 60_000;
const MAX_PENDING = 5;
const CODE_ALPHABET = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789'; // no 0/O, 1/I/L
const EXTENSION_ORIGIN = /^chrome-extension:\/\/[a-p]{32}$/;

interface StoredPairing extends BrowserPairing {
  hash: string;
  /** The extension that asked to pair (chrome-extension://<id>); its token only works from there. */
  origin?: string;
}

interface Pending {
  code: string;
  origin: string;
  name: string;
  createdAt: number;
  status: 'pending' | 'approved';
  token?: string;
}

const hashToken = (token: string) => crypto.createHash('sha256').update(token).digest('base64');
const hmac = (key: string, text: string) => crypto.createHmac('sha256', key).update(text).digest('base64');
const sha256 = (data: Buffer | string) => crypto.createHash('sha256').update(data).digest('base64');
type RawRequest = Request & { rawBody?: Buffer };

function newCode(): string {
  return Array.from({ length: 6 }, () => CODE_ALPHABET[crypto.randomInt(CODE_ALPHABET.length)]).join('');
}

const normalizeCode = (raw: unknown) => (typeof raw === 'string' ? raw.toUpperCase().replace(/[^A-Z0-9]/g, '') : '');

function cleanName(raw: unknown): string {
  const name = typeof raw === 'string' ? raw.replace(/[\u0000-\u001f\u007f]/g, '').trim().slice(0, 40) : '';
  return name || 'Browser';
}

function siteOf(raw: string, assumeScheme: boolean): URL | null {
  const text = raw.trim();
  if (!text) return null;
  try {
    const url = new URL(assumeScheme && !/^[a-z][a-z0-9+.-]*:\/\//i.test(text) ? `https://${text}` : text);
    return url.protocol === 'https:' || url.protocol === 'http:' ? url : null;
  } catch {
    return null;
  }
}

const bareHost = (url: URL) => url.hostname.toLowerCase().replace(/^www\./, '');

/**
 * Whether a saved login belongs on a page. Same host (ignoring "www."), or a subdomain of the
 * saved host, so example.com also fills on accounts.example.com. A plain-http page only matches
 * a login saved with an explicit http:// address, and a saved port has to match. An address many
 * people share (github.io, co.uk) never covers its subdomains: those belong to someone else.
 */
export function matchesSite(entryUrl: string, pageUrl: string): boolean {
  const page = siteOf(pageUrl, false);
  const saved = siteOf(entryUrl, true);
  if (!page || !saved) return false;
  if (page.protocol === 'http:' && !/^http:\/\//i.test(entryUrl.trim())) return false;
  if (saved.port && saved.port !== page.port) return false;
  const want = bareHost(saved);
  const host = bareHost(page);
  return host === want || (want.includes('.') && host.endsWith(`.${want}`) && getPublicSuffix(want, { allowPrivateDomains: true }) !== want);
}

/** Any of a login's websites. */
export const matchesEntry = (e: { url: string; urls: string[] }, pageUrl: string) => [e.url, ...e.urls].some((u) => matchesSite(u, pageUrl));

interface Deps {
  vault: Vault;
  storage: Storage;
  sessions: SessionManager;
  quick: QuickUnlock;
  appUrl: string;
}

export function createExtensionApi({ vault, storage, sessions, quick, appUrl }: Deps) {
  // The raw body is kept: request signatures cover it.
  const json = express.json({ limit: '64kb', verify: (req, _res, buf) => void ((req as RawRequest).rawBody = buf) });
  const pending = new Map<string, Pending>();
  const usedNonces = new Map<string, number>(); // nonce → when it may be forgotten (a replayed request is refused)

  const sweep = () => {
    const now = Date.now();
    for (const [id, p] of pending) if (now - p.createdAt > PAIR_TTL_MS) pending.delete(id);
  };

  // Keyed by the vault's id (its created_at), so another vault opened here has its own list.
  const memory = storage.info().path === ':memory:';
  const memPairings: Record<string, StoredPairing[]> = {};
  const pairingsFile = path.join(configDir(), 'browsers.json');
  // Read outside any try: a database that's briefly unreachable must fail the request,
  // not look like "no browsers paired" (the extension would then forget its connection).
  const vaultKey = () => vault.store.getMeta('created_at') ?? '';
  const readAll = (): Record<string, StoredPairing[]> => {
    if (memory) return memPairings;
    try {
      const all: unknown = JSON.parse(fs.readFileSync(pairingsFile, 'utf8'));
      return all && typeof all === 'object' && !Array.isArray(all) ? (all as Record<string, StoredPairing[]>) : {};
    } catch {
      return {};
    }
  };
  const readPairings = (): StoredPairing[] => {
    const list = readAll()[vaultKey()];
    return Array.isArray(list) ? list : [];
  };
  const writePairings = (list: StoredPairing[]) => {
    const id = vaultKey();
    const all = readAll();
    all[id] = list;
    if (memory) return;
    try {
      fs.mkdirSync(path.dirname(pairingsFile), { recursive: true, mode: 0o700 });
      const tmp = `${pairingsFile}.tmp`;
      fs.writeFileSync(tmp, JSON.stringify(all), { mode: 0o600 });
      fs.renameSync(tmp, pairingsFile);
    } catch {
      throw new HttpError(500, 'Keys couldn’t save the browser connection');
    }
  };
  const publicPairing = ({ hash: _hash, origin: _origin, ...p }: StoredPairing): BrowserPairing => p;

  // ---------------------------------------------------------------- extension side

  /**
   * Web pages can't call these: a custom header forces a CORS preflight, which is never granted.
   * An Origin, when sent, has to be an extension's.
   */
  const guard = (req: Request, res: Response, next: NextFunction) => {
    res.setHeader('Cache-Control', 'no-store');
    const origin = req.headers.origin;
    if (req.method === 'OPTIONS' || req.headers[EXTENSION_HEADER] !== '1' || (origin && !EXTENSION_ORIGIN.test(origin))) {
      res.status(403).json({ error: 'Request blocked', code: 'FORBIDDEN' });
      return;
    }
    // Chrome always names the extension on POSTs: a token replayed from elsewhere (curl, malware
    // holding a copied token) without an Origin can't unlock, save or read secrets.
    if (req.method === 'POST' && !origin) {
      res.status(403).json({ error: 'Request blocked', code: 'FORBIDDEN' });
      return;
    }
    next();
  };

  /**
   * The paired browser making this request, or a 401 that tells the extension to pair again.
   * The extension never sends its key (the token's hash, which is all Keys keeps): it signs the
   * method, path, time, a fresh nonce and the body. A copied request can't be replayed or altered,
   * and Keys answers with its own proof so a program squatting on the port can't pose as Keys.
   */
  const pairingOf = (req: Request, res: Response): StoredPairing => {
    const header = req.headers[EXTENSION_AUTH_HEADER];
    const [ts, nonce, mac] = typeof header === 'string' ? header.split('.') : [];
    const now = Date.now();
    for (const [n, until] of usedNonces) if (until < now) usedNonces.delete(n);
    if (ts && nonce && mac && /^[A-Za-z0-9_-]{16,64}$/.test(nonce) && Math.abs(now - Number(ts)) < SKEW_MS && !usedNonces.has(nonce)) {
      const body = sha256((req as RawRequest).rawBody ?? '');
      const message = `${req.method}\n${req.originalUrl}\n${ts}\n${nonce}\n${body}`;
      const list = readPairings();
      const found = list.find((p) => safeEqual(hmac(p.hash, message), mac));
      // Chrome leaves Origin off some extension requests (plain GETs), so only a different one is refused.
      const origin = req.headers.origin;
      if (found && !(found.origin && origin && origin !== found.origin)) {
        usedNonces.set(nonce, now + 2 * SKEW_MS);
        res.setHeader(EXTENSION_PROOF_HEADER, hmac(found.hash, `keys-server\n${nonce}`));
        // Remembered roughly, so a busy page doesn't write to the database on every request.
        if (!found.lastUsedAt || now - found.lastUsedAt > 60_000) {
          found.lastUsedAt = now;
          writePairings(list);
        }
        return found;
      }
    }
    throw new HttpError(401, 'This browser isn’t connected to Keys', 'NOT_PAIRED');
  };

  /** The vault key, if Keys is unlocked. Filling counts as activity, so Keys stays unlocked while you use it. */
  const keyFor = (touch: boolean): Buffer => {
    const key = sessions.peek(touch);
    if (!key) throw new HttpError(401, 'Keys is locked', 'LOCKED');
    return key;
  };

  const ext = express.Router();
  ext.use(guard);

  ext.post('/pair', json, (req, res) => {
    sweep();
    if (!storage.available || !vault.isInitialized()) throw new HttpError(409, 'Set up Keys first, then connect this browser', 'NO_VAULT');
    // Only an extension can ask (browsers always send its Origin), and each one gets a single open request,
    // so no one can use up the slots to block real pairing.
    const origin = req.headers.origin;
    if (!origin || !EXTENSION_ORIGIN.test(origin)) throw new HttpError(403, 'Request blocked', 'FORBIDDEN');
    for (const [id, p] of pending) if (p.origin === origin && p.status === 'pending') pending.delete(id);
    if (pending.size >= MAX_PENDING) throw new HttpError(429, 'Too many connection requests. Try again in a few minutes');
    const requestId = randomId();
    const codesInUse = new Set([...pending.values()].map((p) => p.code));
    let code = newCode();
    while (codesInUse.has(code)) code = newCode();
    pending.set(requestId, { code, origin, name: cleanName(req.body?.name), createdAt: Date.now(), status: 'pending' });
    res.json({ requestId, code, expiresAt: Date.now() + PAIR_TTL_MS, appUrl });
  });

  ext.get('/pair/:id', (req, res) => {
    sweep();
    const p = pending.get(req.params.id);
    if (!p) return void res.json({ status: 'expired' });
    // Only the extension that asked collects the token (when its browser says who it is).
    const origin = req.headers.origin;
    if (origin && origin !== p.origin) return void res.json({ status: 'expired' });
    if (p.status === 'approved') {
      pending.delete(req.params.id); // the token is handed over exactly once
      return void res.json({ status: 'approved', token: p.token });
    }
    res.json({ status: 'pending' });
  });

  ext.get('/status', (req, res) => {
    const pairing = pairingOf(req, res);
    const key = sessions.peek(false);
    res.json({
      unlocked: key !== null,
      credential: vault.credential(),
      appUrl,
      browser: pairing.name,
      clipboardClearSeconds: vault.getSettings().clipboardClearSeconds,
    });
  });

  /** Logins for the page (or all of them, for the popup's search). Never includes passwords. */
  ext.get('/logins', (req, res) => {
    pairingOf(req, res);
    const key = keyFor(false);
    const url = typeof req.query.url === 'string' ? req.query.url : '';
    const all = req.query.all === '1';
    const logins = vault
      .listEntries(key)
      .filter((e) => e.type === 'login' && (e.username || e.password || e.totp))
      .map((e) => ({ id: e.id, title: e.title, username: e.username, url: e.url, icon: e.icon, hasTotp: Boolean(e.totp), matches: Boolean(url) && matchesEntry(e, url) }))
      .filter((e) => all || e.matches)
      .sort((a, b) => Number(b.matches) - Number(a.matches) || a.title.localeCompare(b.title));
    res.json({ logins });
  });

  /** A login's username and password, but only for a page it belongs to. */
  ext.post('/fill', json, async (req, res) => {
    pairingOf(req, res);
    const key = keyFor(true);
    const id = requireString(req.body?.id, 'Item', 64);
    const url = requireString(req.body?.url, 'Page address', 4096);
    const entry = vault.getEntry(key, id);
    if (entry.type !== 'login' || !matchesEntry(entry, url)) throw new HttpError(403, 'That login isn’t for this site', 'WRONG_SITE');
    res.json({ username: entry.username, password: entry.password, code: await codeFor(entry.totp) });
  });

  /** Cards and people for checkout and address forms: names and last digits only. */
  ext.get('/wallet', (req, res) => {
    pairingOf(req, res);
    const items = vault
      .listEntries(keyFor(false))
      .filter((e) => e.type === 'card' || e.type === 'identity')
      .map((e) => ({ id: e.id, type: e.type, title: e.title, subtitle: detailSubtitle(e.type, e.details), icon: e.icon }))
      .sort((a, b) => a.title.localeCompare(b.title));
    res.json({ items });
  });

  /** One card or identity, after the person picked it. Never a card's PIN, and never over plain http. */
  ext.post('/wallet/fill', json, (req, res) => {
    pairingOf(req, res);
    const key = keyFor(true);
    const page = siteOf(requireString(req.body?.url, 'Page address', 4096), false);
    if (!page || (page.protocol !== 'https:' && !['localhost', '127.0.0.1'].includes(page.hostname))) {
      throw new HttpError(403, 'This page isn’t secure (no https), so Keys won’t fill cards or addresses here', 'NOT_SECURE');
    }
    const entry = vault.getEntry(key, requireString(req.body?.id, 'Item', 64));
    if (entry.type !== 'card' && entry.type !== 'identity') throw new HttpError(400, 'Only cards and identities can be filled here');
    const { pin: _pin, ...details } = entry.details;
    res.json({ type: entry.type, details });
  });

  // ---- passkeys

  const passkeyInput = (body: unknown) => {
    const o = (body ?? {}) as Record<string, unknown>;
    const url = requireString(o.url, 'Page address', 4096);
    const rpId = requireString(o.rpId, 'Site', 253).toLowerCase();
    const ids = Array.isArray(o.credentials) ? o.credentials.filter((c): c is string => typeof c === 'string').slice(0, 200) : [];
    const word = (k: string, max: number) => (typeof o[k] === 'string' ? o[k].slice(0, max) : '');
    return { url, rpId, origin: originFor(url, rpId), ids, word, challenge: word('challenge', 4096) };
  };
  const passkeysFor = (key: Buffer, rpId: string, ids: string[]) =>
    vault.listEntries(key).flatMap((e) => e.passkeys.filter((p) => p.rpId === rpId && (!ids.length || ids.includes(p.credentialId))).map((passkey) => ({ entry: e, passkey })));

  /** Which saved passkeys a sign-in could use. Asking says nothing to the page (the extension shows them itself). */
  ext.post('/passkeys', json, (req, res) => {
    pairingOf(req, res);
    const { rpId, ids } = passkeyInput(req.body);
    const found = passkeysFor(keyFor(false), rpId, ids);
    res.json({ passkeys: found.map(({ entry, passkey }) => ({ credentialId: passkey.credentialId, title: entry.title, username: passkey.userName || entry.username, icon: entry.icon })) });
  });

  /** Makes a passkey and saves it: in the login it belongs to (same site and username), or a new one. */
  ext.post('/passkeys/create', json, (req, res) => {
    pairingOf(req, res);
    const key = keyFor(true);
    const { url, rpId, origin, ids, word, challenge } = passkeyInput(req.body);
    if (ids.length && passkeysFor(key, rpId, ids).length) throw new HttpError(409, 'Keys already has a passkey for this account', 'HAS_PASSKEY');
    const userName = word('userName', 512);
    const { passkey, response } = createPasskey({ rpId, userHandle: word('userHandle', 512), userName, userDisplayName: word('userDisplayName', 512) }, challenge, origin);
    const same = (e: { username: string }) => e.username.trim().toLowerCase() === userName.trim().toLowerCase();
    const home = vault.listEntries(key).find((e) => e.type === 'login' && matchesEntry(e, url) && same(e));
    if (home) vault.patchEntryData(key, home.id, { passkeys: [...home.passkeys, passkey] }, undefined, true);
    else {
      vault.createEntry(
        key,
        { type: 'login', title: rpId.slice(0, 200), username: userName.trim(), password: '', url: rpId, notes: '', codes: '', categoryId: null, favorite: false, icon: '', customFields: [], totp: '', urls: [], details: {} },
        { passkeys: [passkey] },
      );
    }
    res.json(response);
  });

  ext.post('/passkeys/sign', json, (req, res) => {
    pairingOf(req, res);
    const key = keyFor(true);
    const { rpId, origin, ids, challenge } = passkeyInput(req.body);
    const found = ids.length === 1 ? passkeysFor(key, rpId, ids)[0] : undefined;
    if (!found) throw new HttpError(404, 'That passkey isn’t in Keys any more');
    res.json(signWith(found.passkey, challenge, origin));
  });

  /**
   * Offering to save what was typed into a sign-in form. `check` only says what saving would do
   * (nothing is written); `save` needs the person's click on the prompt, which the extension enforces.
   */
  /**
   * The saved login a submitted one would update: same username, one of its websites is exactly this site.
   * (Filling also works on subdomains, but a subdomain must never overwrite its parent's password.)
   */
  const loginFor = (key: Buffer, url: string, username: string) => {
    const page = siteOf(url, false);
    const here = (address: string) => {
      const saved = siteOf(address, true);
      return saved !== null && page !== null && bareHost(saved) === bareHost(page) && saved.port === page.port && matchesSite(address, url);
    };
    return vault.listEntries(key).find((e) => {
      return (
        e.type === 'login' &&
        [e.url, ...e.urls].some(here) &&
        e.username.trim().toLowerCase() === username.trim().toLowerCase()
      );
    });
  };

  const saveInput = (body: unknown) => {
    const o = (body ?? {}) as Record<string, unknown>;
    const url = requireString(o.url, 'Page address', 4096);
    const site = siteOf(url, false);
    if (!site) throw new HttpError(400, 'Only websites can be saved');
    const password = requireString(o.password, 'Password', 4096);
    const username = typeof o.username === 'string' ? o.username.slice(0, 512) : '';
    return { url, site, username, password };
  };

  ext.post('/save/check', json, (req, res) => {
    pairingOf(req, res);
    const key = keyFor(false);
    const { url, username, password } = saveInput(req.body);
    const existing = loginFor(key, url, username);
    res.json({ status: !existing ? 'new' : existing.password === password ? 'same' : 'update', title: existing?.title ?? null });
  });

  ext.post('/save', json, (req, res) => {
    pairingOf(req, res);
    const key = keyFor(true);
    const { url, site, username, password } = saveInput(req.body);
    const existing = loginFor(key, url, username);
    if (existing) {
      if (existing.password === password) return void res.json({ status: 'same', id: existing.id });
      const { id: _i, createdAt: _c, updatedAt: _u, passwordUpdatedAt: _p, history: _h, breach: _b, ...input } = existing;
      vault.updateEntry(key, existing.id, { ...input, password });
      return void res.json({ status: 'updated', id: existing.id });
    }
    const host = site.hostname.replace(/^www\./, '');
    const created = vault.createEntry(key, {
      type: 'login',
      title: host.slice(0, 200),
      username: username.trim(),
      password,
      url: site.protocol === 'https:' ? host + (site.port ? `:${site.port}` : '') : site.origin,
      notes: '',
      codes: '',
      categoryId: null,
      favorite: false,
      icon: '',
      customFields: [],
      totp: '',
      urls: [],
      details: {},
    });
    res.json({ status: 'saved', id: created.id });
  });

  /** For the popup's copy buttons, which the person presses themselves. */
  ext.post('/secret', json, async (req, res) => {
    pairingOf(req, res);
    const key = keyFor(true);
    const entry = vault.getEntry(key, requireString(req.body?.id, 'Item', 64));
    if (entry.type !== 'login') throw new HttpError(400, 'Only logins can be copied here');
    res.json({ username: entry.username, password: entry.password, code: await codeFor(entry.totp) });
  });

  /** Unlocks Keys from the extension, with the same password checks and lockout as the app. */
  ext.post('/unlock', json, async (req, res) => {
    pairingOf(req, res);
    if (sessions.unlocked) return void res.json({ unlocked: true });
    const secret = vault.credential().type === 'none' ? '' : requireString(req.body?.secret, 'Password', 1024);
    const key = await vault.unlock(secret);
    // The app may have unlocked meanwhile: keep its session instead of replacing it.
    if (sessions.unlocked) {
      key.fill(0);
      return void res.json({ unlocked: true });
    }
    const pin = vault.readPin(key);
    if (pin) await quick.arm(key, pin);
    tidyOnUnlock(vault, key);
    sessions.open(key);
    res.json({ unlocked: true });
  });

  ext.post('/lock', (req, res) => {
    pairingOf(req, res);
    sessions.lock();
    res.json({ unlocked: false });
  });

  /** The extension forgetting itself ("Disconnect" in its settings). */
  ext.post('/disconnect', (req, res) => {
    const pairing = pairingOf(req, res);
    writePairings(readPairings().filter((p) => p.id !== pairing.id));
    res.json({ ok: true });
  });

  // ---------------------------------------------------------------- app side

  /** Managing browsers from the app's Settings: needs the app's own unlocked session. */
  const manage = express.Router();
  const appKey = (req: Request) => {
    const token = req.headers[SESSION_HEADER];
    if (!sessions.authorize(typeof token === 'string' ? token : undefined)) throw new HttpError(401, 'Locked. Unlock to continue', 'LOCKED');
  };

  manage.get('/browsers', (req, res) => {
    appKey(req);
    res.json(readPairings().map(publicPairing));
  });

  manage.post('/browsers/approve', json, (req, res) => {
    appKey(req);
    sweep();
    const code = normalizeCode(req.body?.code);
    const match = [...pending.entries()].find(([, p]) => p.status === 'pending' && code.length === 6 && safeEqual(p.code, code));
    if (!match) throw new HttpError(404, 'That code doesn’t match. Check the code in the extension, or start again there', 'BAD_CODE');
    const [, p] = match;
    const token = randomToken();
    const pairing: StoredPairing = { id: randomId(), name: p.name, createdAt: Date.now(), lastUsedAt: null, hash: hashToken(token), origin: p.origin };
    writePairings([...readPairings(), pairing]);
    p.status = 'approved';
    p.token = token;
    res.json(publicPairing(pairing));
  });

  manage.delete('/browsers/:id', (req, res) => {
    appKey(req);
    const list = readPairings();
    if (!list.some((p) => p.id === req.params.id)) throw new HttpError(404, 'That browser isn’t connected');
    writePairings(list.filter((p) => p.id !== req.params.id));
    res.json({ ok: true });
  });

  return { extension: ext, manage };
}
