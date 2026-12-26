import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { APP_ID, configDir, entryRevision, purgedIds } from './db.ts';
import { decrypt, decryptJson, KeyWipedError } from './crypto.ts';
import { categoryAad, entryAad, Vault } from './vault.ts';
import type { FileRow, Row, Store, Table } from './db.ts';
import type { OtherDevice, SyncConflict } from '../shared/types.ts';

/**
 * Using one database file from several computers through a synced folder (Google Drive,
 * iCloud Drive, Dropbox, OneDrive).
 *
 * Presence: each computer with Keys open keeps a tiny marker file next to the database
 * (".Keys.sqlite.open-<device>.json": a name and a timestamp, nothing secret), refreshed every
 * minute and removed on exit, so the others can say "Also open on Windows PC".
 *
 * Conflict copies: when two computers save before the sync app catches up, it keeps both, e.g.
 * "Keys (1).sqlite" or "Keys (Armaan's conflicted copy).sqlite". Rows are encrypted with the
 * same vault key on every device, so a copy of the same vault can be merged row by row without
 * decrypting anything: for each item, the most recent version wins.
 */

const BEAT_MS = 60_000;
const STALE_MS = 4 * 60_000;

interface Marker {
  device: string;
  name: string;
  platform: string;
  at: number;
}

/** This computer's id, kept in the (unsynced) config folder so it's stable across restarts. */
function deviceId(): string {
  const file = path.join(configDir(), 'device.json');
  try {
    const { id } = JSON.parse(fs.readFileSync(file, 'utf8')) as { id?: unknown };
    if (typeof id === 'string' && /^[a-f0-9]{16}$/.test(id)) return id;
  } catch {
    /* first run */
  }
  const id = crypto.randomBytes(8).toString('hex');
  try {
    fs.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
    fs.writeFileSync(file, JSON.stringify({ id }), { mode: 0o600 });
  } catch {
    /* not writable: a fresh id each run is still fine */
  }
  return id;
}

const PLATFORMS: Record<string, string> = { darwin: 'Mac', win32: 'Windows', linux: 'Linux' };

/** A friendly name for this computer, e.g. "Armaans-MacBook-Air" → "Armaans MacBook Air". */
function deviceName(): string {
  const host = os.hostname().replace(/\.local$/i, '').replace(/[-_]+/g, ' ').trim();
  return (host || PLATFORMS[process.platform] || 'Computer').slice(0, 60);
}

const markerPrefix = (dbFile: string) => `.${path.basename(dbFile)}.open-`;

export class Presence {
  private readonly id = deviceId();
  private readonly name = deviceName();
  private timer: NodeJS.Timeout | null = null;
  private marked: string | null = null;

  private readonly file: () => string | null;

  /** `file()` is the database in use right now; nothing is written for the built-in location or in tests. */
  constructor(file: () => string | null) {
    this.file = file;
  }

  start(): void {
    this.beat();
    this.timer = setInterval(() => this.beat(), BEAT_MS);
    this.timer.unref();
  }

  stop(): void {
    if (this.timer) clearInterval(this.timer);
    this.timer = null;
    this.clear();
  }

  private markerFor(dbFile: string): string {
    return path.join(path.dirname(dbFile), `${markerPrefix(dbFile)}${this.id}.json`);
  }

  private clear(): void {
    if (!this.marked) return;
    try {
      fs.rmSync(this.marked, { force: true });
    } catch {
      /* folder offline */
    }
    this.marked = null;
  }

  /** Writes (or moves, after a file switch) this computer's marker. */
  beat(): void {
    const dbFile = this.file();
    const target = dbFile ? this.markerFor(dbFile) : null;
    if (this.marked && this.marked !== target) this.clear();
    if (!target) return;
    const marker: Marker = { device: this.id, name: this.name, platform: PLATFORMS[process.platform] ?? process.platform, at: Date.now() };
    try {
      // Written beside it and renamed over it: a planted symlink with the marker's name is
      // replaced, never followed (which would overwrite whatever file it points to).
      const tmp = `${target}.${process.pid}.tmp`;
      fs.writeFileSync(tmp, JSON.stringify(marker), { flag: 'wx' });
      fs.renameSync(tmp, target);
      this.marked = target;
    } catch {
      /* folder offline or read-only: just don't announce */
    }
  }

