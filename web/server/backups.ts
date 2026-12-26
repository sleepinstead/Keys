import fs from 'node:fs';
import path from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { configDir, inspectDatabase, Store } from './db.ts';
import { HttpError } from './validate.ts';
import type { AutoBackup } from '../shared/types.ts';
import type { Vault } from './vault.ts';

/**
 * Automatic backups: whole copies of the database file, still encrypted with the vault's own
 * password, in this computer's settings folder. Same names and rules as mac/server/src/backups.rs.
 * One a day when something changed, the last KEEP per vault.
 */
export const KEEP = 7;
const DAY_MS = 20 * 60 * 60 * 1000; // a bit under a day, so opening Keys each morning makes one each morning
const NAME = /^Keys-(\d{1,16})-(\d{13})\.sqlite$/;

export const backupsDir = () => path.join(configDir(), 'Backups');

export function listBackups(vaultId?: string | null, dir = backupsDir()): AutoBackup[] {
  let names: string[];
  try {
    names = fs.readdirSync(dir);
  } catch {
    return [];
  }
  return names
    .flatMap((name) => {
      const m = NAME.exec(name);
      if (!m || (vaultId && m[1] !== vaultId)) return [];
      try {
        return [{ name, createdAt: Number(m[2]), size: fs.statSync(path.join(dir, name)).size }];
      } catch {
        return [];
      }
    })
    .sort((a, b) => b.createdAt - a.createdAt);
}

/** Makes a copy if the newest one is a day old and the database changed since (or `force`). Never throws. */
export function backUp(store: Store, force = false, dir = backupsDir()): boolean {
  if (store.file === ':memory:') return false;
  const id = store.getMeta('created_at');
  if (!id || !/^\d{1,16}$/.test(id)) return false;
  const newest = listBackups(id, dir)[0];
  const now = Date.now();
  try {
    if (newest && !force && (now - newest.createdAt < DAY_MS || fs.statSync(store.file).mtimeMs <= newest.createdAt)) return false;
    fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
    const file = path.join(dir, `Keys-${id}-${now}.sqlite`);
    const tmp = `${file}.tmp`;
    fs.rmSync(tmp, { force: true });
    try {
      store.copyTo(tmp);
      fs.chmodSync(tmp, 0o600);
      fs.renameSync(tmp, file);
    } catch (err) {
      fs.rmSync(tmp, { force: true });
      throw err;
    }
    for (const old of listBackups(id, dir).slice(KEEP)) fs.rmSync(path.join(dir, old.name), { force: true });
    return true;
  } catch (err) {
    console.warn('Automatic backup failed:', err instanceof Error ? err.message : 'unknown');
    return false;
  }
}

/** After an erase or a new password: older copies would still open with the old one. */
export function forgetBackups(vaultId: string | null, dir = backupsDir()): void {
  if (!vaultId) return;
  for (const b of listBackups(vaultId, dir)) fs.rmSync(path.join(dir, b.name), { force: true });
}

function backupFile(name: unknown, dir: string): string {
  if (typeof name !== 'string' || !NAME.test(name)) throw new HttpError(400, 'Choose a backup');
  const file = path.join(dir, name);
  try {
    if (inspectDatabase(file).empty) throw new Error('That backup is empty');
  } catch (err) {
    throw new HttpError(409, err instanceof Error ? err.message : 'That backup can’t be used');
  }
  return file;
}

/** Puts a backup's contents back into the open database, replacing everything in it. */
export function restoreInto(store: Store, name: unknown, dir = backupsDir()): void {
  const file = backupFile(name, dir);
  const copy = `${file}.restore`;
  fs.copyFileSync(file, copy); // first: making room for a new backup may drop this one
  try {
    backUp(store, true, dir); // what's there now stays available
    new Store(copy).close(); // brings an older backup up to date
    const db = new DatabaseSync(copy, { readOnly: true });
    try {
      store.replaceWith(db);
    } finally {
      db.close();
    }
  } finally {
    fs.rmSync(copy, { force: true });
  }
}

/** The database file is missing or damaged: put a backup in its place (a damaged file is kept beside it). */
export function restoreFile(target: string, name: unknown, dir = backupsDir()): void {
  const file = backupFile(name, dir);
  try {
    if (fs.existsSync(target)) fs.renameSync(target, `${target}.${Date.now()}.damaged`);
    fs.mkdirSync(path.dirname(target), { recursive: true, mode: 0o700 });
    fs.copyFileSync(file, target, fs.constants.COPYFILE_EXCL);
    fs.chmodSync(target, 0o600);
  } catch {
    throw new HttpError(500, 'Keys couldn’t write the database there. Check the folder and free space');
  }
}

/** On every unlock: the automatic backup, and bringing an unreleased build's database up to date. */
export function tidyOnUnlock(vault: Vault, key: Buffer): void {
  const { unsettled } = vault.store;
  backUp(vault.store, unsettled);
  if (!unsettled) return;
  try {
    vault.settleFormat(key);
  } catch (err) {
    console.warn('Couldn’t update the database:', err instanceof Error ? err.message : 'unknown');
  }
}
