import express from 'express';
import type { Request, Response } from 'express';
import { buildAuditReport, checkBreaches, rateLogins } from './audit.ts';
import type { RangeFetcher } from './audit.ts';
import { fetchSiteIcon } from './favicon.ts';
import { browse, Storage } from './storage.ts';
import { findConflicts, mergeConflict } from './sharing.ts';
import type { Presence } from './sharing.ts';
import type { IconFetcher } from './favicon.ts';
import { exportVault, importVault } from './importExport.ts';
import { SESSION_HEADER } from './security.ts';
import type { SessionManager } from './session.ts';
import { validatePin } from './pin.ts';
import type { QuickUnlock } from './pin.ts';
import { checkStrength } from './strength.ts';
import { cleanFileName, HttpError, requireString, sanitizeCategoryName, sanitizeEntryInput } from './validate.ts';
import { MIN_MASTER_LENGTH, publicEntry } from './vault.ts';
import { backUp, forgetBackups, listBackups, restoreFile, restoreInto, tidyOnUnlock } from './backups.ts';
import { AutoUnlock } from './autoUnlock.ts';
import type { Vault } from './vault.ts';
import { CATEGORY_COLORS, ENTRY_TYPES, MASTER_PIN_LENGTHS } from '../shared/types.ts';

import type { Credential, ExportFormat, VaultStatus } from '../shared/types.ts';
import { readFileSync } from 'node:fs';

/** The version shown in Settings: the same number as the desktop app's. */
const APP_VERSION: string = (() => {
  try {
    return JSON.parse(readFileSync(new URL('../package.json', import.meta.url), 'utf8')).version;
  } catch {
    return '';
  }
})();

const CREDENTIAL_LABELS = { password: 'master password', pin: 'PIN' } as const;

interface Deps {
  vault: Vault;
  sessions: SessionManager;
  quick: QuickUnlock;
  auto: AutoUnlock;
  fetchRange?: RangeFetcher;
  fetchIcon?: IconFetcher;
  storage: Storage;
  presence: Presence;
}