  /** Other computers that have this database open (seen in the last few minutes). */
  others(): OtherDevice[] {
    const dbFile = this.file();
    if (!dbFile) return [];
    const dir = path.dirname(dbFile);
    const prefix = markerPrefix(dbFile);
    let names: string[];
    try {
      names = fs.readdirSync(dir).filter((n) => n.startsWith(prefix) && n.endsWith('.json'));
    } catch {
      return [];
    }
    const now = Date.now();
    const out: OtherDevice[] = [];
    for (const n of names) {
      try {
        const m = JSON.parse(fs.readFileSync(path.join(dir, n), 'utf8')) as Partial<Marker>;
        if (m.device === this.id || typeof m.at !== 'number' || typeof m.name !== 'string') continue;
        if (now - m.at > STALE_MS) continue;
        out.push({ name: m.name.slice(0, 60), platform: String(m.platform ?? '').slice(0, 20), lastSeenAt: m.at });
      } catch {
        /* half-synced marker */
      }
    }
    return out.sort((a, b) => b.lastSeenAt - a.lastSeenAt);
  }
}

// ---------------------------------------------------------------- conflict copies

/** The vault a database belongs to: set once at setup, the same in every copy of it. */
function metaOf(db: DatabaseSync, key: string): string | null {
  const row = db.prepare('SELECT value FROM meta WHERE key = ?').get(key) as { value: string } | undefined;
  return row?.value ?? null;
}

/**
 * Copies of this database the sync app left beside it: same folder, name starting with this
 * file's name, a Keys database of the same vault. Anything else is ignored.
 */
export function findConflicts(store: Store): SyncConflict[] {
  if (store.file === ':memory:') return [];
  const dir = path.dirname(store.file);
  const base = path.basename(store.file);
  const ext = path.extname(base); // .sqlite, .db, .sqlite3, or whatever the file is called
  const stem = base.slice(0, base.length - ext.length);
  const ours = metaOf(store.db, 'created_at');
  if (!ours) return [];
  let names: string[];
  try {
    names = fs.readdirSync(dir);
  } catch {
    return [];
  }
  const out: SyncConflict[] = [];
  for (const name of names) {
    if (name === base || !name.startsWith(stem) || path.extname(name).toLowerCase() !== ext.toLowerCase() || name.startsWith('.')) continue;
    const file = path.join(dir, name);
    try {
      const st = fs.statSync(file);
      if (!st.isFile() || st.size === 0) continue;
      const db = new DatabaseSync(file, { readOnly: true });
      try {
        const appId = (db.prepare('PRAGMA application_id').get() as { application_id: number }).application_id;
        if (appId !== APP_ID || metaOf(db, 'created_at') !== ours) continue;
        const { rows, deletions } = diff(store, db);
        const changes = rows.length + deletions.length;
        if (changes === 0) continue; // nothing new in it: not worth asking about
        out.push({ path: file, name, modifiedAt: st.mtimeMs, changes });
      } finally {
        db.close();
      }
    } catch {
      /* not a database, or still syncing */
    }
  }
  return out.sort((a, b) => b.modifiedAt - a.modifiedAt);
}

type ChangeRow = Omit<Row, 'blob'>;

/** Only read metadata while polling. Older conflict copies may predate trash or revisions. */
function changeRows(db: DatabaseSync, table: Table): ChangeRow[] {
  if (table === 'categories') return db.prepare('SELECT id, created_at, updated_at FROM categories').all() as unknown as ChangeRow[];
  const columns = new Set(db.prepare('PRAGMA table_info(entries)').all().map((c) => c.name));
  const deleted = columns.has('deleted_at') ? 'deleted_at' : 'NULL AS deleted_at';
  const revision = columns.has('revision') ? 'revision' : 'NULL AS revision';
  return db.prepare(`SELECT id, created_at, updated_at, ${deleted}, ${revision} FROM entries`).all() as unknown as ChangeRow[];
}

function diff(store: Store, other: DatabaseSync) {
  const rows: { table: Table; row: ChangeRow }[] = [];
  const purged = purgedIds(store.db);
  const wrapped = metaOf(store.db, 'wrapped_key');
  // A copy from before a credential change uses a different key. Never apply its deletions.
  const incoming = wrapped && metaOf(other, 'wrapped_key') === wrapped ? purgedIds(other) : new Set<string>();
  const deletions = [...incoming].filter((id) => !purged.has(id));
  const latest = Date.now() + 10 * 60_000;
  for (const table of ['categories', 'entries'] as Table[]) {
    const ours = new Map(changeRows(store.db, table).map((r) => [r.id, r]));
    for (const row of changeRows(other, table)) {
      const mine = ours.get(row.id);
      if (purged.has(row.id) || incoming.has(row.id)) continue;
      if (entryRevision(row) <= latest && (!mine || entryRevision(row) > entryRevision(mine))) rows.push({ table, row });
    }
  }
  return { rows, deletions };
}

/** Brings over the files of an item taken from the other copy, and drops ones it no longer has. */
function copyFiles(store: Store, other: DatabaseSync, key: Buffer, entryId: string): void {
  const wanted = new Set((decryptJson<{ attachments?: { id: string }[] }>(key, store.get('entries', entryId)!.blob, entryAad(entryId)).attachments ?? []).map((a) => a.id));
  const have = new Set(store.fileIds(entryId));
  for (const id of have) if (!wanted.has(id)) store.deleteFile(id);
  if (!other.prepare("SELECT 1 FROM sqlite_master WHERE name = 'files'").get()) return;
  for (const row of other.prepare('SELECT id, entry_id, blob, created_at FROM files WHERE entry_id = ?').all(entryId) as unknown as FileRow[]) {
    if (wanted.has(row.id) && !have.has(row.id)) store.putFile(row);
  }
}

/**
 * Merges the copy and archives it without replacing any previous archive.
 */
export function mergeConflict(store: Store, file: string, key: Buffer): { merged: number; skipped: number } {
  const known = findConflicts(store).find((c) => c.path === file);
  if (!known) throw new Error('That copy is no longer there, or has nothing new');
  const original = fs.statSync(file);
  const stillOriginal = () => {
    const current = fs.statSync(file);
    return current.dev === original.dev && current.ino === original.ino && current.size === original.size && current.mtimeMs === original.mtimeMs;
  };
  const db = new DatabaseSync(file, { readOnly: true });
  let merged = 0;
  let skipped = 0;
  try {
    db.exec('BEGIN');
    store.transaction(() => {
      if (key.every((byte) => byte === 0)) throw new KeyWipedError();
      const appId = (db.prepare('PRAGMA application_id').get() as { application_id: number }).application_id;
      if (appId !== APP_ID || metaOf(db, 'created_at') !== metaOf(store.db, 'created_at')) {
        throw new Error('That copy no longer belongs to this vault');
      }
      const { rows, deletions } = diff(store, db);
      for (const { table, row } of rows) {
        const data = db.prepare(`SELECT blob FROM ${table} WHERE id = ?`).get(row.id) as { blob: Uint8Array };
        try {
          decrypt(key, data.blob, table === 'entries' ? entryAad(row.id) : categoryAad(row.id)).fill(0);
        } catch {
          skipped++;
          continue;
        }
        store.putRaw(table, { ...row, blob: data.blob });
        if (table === 'entries') copyFiles(store, db, key, row.id);
        merged++;
      }
      if (deletions.length) {
        const folders = new Set<string>();
        for (const id of deletions) {
          store.delete('entries', id);
          for (const file of store.fileIds(id)) store.deleteFile(file);
          if (store.delete('categories', id)) folders.add(id);
        }
        if (folders.size) {
          const vault = new Vault(store);
          for (const entry of vault.listEntries(key)) {
            if (entry.categoryId && folders.has(entry.categoryId)) vault.patchEntryData(key, entry.id, { categoryId: null }, undefined, true);
          }
        }
        store.rememberPurged(deletions);
        merged += deletions.length;
      }
      new Vault(store).sealFiles(key);
    });
  } finally {
    db.close();
  }
  // Publish a separate archive before removing the input. Exclusive copy also works on drives
  // without hard links, and leaves the original in place if the archive can't be saved.
  try {
    if (!stillOriginal()) return { merged, skipped };
    const suffix = skipped ? 'needs-review' : 'merged';
    const archive = `${file}.${crypto.randomUUID()}.${suffix}`;
    fs.copyFileSync(file, archive, fs.constants.COPYFILE_EXCL);
    if (stillOriginal()) fs.unlinkSync(file);
  } catch {
    /* original kept */
  }
  return { merged, skipped };
}