export function createApi({ vault, storage, sessions, quick, auto, presence, fetchRange, fetchIcon }: Deps): express.Router {
  const api = express.Router();
  const json = express.json({ limit: '1mb' });
  let iconFetches = 0;
  // Backups carry each distinct website icon once (about 11 KB each): room for a large vault, and export refuses anything bigger.
  const MAX_BACKUP_CHARS = 250_000_000;
  const bigJson = express.json({ limit: '260mb' });

  const tokenOf = (req: Request) => {
    const token = req.headers[SESSION_HEADER];
    return typeof token === 'string' ? token : undefined;
  };
  const opened = (req: Request, res: Response, key: Buffer) => {
    tidyOnUnlock(vault, key);
    const sessionToken = sessions.open(key);
    res.json({ ...status(req), sessionToken, unlocked: true, expiresAt: sessions.expiresAt(), settings: vault.getSettings() });
  };

  /** Returns the live vault key or throws 401. Call again after any `await` that precedes key use. */
  const keyFor = (req: Request, touch = true): Buffer => {
    const key = sessions.authorize(tokenOf(req), touch);
    if (!key) throw new HttpError(401, 'Locked. Unlock to continue', 'LOCKED');
    return key;
  };

  const status = (req: Request): VaultStatus => {
    if (!storage.available) {
      // The chosen file can't be opened (not synced yet, moved, no permission): say so instead of offering setup.
      return {
        storage: storage.info(),
        initialized: false,
        unlocked: false,
        lockoutUntil: null,
        expiresAt: null,
        settings: null,
        appearance: 'system',
        pin: null,
        credential: { type: 'password' },
        autoUnlock: false,
        recoveryKit: false,
      };
    }
    const initialized = vault.isInitialized();
    const credential = initialized ? vault.credential() : { type: 'password' } as const;
    const unlocked = sessions.authorize(tokenOf(req), false) !== null;
    return {
      storage: storage.info(),
      initialized,
      unlocked,
      lockoutUntil: vault.lockoutUntil(),
      expiresAt: unlocked ? sessions.expiresAt() : null,
      settings: unlocked ? vault.getSettings() : null,
      appearance: initialized ? vault.getSettings().appearance : 'system',
      pin: pinStatus(),
      credential,
      autoUnlock: initialized && credential.type !== 'none' && auto.has(autoId()),
      recoveryKit: initialized && vault.hasRecoveryKit(),
    };
  };

  /** Which saved key belongs to the vault open right now. */
  const autoId = () => (storage.available ? AutoUnlock.id(storage.info().path, vault.store.getMeta('created_at'), vault.store.getMeta('wrapped_key')) : null);

  const pinStatus = () => {
    const length = vault.isInitialized() ? vault.pinLength() : null;
    return length ? { length, available: quick.armed, attemptsLeft: quick.attemptsLeft } : null;
  };

  /** A master-password unlock re-arms PIN unlock (fresh attempts) when a PIN is set. */
  const rearmPin = async (key: Buffer) => {
    const pin = vault.readPin(key);
    if (pin) await quick.arm(key, pin);
  };

  /** Validates a new vault credential (a PIN, or a master password for anything else) and returns its descriptor. */
  const checkCredential = (value: string, type: unknown): Credential => {
    if (type === 'pin') {
      const pin = validatePin(value, MASTER_PIN_LENGTHS);
      return { type: 'pin', length: pin.length as 4 | 6 };
    }
    assertStrongMaster(value);
    return { type: 'password' };
  };

  const assertStrongMaster = (password: string) => {
    if (password.length < MIN_MASTER_LENGTH) {
      throw new HttpError(400, `Master password must be at least ${MIN_MASTER_LENGTH} characters`);
    }
    if (checkStrength(password).score < 3) {
      throw new HttpError(400, 'Master password is too easy to guess. Use a longer passphrase.');
    }
  };

  // ------------------------------------------------------------ session

  api.get('/status', (req, res) => {
    res.json(status(req));
  });

  // ------------------------------------------------------------ storage
  // Which SQLite file Keys uses. Switching to a different file locks the app,
  // since that file has its own master password.

  /**
   * Changing which file Keys uses requires the current credential, or a live session
   * for a vault with no credential. An unavailable or empty file can be switched from setup.
   */
  const requireCurrent = async (req: Request) => {
    if (!storage.available || !vault.isInitialized()) return;
    const type = vault.credential().type;
    if (type === 'none') {
      keyFor(req);
      return;
    }
    const current = typeof req.body?.current === 'string' ? req.body.current.slice(0, 1024) : '';
    const name = CREDENTIAL_LABELS[type];
    if (!current) throw new HttpError(400, `Enter your ${name} to change the database`);
    if (!(await vault.verifyPassword(current))) throw new HttpError(401, `Incorrect ${name}`, 'BAD_PASSWORD');
  };

  const switched = (req: Request, res: Response) => {
    sessions.lock();
    quick.disarm();
    res.json(status(req));
  };

  api.post('/storage/connect', json, async (req, res) => {
    await requireCurrent(req);
    storage.connect(req.body?.path);
    switched(req, res);
  });

  api.post('/storage/create', json, async (req, res) => {
    await requireCurrent(req);
    storage.create(req.body?.path);
    switched(req, res);
  });

  api.post('/storage/default', json, async (req, res) => {
    await requireCurrent(req);
    storage.useDefault();
    switched(req, res);
  });

  api.post('/storage/retry', (req, res) => {
    storage.retry();
    res.json(status(req));
  });

  /** Copies everything to a new file and keeps working from there; same data, so the session stays open. */
  api.post('/storage/move', json, async (req, res) => {
    keyFor(req);
    await requireCurrent(req);
    keyFor(req, false);
    const hadAuto = auto.has(autoId());
    storage.move(req.body?.path);
    const movedId = hadAuto ? autoId() : null;
    const liveKey = sessions.authorize(tokenOf(req), false);
    if (movedId && liveKey) {
      try {
        // The old database still exists, so keep its saved key and register the copy too.
        auto.save(movedId, liveKey);
      } catch (err) {
        console.warn('Could not carry automatic unlock to the moved database:', err instanceof Error ? err.name : 'unknown');
      }
    }
    res.json(status(req));
  });

  /** Erases this database in place. The file stays, empty, ready for a fresh setup. */
  api.post('/storage/wipe', json, async (req, res) => {
    keyFor(req);
    await requireCurrent(req);
    auto.remove(autoId());
    const id = vault.store.getMeta('created_at');
    vault.store.wipe();
    forgetBackups(id);
    switched(req, res);
  });

  // ---- automatic backups

  const vaultId = () => (storage.available ? vault.store.getMeta('created_at') : null);

  /** Not secret (names, dates and sizes), and needed when the database itself can't be opened. */
  api.get('/backups', (req, res) => {
    if (storage.available && vault.isInitialized()) keyFor(req, false);
    res.json(listBackups(vaultId()));
  });

  api.post('/backups', (req, res) => {
    keyFor(req);
    if (!backUp(vault.store, true)) throw new HttpError(500, 'Keys couldn’t save a backup. Check the free space on this computer');
    res.json(listBackups(vaultId()));
  });

  /** Goes back to a backup. Keys locks: the vault opens with the password it had then. */
  api.post('/backups/restore', json, async (req, res) => {
    if (!storage.available) {
      restoreFile(storage.info().path, req.body?.name);
      storage.retry();
    } else {
      if (vault.isInitialized()) keyFor(req);
      await requireCurrent(req);
      restoreInto(vault.store, req.body?.name);
    }
    switched(req, res);
  });

  /** An empty Keys database (all tables, no data) to save anywhere and connect later. */
  api.get('/storage/template', (_req, res) => {
    res.json({ filename: 'Keys.sqlite', data: Storage.template().toString('base64') });
  });

  api.post('/storage/browse', json, async (req, res) => {
    res.json({ path: await browse(req.body?.mode === 'save' ? 'save' : 'open') });
  });

  api.post('/setup', json, async (req, res) => {
    const type = req.body?.type;
    const password = type === 'none' ? '' : requireString(req.body?.password, 'Master password', 1024);
    const credential = type === 'none' ? { type } as const : checkCredential(password, type);
    const key = await vault.setup(password, credential);
    opened(req, res, key);
  });

  api.post('/unlock', json, async (req, res) => {
    const password = vault.credential().type === 'none' ? '' : requireString(req.body?.password, 'Master password', 1024);
    const key = await vault.unlock(password);
    await rearmPin(key);
    opened(req, res, key);
  });

  api.post('/unlock/pin', json, async (req, res) => {
    if (!vault.isInitialized()) throw new HttpError(409, 'Setup isn’t finished yet');
    const pin = typeof req.body?.pin === 'string' ? req.body.pin.slice(0, 16) : '';
    const key = await quick.unlock(pin);
    if (!key) {
      if (!quick.armed) {
        throw new HttpError(401, 'Too many wrong PINs. Use your master password to unlock.', 'PIN_EXHAUSTED');
      }
      const left = quick.attemptsLeft;
      throw new HttpError(401, `Wrong PIN. ${left} ${left === 1 ? 'try' : 'tries'} left before the master password is needed.`, 'BAD_PIN');
    }
    opened(req, res, key);
  });

  /** Forgot the password: the emergency kit's key, and what the vault should open with from now on. */
  api.post('/unlock/recovery', json, async (req, res) => {
    if (!vault.isInitialized()) throw new HttpError(409, 'Setup isn’t finished yet');
    const recoveryKey = requireString(req.body?.recoveryKey, 'Recovery key', 200);
    const next = requireString(req.body?.next, 'New password', 1024);
    const credential = checkCredential(next, req.body?.type);
    const before = autoId();
    const key = await vault.recover(recoveryKey, next, credential);
    credentialChanged(before);
    opened(req, res, key);
  });

  /** What was saved under the old key stops working; older backups would still open with the old password. */
  const credentialChanged = (before: string | null) => {
    quick.disarm();
    try {
      auto.remove(before);
    } catch (err) {
      console.warn('Could not remove automatic unlock:', err instanceof Error ? err.name : 'unknown');
    }
    forgetBackups(vaultId());
    backUp(vault.store, true);
  };

  /** A new emergency kit. The key is in this answer only; any earlier kit stops working. */
  api.post('/recovery-kit', json, async (req, res) => {
    keyFor(req);
    const type = vault.credential().type;
    if (type === 'none') throw new HttpError(409, 'This vault opens without a password, so it needs no emergency kit');
    const current = typeof req.body?.current === 'string' ? req.body.current.slice(0, 1024) : '';
    const name = CREDENTIAL_LABELS[type];
    if (!current) throw new HttpError(400, `Enter your ${name}`);
    if (!(await vault.verifyPassword(current))) throw new HttpError(401, `Incorrect ${name}`, 'BAD_PASSWORD');
    keyFor(req);
    const recoveryKey = await vault.createRecoveryKey(() => keyFor(req, false));
    res.json({ recoveryKey, path: storage.info().path, createdAt: Date.now() });
  });

  api.delete('/recovery-kit', (req, res) => {
    keyFor(req);
    vault.store.deleteMeta('recovery');
    res.json(status(req));
  });

  /** Opens without a PIN or password when this computer was told to (Settings). */
  api.post('/unlock/auto', (req, res) => {
    if (!vault.isInitialized()) throw new HttpError(409, 'Setup isn’t finished yet');
    if (vault.credential().type === 'none') throw new HttpError(401, 'Use Unlock to open this vault', 'NO_AUTO_UNLOCK');
    const key = auto.get(autoId());
    if (!key) throw new HttpError(401, 'This computer doesn’t open Keys on its own', 'NO_AUTO_UNLOCK');
    opened(req, res, key);
  });

  /** Turning it on asks for the PIN or password once, so an unattended open session can't do it. */
  api.post('/auto-unlock', json, async (req, res) => {
    keyFor(req);
    const type = vault.credential().type;
    if (type === 'none') throw new HttpError(409, 'This vault already opens without a password or PIN');
    const current = typeof req.body?.current === 'string' ? req.body.current.slice(0, 1024) : '';
    const name = CREDENTIAL_LABELS[type];
    if (!current) throw new HttpError(400, `Enter your ${name}`);
    if (!(await vault.verifyPassword(current))) throw new HttpError(401, `Incorrect ${name}`, 'BAD_PASSWORD');
    const id = autoId();
    if (!id) throw new HttpError(409, 'The database isn’t available');
    auto.save(id, keyFor(req, false));
    res.json(status(req));
  });

  api.delete('/auto-unlock', (req, res) => {
    keyFor(req);
    auto.remove(autoId());
    res.json(status(req));
  });

  // ---------------------------------------------------------------- PIN

  api.post('/pin', json, async (req, res) => {
    keyFor(req);
    const type = vault.credential().type;
    if (type === 'pin') {
      throw new HttpError(409, 'You already unlock with a PIN.', 'PIN_VAULT');
    }
    if (type === 'none') throw new HttpError(409, 'Set a master password before enabling quick unlock');
    const pin = validatePin(req.body?.pin);
    const master = requireString(req.body?.masterPassword, 'Master password', 1024);
    if (!(await vault.verifyPassword(master))) throw new HttpError(401, 'Incorrect master password', 'BAD_PASSWORD');
    const key = keyFor(req);
    vault.savePin(key, pin);
    await quick.arm(keyFor(req, false), pin);
    res.json({ pin: pinStatus() });
  });

  api.delete('/pin', (req, res) => {
    keyFor(req);
    vault.removePin();
    quick.disarm();
    res.json({ pin: null });
  });

  api.post('/lock', (req, res) => {
    if (sessions.authorize(tokenOf(req), false)) sessions.lock();
    res.json({ ok: true });
  });

  api.post('/session/ping', (req, res) => {
    keyFor(req);
    res.json({ expiresAt: sessions.expiresAt() });
  });

  // ------------------------------------------------------------- sharing
  // One file used from several computers through a synced folder.

  // The version Settings shows (the web version has no built-in updates: pull and rebuild).
  api.get('/app', (req, res) => {
    keyFor(req, false);
    res.json({ version: APP_VERSION });
  });

  /** Polled by the app: has the data changed on another device, who else has it open, any conflict copies. */
  api.get('/sync', (req, res) => {
    keyFor(req, false); // looking doesn't count as activity, so it never keeps Keys unlocked
    storage.checkForChanges();
    res.json({ revision: storage.revision, devices: presence.others(), conflicts: findConflicts(vault.store) });
  });

  /** Merges a conflict copy the sync app made (newest version of each item wins), then removes it. */
  api.post('/sync/merge', json, (req, res) => {
    const key = keyFor(req);
    const file = requireString(req.body?.path, 'Copy', 4096);
    try {
      res.json(mergeConflict(vault.store, file, key));
    } catch (err) {
      throw new HttpError(409, err instanceof Error ? err.message : 'Couldn’t merge that copy');
    }
  });

  // -------------------------------------------------------------- tools

  api.post('/tools/strength', json, (req, res) => {
    const password = typeof req.body?.password === 'string' ? req.body.password.slice(0, 1024) : '';
    const inputs = Array.isArray(req.body?.userInputs)
      ? req.body.userInputs.filter((s: unknown): s is string => typeof s === 'string').map((s: string) => s.slice(0, 200))
      : [];
    res.json(checkStrength(password, inputs));
  });

  // Used by the editor and login icon backfill. It contacts the website directly.
  api.post('/tools/site-icon', json, async (req, res) => {
    keyFor(req);
    const url = typeof req.body?.url === 'string' ? req.body.url.slice(0, 2048) : '';
    // At most 4 sites at once, 15 seconds each in all (slow sites can't tie Keys up).
    if (iconFetches >= 4) throw new HttpError(503, 'Busy fetching other icons. Try again in a moment');
    iconFetches++;
    // The slot is freed when the fetch really ends, not when we stop waiting for it.
    const work = fetchSiteIcon(url, fetchIcon).finally(() => iconFetches--);
    work.catch(() => {}); // a late failure after the timeout has nobody to report to
    let timer: NodeJS.Timeout | undefined;
    try {
      const timeout = new Promise<never>((_, reject) => {
        timer = setTimeout(() => reject(new HttpError(504, 'The website took too long')), 15_000);
      });
      res.json({ icon: await Promise.race([work, timeout]) });
    } finally {
      clearTimeout(timer);
    }
  });

  // ------------------------------------------------------------ entries

  api.get('/entries', (req, res) => {
    res.json(vault.listSummaries(keyFor(req, false))); // refreshes after a sync don't count as activity
  });

  api.get('/entries/:id', (req, res) => {
    res.json(publicEntry(vault.getEntry(keyFor(req), req.params.id)));
  });

  api.post('/entries', json, (req, res) => {
    const key = keyFor(req);
    res.status(201).json(publicEntry(vault.createEntry(key, sanitizeEntryInput(req.body))));
  });

  api.put('/entries/:id', json, (req, res) => {
    const key = keyFor(req);
    // The editor says which version it started from, so a save never silently undoes a change
    // that arrived meanwhile (from another computer, or the browser extension).
    const input = sanitizeEntryInput(req.body);
    const entry = vault.store.transaction(() => {
      const current = vault.getEntry(key, req.params.id);
      const revision = req.body?.baseRevision;
      const base = req.body?.baseUpdatedAt;
      if (typeof revision === 'number' ? current.revision !== revision : typeof base === 'number' && current.updatedAt !== base) {
        throw new HttpError(409, 'This item changed elsewhere after you opened it. Close it and open it again to see the latest, then make your change.', 'CHANGED');
      }
      return vault.updateEntry(key, req.params.id, input);
    });
    res.json(publicEntry(entry));
  });

  api.delete('/entries/:id', (req, res) => {
    keyFor(req);
    vault.deleteEntry(req.params.id);
    res.json({ ok: true });
  });

  const itemIds = (raw: unknown): string[] => {
    if (!Array.isArray(raw) || raw.length === 0 || raw.length > 10_000 || !raw.every((x) => typeof x === 'string' && x.length <= 64)) {
      throw new HttpError(400, 'Choose some items first');
    }
    return raw;
  };

  /** Removes several items at once, all or none. */
  api.post('/entries/delete', json, (req, res) => {
    keyFor(req);
    const ids = itemIds(req.body?.ids);
    vault.store.transaction(() => ids.forEach((id) => vault.deleteEntry(id)));
    res.json({ deleted: ids.length });
  });

  // ------------------------------------------------------ recently deleted

  api.get('/trash', (req, res) => {
    res.json(vault.listTrash(keyFor(req, false)));
  });

  api.post('/trash/restore', json, (req, res) => {
    const key = keyFor(req);
    const ids = itemIds(req.body?.ids);
    vault.restoreEntries(key, ids);
    res.json({ restored: ids.length });
  });

  /** Deleting for good requires an unlocked session and the vault credential, if set. */
  api.post('/trash/purge', json, async (req, res) => {
    keyFor(req);
    const all = req.body?.all === true;
    const ids = all ? null : itemIds(req.body?.ids);
    const type = vault.credential().type;
    if (type !== 'none') {
      const name = CREDENTIAL_LABELS[type];
      const current = typeof req.body?.current === 'string' ? req.body.current.slice(0, 1024) : '';
      if (!current) throw new HttpError(400, `Enter your ${name} to delete permanently`);
      if (!(await vault.verifyPassword(current))) throw new HttpError(401, `Incorrect ${name}`, 'BAD_PASSWORD');
    }
    const key = keyFor(req, false); // the session may have locked during the check
    const targets = ids ?? vault.listTrash(key).map((e) => e.id);
    if (targets.length) vault.purgeEntries(targets);
    res.json({ purged: targets.length });
  });

  /** Favourites or moves several items at once, all or none. */
  api.post('/entries/update', json, (req, res) => {
    const key = keyFor(req);
    const ids = itemIds(req.body?.ids);
    const body = req.body as Record<string, unknown>;
    const favorite = body.favorite;
    const moving = Object.hasOwn(body, 'categoryId');
    const categoryId = body.categoryId;
    if (favorite !== undefined && typeof favorite !== 'boolean') throw new HttpError(400, 'Invalid favourite value');
    if (moving && categoryId !== null && (typeof categoryId !== 'string' || categoryId.length > 64)) throw new HttpError(400, 'Invalid category');
    if (favorite === undefined && !moving) throw new HttpError(400, 'Nothing to change');
    vault.store.transaction(() => {
      for (const id of ids) {
        const input = sanitizeEntryInput(vault.getEntry(key, id));
        if (favorite !== undefined) input.favorite = favorite;
        if (moving) input.categoryId = categoryId as string | null;
        vault.updateEntry(key, id, input);
      }
    });
    res.json({ updated: ids.length });
  });

  // Sets only the picture. Not a user edit, so "recently edited" order stays the same.
  api.put('/entries/:id/icon', json, (req, res) => {
    const key = keyFor(req);
    const icon = sanitizeEntryInput({ type: 'login', title: 'x', icon: req.body?.icon }).icon;
    vault.getEntry(key, req.params.id);
    // Only fill a missing icon if the item still has the website we fetched it for.
    const automatic = req.body?.onlyIfEmpty === true;
    const expectedUrl = req.body?.expectedUrl;
    vault.patchEntryData(key, req.params.id, { icon }, automatic ? (d) => !d.icon && (expectedUrl === undefined || d.url === expectedUrl) : undefined, !automatic);
    res.json(publicEntry(vault.getEntry(key, req.params.id)));
  });

  api.delete('/entries/:id/history', (req, res) => {
    res.json(publicEntry(vault.clearHistory(keyFor(req), req.params.id)));
  });

  // ---- attached files (base64 in JSON: 10 MB grows to about 14)

  const fileJson = express.json({ limit: '15mb' });
  api.post('/entries/:id/files', fileJson, (req, res) => {
    const key = keyFor(req);
    if (typeof req.body?.data !== 'string') throw new HttpError(400, 'Choose a file');
    res.status(201).json(publicEntry(vault.addFile(key, String(req.params.id), cleanFileName(req.body.name), Buffer.from(req.body.data, 'base64'))));
  });

  api.get('/entries/:id/files/:file', (req, res) => {
    const { name, data } = vault.readFile(keyFor(req), req.params.id, req.params.file);
    res.json({ name, data: data.toString('base64') });
  });

  api.delete('/entries/:id/files/:file', (req, res) => {
    res.json(publicEntry(vault.removeFile(keyFor(req), req.params.id, req.params.file)));
  });

  api.delete('/entries/:id/passkeys/:credential', (req, res) => {
    const key = keyFor(req);
    const left = vault.getEntry(key, req.params.id).passkeys.filter((p) => p.credentialId !== req.params.credential);
    vault.patchEntryData(key, req.params.id, { passkeys: left }, undefined, true);
    res.json(publicEntry(vault.getEntry(key, req.params.id)));
  });

  // --------------------------------------------------------- categories

  api.get('/categories', (req, res) => {
    res.json(vault.listCategories(keyFor(req, false)));
  });

  api.post('/categories', json, (req, res) => {
    const key = keyFor(req);
    res.status(201).json(vault.createCategory(key, sanitizeCategoryName(req.body?.name)));
  });

  api.put('/categories/:id', json, (req, res) => {
    const key = keyFor(req);
    const color = req.body?.color;
    if (color !== undefined && color !== null && !Object.hasOwn(CATEGORY_COLORS, color)) throw new HttpError(400, 'Unknown folder colour');
    res.json(
      vault.updateCategory(key, req.params.id, {
        name: req.body?.name === undefined ? undefined : sanitizeCategoryName(req.body.name),
        color,
      }),
    );
  });

  api.delete('/categories/:id', (req, res) => {
    vault.deleteCategory(keyFor(req), req.params.id);
    res.json({ ok: true });
  });

  // ----------------------------------------------------------- settings

  api.get('/settings', (req, res) => {
    keyFor(req);
    res.json(vault.getSettings());
  });

  api.put('/settings', json, (req, res) => {
    keyFor(req);
    const settings = vault.updateSettings(req.body);
    res.json({ settings, expiresAt: sessions.expiresAt() });
  });

  /** Changes the unlock method and rotates the vault key. */
  api.post('/account/change-password', json, async (req, res) => {
    keyFor(req);
    const currentType = vault.credential().type;
    const type = req.body?.type;
    const current = currentType === 'none' ? '' : requireString(req.body?.current, 'Current password', 1024);
    const next = type === 'none' ? '' : requireString(req.body?.next, 'New password', 1024);
    const credential = type === 'none' ? { type } as const : checkCredential(next, type);
    if (current === next) throw new HttpError(400, 'The new one must be different');
    const before = autoId();
    const hadAuto = auto.has(before);
    const key = await vault.changePassword(current, next, credential);
    // The database already uses the new key. Update the session before deriving a quick-unlock key.
    credentialChanged(before);
    const pin = vault.readPin(key);
    if (hadAuto) {
      try {
        const after = autoId();
        if (after && currentType !== 'none' && credential.type !== 'none') auto.save(after, key);
      } catch (err) {
        console.warn('Could not update automatic unlock after changing the credential:', err instanceof Error ? err.name : 'unknown');
      }
    }
    // If the session locked while the credential was changing, keep it locked and report the saved change.
    if (sessions.authorize(tokenOf(req), false)) {
      sessions.rekey(key);
      if (pin) await quick.arm(key, pin);
    } else {
      sessions.lock(); // an intervening unlock would still have been using the previous key
      key.fill(0);
    }
    res.json({ ok: true, credential: vault.credential(), pin: pinStatus() });
  });

  // -------------------------------------------------------------- audit

  /**
   * The audit, without freezing the server: new or changed passwords are rated in small slices,
   * and each rating is kept inside its (encrypted) item so the next audit doesn't redo it.
   */
  const auditReport = async (req: Request) => {
    const entries = vault.listEntries(keyFor(req, false));
    const fresh = await rateLogins(entries);
    const passwords = new Map(entries.map((e) => [e.id, e.password]));
    const key = keyFor(req, false); // the session may have locked while rating
    if (fresh.size) {
      vault.store.transaction(() => {
        for (const [id, strength] of fresh) {
          // Skip anything edited while it was being rated: its rating would be for the old password.
          if (vault.store.get('entries', id)) vault.patchEntryData(key, id, { strength }, (d) => d.password === passwords.get(id));
        }
      });
    }
    return buildAuditReport(entries, vault.getSettings());
  };

  api.get('/audit', async (req, res) => {
    res.json(await auditReport(req));
  });

  let breachRun: Promise<unknown> | null = null;
  api.post('/audit/breaches', json, async (req, res) => {
    const key = keyFor(req);
    if (!vault.getSettings().breachCheckEnabled) {
      throw new HttpError(400, 'Breach checking is turned off. Enable it in Settings first.', 'DISABLED');
    }
    if (breachRun) throw new HttpError(429, 'A breach check is already running');
    const only = Array.isArray(req.body?.ids) ? new Set(req.body.ids as string[]) : null;
    const targets = vault
      .listEntries(key)
      .filter((e) => e.type === 'login' && e.password && (!only || only.has(e.id)))
      .map((e) => ({ id: e.id, password: e.password }));
    let results: Map<string, number>;
    try {
      breachRun = checkBreaches(targets, fetchRange);
      results = (await breachRun) as Map<string, number>;
    } catch (err) {
      throw new HttpError(502, `Breach check failed: ${(err as Error).message}`, 'NETWORK');
    } finally {
      breachRun = null;
    }
    const liveKey = keyFor(req, false); // the session may have locked while we were waiting on the network
    const checkedAt = Date.now();
    vault.store.transaction(() => {
      for (const t of targets) {
        if (!vault.store.get('entries', t.id) || vault.store.get('entries', t.id)!.deleted_at) continue; // deleted while the lookup was in flight
        const current = vault.getEntry(liveKey, t.id);
        // Skip entries whose password changed while the lookup was in flight.
        if (current.password === t.password && results.has(t.id)) {
          vault.patchEntryData(liveKey, t.id, { breach: { count: results.get(t.id)!, checkedAt } });
        }
      }
    });
    res.json(await auditReport(req));
  });

  // ------------------------------------------------------ import/export

  api.post('/export', json, async (req, res) => {
    keyFor(req);
    const format = req.body?.format as ExportFormat;
    if (!['encrypted', 'json', 'csv'].includes(format)) throw new HttpError(400, 'Unknown export format');
    const type = vault.credential().type;
    const master = type === 'none' ? '' : requireString(req.body?.masterPassword, 'Master password', 1024);
    if (type !== 'none' && !(await vault.verifyPassword(master))) throw new HttpError(401, 'Incorrect master password', 'BAD_PASSWORD');
    const given = typeof req.body?.exportPassword === 'string' ? req.body.exportPassword.slice(0, 1024) : '';
    if (format === 'encrypted' && !given && type !== 'password') {
      throw new HttpError(400, 'Choose a file password for the backup (at least 10 characters).', 'NEEDS_EXPORT_PASSWORD');
    }
    const exportPassword = format === 'encrypted' ? given || master : undefined;
    // A vault without a master password needs a separate backup password.
    if (typeof exportPassword === 'string' && (exportPassword !== master || type !== 'password')) {
      if (exportPassword.length < MIN_MASTER_LENGTH || exportPassword === master) {
        throw new HttpError(400, `Export password must be at least ${MIN_MASTER_LENGTH} characters`);
      }
    }
    // Which kinds of item to include (all, if not given).
    const raw: unknown = req.body?.types;
    const types = raw === undefined ? ENTRY_TYPES : Array.isArray(raw) ? ENTRY_TYPES.filter((t) => raw.includes(t)) : [];
    if (!types.length) throw new HttpError(400, 'Choose at least one kind of item to export');
    const file = await exportVault(vault, keyFor(req), format, exportPassword, types);
    if (file.content.length > MAX_BACKUP_CHARS) {
      throw new HttpError(413, 'This vault is too large to back up in one file. Turn off website icons in Settings, then export again.');
    }
    res.json(file);
  });

  // One import at a time: an encrypted file's key derivation can take a lot of memory.
  let importing = false;
  api.post('/import', bigJson, async (req, res) => {
    keyFor(req);
    // `data` (base64) for other apps' binary files, `content` for text ones.
    const binary = typeof req.body?.data === 'string' && req.body.data !== '';
    const content = binary ? Buffer.from(req.body.data, 'base64') : requireString(req.body?.content, 'File content', MAX_BACKUP_CHARS);
    const password = typeof req.body?.password === 'string' && req.body.password ? requireString(req.body.password, 'File password', 1024) : undefined;
    if (importing) throw new HttpError(429, 'Another import is still running');
    importing = true;
    try {
      if (vault.store.getMeta('created_at')) backUp(vault.store, true); // so an import can be undone
      // importVault awaits key derivation for encrypted files before it touches the vault key,
      // so hand it a getter that re-validates the session at that point.
      res.json(await importVault(vault, () => keyFor(req, false), content, password));
    } finally {
      importing = false;
    }
  });

  // ------------------------------------------------------------- errors

  api.use((_req, res) => {
    res.status(404).json({ error: 'Not found' });
  });

  return api;
}
