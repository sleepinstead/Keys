import crypto from 'node:crypto';
import { Store } from './db.ts';
import type { Row } from './db.ts';
import {
  decrypt,
  decryptJson,
  DecryptionError,
  deriveKey,
  encrypt,
  encryptJson,
  KEY_BYTES,
  isValidKdf,
  newKdfParams,
  randomId,
} from './crypto.ts';
import { HttpError, sanitizeSettings } from './validate.ts';
import { DEFAULT_SETTINGS, isShortCredential } from '../shared/types.ts';
import type { Category, CategoryColor, Credential, Entry, EntryData, EntryInput, EntrySummary, Settings, TrashedEntry } from '../shared/types.ts';

// These labels keep the app's original name on purpose: they are authenticated into every
// ciphertext already on disk, so renaming them would make existing vaults undecryptable.
const DEK_AAD = 'vaultx:dek:v1';
const PIN_AAD = 'vaultx:pin:v1';
export const entryAad = (id: string) => `vaultx:entry:${id}`;
export const categoryAad = (id: string) => `vaultx:category:${id}`;

const HISTORY_LIMIT = 20;

/** What the list shows: no password, notes or history. */
const summary = (e: Entry): EntrySummary => ({
  id: e.id,
  type: e.type,
  title: e.title,
  username: e.username,
  url: e.url,
  categoryId: e.categoryId,
  favorite: e.favorite,
  icon: e.icon,
  hasPassword: e.password.length > 0,
  createdAt: e.createdAt,
  updatedAt: e.updatedAt,
});
const FREE_ATTEMPTS = 5;
const MAX_LOCKOUT_MS = 15 * 60 * 1000;
export const MIN_MASTER_LENGTH = 10;

const DEFAULT_CATEGORIES = ['Personal', 'Work', 'Finance', 'Social', 'Development'];

export interface EntryExtras {
  createdAt?: number;
  passwordUpdatedAt?: number;
  history?: EntryData['history'];
}

/**
 * Owns the key hierarchy and encrypted records.
 *
 *   master password --Argon2id--> KEK --AES-GCM unwrap--> DEK (random 256-bit vault key)
 *   DEK --AES-GCM--> every entry and category, each bound to its row id via AAD.
 *
 * A vault without a credential uses an empty secret. Anyone with the database can derive its KEK.
 * Changing the unlock method replaces the DEK and re-encrypts everything under it.
 */
export class Vault {
  private readonly source: Store | { readonly store: Store };
  private unlocking = false;

  /** Takes a fixed Store, or something whose `store` can change (the user's chosen file). */
  constructor(source: Store | { readonly store: Store }) {
    this.source = source;
  }

  get store(): Store {
    return this.source instanceof Store ? this.source : this.source.store;
  }

  // ---------------------------------------------------------------- keys

  isInitialized(): boolean {
    return this.store.getMeta('wrapped_key') !== null;
  }

  /** Older "passphrase" and "pattern" vaults still open with the password field. */
  credential(): Credential {
    const raw = this.store.getMeta('credential');
    const stored = raw ? (JSON.parse(raw) as { type?: string; length?: number }) : null;
    if (stored?.type === 'none') return { type: 'none' };
    return stored?.type === 'pin' && (stored.length === 4 || stored.length === 6) ? { type: 'pin', length: stored.length } : { type: 'password' };
  }

  async setup(password: string, credential: Credential = { type: 'password' }): Promise<Buffer> {
    if (this.isInitialized()) throw new HttpError(409, 'Setup is already done');
    const store = this.store; // the file this setup is for, even if another is connected meanwhile
    const dek = crypto.randomBytes(KEY_BYTES);
    const kdf = newKdfParams(isShortCredential(credential) ? 'pin' : 'password');
    const kek = await deriveKey(password, kdf);
    try {
      const wrapped = encrypt(kek, dek, DEK_AAD);
      const now = Date.now();
      if (this.store !== store) throw new HttpError(409, 'The database changed during setup. Start again.');
      this.store.transaction(() => {
        // Checked again here: a second setup may have finished during key derivation.
        if (this.isInitialized()) throw new HttpError(409, 'Setup is already done');
        this.store.setMeta('kdf', JSON.stringify(kdf));
        this.store.setMeta('wrapped_key', wrapped.toString('base64'));
        this.store.setMeta('credential', JSON.stringify(credential));
        this.store.setMeta('settings', JSON.stringify(DEFAULT_SETTINGS));
        this.store.setMeta('created_at', String(now));
        DEFAULT_CATEGORIES.forEach((name, i) => this.insertCategory(dek, name, now + i));
      });
      return dek;
    } finally {
      kek.fill(0);
    }
  }

  lockoutUntil(): number | null {
    const until = Number(this.store.getMeta('lockout_until') ?? 0);
    return until > Date.now() ? until : null;
  }

  /** Verify the master password and return the vault key. Applies exponential backoff. */
  async unlock(password: string): Promise<Buffer> {
    if (!this.isInitialized()) throw new HttpError(409, 'Setup isn’t finished yet');
    return this.oneGuessAtATime(async () => {
      const dek = await this.unwrap(password);
      if (!dek) {
        const type = this.credential().type;
        if (type === 'none') throw new HttpError(400, 'This database could not be opened');
        this.recordFailure();
        const what = type === 'pin' ? 'PIN' : 'master password';
        throw new HttpError(401, `Incorrect ${what}`, 'BAD_PASSWORD');
      }
      this.clearFailures();
      return dek;
    });
  }

  /** Every password check goes through here, or a burst of parallel guesses would all pass the lockout check. */
  private async oneGuessAtATime<T>(check: () => Promise<T>): Promise<T> {
    if (this.lockoutUntil()) throw new HttpError(429, 'Too many failed attempts. Try again later.', 'LOCKED_OUT');
    if (this.unlocking) throw new HttpError(429, 'An unlock is already in progress');
    this.unlocking = true;
    try {
      return await check();
    } finally {
      this.unlocking = false;
    }
  }

  private async unwrap(password: string): Promise<Buffer | null> {
    const store = this.store;
    const kdf: unknown = JSON.parse(store.getMeta('kdf')!);
    if (!isValidKdf(kdf)) throw new HttpError(400, 'This database has invalid key settings');
    const wrapped = store.getMeta('wrapped_key');
    if (wrapped === null) throw new HttpError(409, 'Setup isn’t finished yet');
    const kek = await deriveKey(password, kdf);
    try {
      this.assertSameVault(store, wrapped);
      return decrypt(kek, Buffer.from(wrapped, 'base64'), DEK_AAD);
    } catch (err) {
      if (err instanceof DecryptionError) return null;
      throw err;
    } finally {
      kek.fill(0);
    }
  }

  private assertSameVault(store: Store, wrapped: string | null): void {
    if (this.store !== store || store.getMeta('wrapped_key') !== wrapped) {
      throw new HttpError(409, 'The database changed meanwhile. Try again.');
    }
  }

  /** Only written when there's something to clear: an unlock shouldn't touch a shared file for nothing. */
  private clearFailures(): void {
    if (this.store.getMeta('failed_attempts') !== '0' && this.store.getMeta('failed_attempts') !== null) this.store.setMeta('failed_attempts', '0');
    if (this.store.getMeta('lockout_until') !== '0' && this.store.getMeta('lockout_until') !== null) this.store.setMeta('lockout_until', '0');
  }

  private recordFailure(): void {
    const attempts = Number(this.store.getMeta('failed_attempts') ?? 0) + 1;
    this.store.setMeta('failed_attempts', String(attempts));
    if (attempts >= FREE_ATTEMPTS) {
      const delay = Math.min(MAX_LOCKOUT_MS, 5000 * 2 ** (attempts - FREE_ATTEMPTS));
      this.store.setMeta('lockout_until', String(Date.now() + delay));
    }
  }

  /** Confirms the master password without touching lockout state beyond a failure count. */
  async verifyPassword(password: string): Promise<boolean> {
    return this.oneGuessAtATime(async () => {
      const dek = await this.unwrap(password);
      if (!dek) {
        this.recordFailure();
        return false;
      }
      dek.fill(0);
      this.clearFailures();
      return true;
    });
  }

  /**
   * Changes the unlock method and sets a new vault key. Every entry, category and the quick-unlock PIN
   * is re-encrypted under the new key in one transaction, so an old copy of the file plus the old
   * password can't open anything written afterwards. Returns the new key (the caller owns it).
   */
  async changePassword(current: string, next: string, credential: Credential = { type: 'password' }): Promise<Buffer> {
    const store = this.store;
    const previousWrapped = store.getMeta('wrapped_key');
    return this.oneGuessAtATime(async () => {
      const oldDek = await this.unwrap(current);
      if (!oldDek) {
        const type = this.credential().type;
        if (type === 'none') throw new HttpError(400, 'This database could not be opened');
        this.recordFailure();
        throw new HttpError(401, `Current ${type === 'pin' ? 'PIN' : 'master password'} is incorrect`, 'BAD_PASSWORD');
      }
      const kdf = newKdfParams(isShortCredential(credential) ? 'pin' : 'password');
      const dek = crypto.randomBytes(KEY_BYTES);
      let kek: Buffer | null = null;
      try {
        kek = await deriveKey(next, kdf);
        const wrapped = encrypt(kek, dek, DEK_AAD);
        this.assertSameVault(store, previousWrapped);
        store.transaction(() => {
          this.assertSameVault(store, previousWrapped);
          // Re-read inside the transaction: nothing written meanwhile is left under the old key.
          for (const table of ['entries', 'categories'] as const) {
            const aad = table === 'entries' ? entryAad : categoryAad;
            for (const row of store.all(table)) {
              let plain: Buffer;
              try {
                plain = decrypt(oldDek, row.blob, aad(row.id));
              } catch (err) {
                if (!(err instanceof DecryptionError)) throw err;
                continue; // already unreadable (a damaged row); left exactly as it was
              }
              try {
                store.update(table, row.id, encrypt(dek, plain, aad(row.id)), row.updated_at);
              } finally {
                plain.fill(0);
              }
            }
          }
          const pin = credential.type === 'password' ? this.readPin(oldDek) : null;
          if (pin) this.savePin(dek, pin);
          else store.deleteMeta('pin');
          store.setMeta('kdf', JSON.stringify(kdf));
          store.setMeta('wrapped_key', wrapped.toString('base64'));
          store.setMeta('credential', JSON.stringify(credential));
          this.clearFailures();
        });
        return dek;
      } catch (err) {
        dek.fill(0);
        throw err;
      } finally {
        kek?.fill(0);
        oldDek.fill(0);
      }
    });
  }

  // ----------------------------------------------------------------- PIN

  /** Length of the quick-unlock PIN, if one is set. */
  pinLength(): number | null {
    const raw = this.store.getMeta('pin');
    return raw ? (JSON.parse(raw) as { length: number }).length : null;
  }

  /** The PIN is stored only encrypted under the vault key, so the database alone never reveals it. */
  savePin(key: Buffer, pin: string): void {
    const blob = encryptJson(key, { pin }, PIN_AAD).toString('base64');
    this.store.setMeta('pin', JSON.stringify({ length: pin.length, blob }));
  }

  readPin(key: Buffer): string | null {
    const raw = this.store.getMeta('pin');
    if (!raw) return null;
    try {
      const { blob } = JSON.parse(raw) as { blob: string };
      return decryptJson<{ pin: string }>(key, Buffer.from(blob, 'base64'), PIN_AAD).pin;
    } catch (err) {
      if (err instanceof DecryptionError) return null;
      throw err;
    }
  }

  removePin(): void {
    this.store.deleteMeta('pin');
  }

  // ------------------------------------------------------------ settings

  getSettings(): Settings {
    const raw = this.store.getMeta('settings');
    return sanitizeSettings(raw ? JSON.parse(raw) : {}, DEFAULT_SETTINGS);
  }

  updateSettings(patch: unknown): Settings {
    const next = sanitizeSettings(patch, this.getSettings());
    this.store.setMeta('settings', JSON.stringify(next));
    return next;
  }

  // ------------------------------------------------------------- entries

  private readEntry(key: Buffer, row: Row): Entry {
    const data = decryptJson<EntryData>(key, row.blob, entryAad(row.id));
    // Items saved before icons existed have no icon field.
    return { ...data, icon: data.icon ?? '', id: row.id, createdAt: row.created_at, updatedAt: row.updated_at };
  }

  /** Live items only: anything in Recently deleted is left out everywhere except the bin itself. */
  listEntries(key: Buffer): Entry[] {
    return this.readable(key, this.store.all('entries').filter((row) => !row.deleted_at));
  }

  /**
   * Rows that decrypt. A damaged one (a bad sync, a tampered file) is left out and logged instead
   * of making the whole vault unreadable; it stays in the file untouched.
   */
  private readable(key: Buffer, rows: Row[]): Entry[] {
    const out: Entry[] = [];
    for (const row of rows) {
      try {
        out.push(this.readEntry(key, row));
      } catch (err) {
        if (!(err instanceof DecryptionError)) throw err;
        console.warn(`Skipping an item that can't be decrypted (${row.id})`);
      }
    }
    return out;
  }

  listSummaries(key: Buffer): EntrySummary[] {
    return this.listEntries(key).map((e) => summary(e));
  }

  listTrash(key: Buffer): TrashedEntry[] {
    const rows = this.store.all('entries').filter((row) => row.deleted_at);
    const deletedAt = new Map(rows.map((r) => [r.id, r.deleted_at!]));
    return this.readable(key, rows)
      .map((e) => ({ ...summary(e), deletedAt: deletedAt.get(e.id)! }))
      .sort((a, b) => b.deletedAt - a.deletedAt);
  }

  /** Puts items back. One whose category was deleted meanwhile comes back uncategorised. */
  restoreEntries(key: Buffer, ids: string[]): void {
    this.store.transaction(() => {
      for (const id of ids) {
        const row = this.store.get('entries', id);
        if (!row?.deleted_at) throw new HttpError(404, 'That item isn’t in Recently deleted');
        this.store.setDeleted(id, null);
        const { categoryId } = this.readEntry(key, row);
        if (categoryId && !this.store.get('categories', categoryId)) this.patchEntryData(key, id, { categoryId: null });
      }
    });
  }

  /** Deletes items for good. Only items already in Recently deleted can be purged. */
  purgeEntries(ids: string[]): void {
    this.store.transaction(() => {
      for (const id of ids) {
        if (!this.store.get('entries', id)?.deleted_at) throw new HttpError(404, 'That item isn’t in Recently deleted');
        this.store.delete('entries', id);
      }
      this.rememberPurged(ids);
    });
  }

  /** Ids removed for good, so merging an older copy of the file can't bring them back. Same meta key as the desktop app. */
  purgedIds(): Set<string> {
    try {
      const list: unknown = JSON.parse(this.store.getMeta('purged') ?? '[]');
      return new Set(Array.isArray(list) ? list.filter((x): x is string => typeof x === 'string') : []);
    } catch {
      return new Set();
    }
  }

  private rememberPurged(ids: string[]): void {
    const list = [...this.purgedIds(), ...ids].slice(-50_000);
    this.store.setMeta('purged', JSON.stringify(list));
  }

  getEntry(key: Buffer, id: string): Entry {
    const row = this.store.get('entries', id);
    if (!row || row.deleted_at) throw new HttpError(404, 'Entry not found');
    return this.readEntry(key, row);
  }

  private checkCategory(categoryId: string | null): string | null {
    if (categoryId === null) return null;
    return this.store.get('categories', categoryId) ? categoryId : null;
  }

  createEntry(key: Buffer, input: EntryInput, extras: EntryExtras = {}): Entry {
    const id = randomId();
    const now = Date.now();
    const data: EntryData = {
      ...input,
      categoryId: this.checkCategory(input.categoryId),
      passwordUpdatedAt: extras.passwordUpdatedAt ?? now,
      history: (extras.history ?? []).slice(0, HISTORY_LIMIT),
      breach: null,
    };
    const createdAt = extras.createdAt ?? now;
    this.store.insert('entries', {
      id,
      blob: encryptJson(key, data, entryAad(id)),
      created_at: createdAt,
      updated_at: now,
    });
    return { ...data, id, createdAt, updatedAt: now };
  }

  updateEntry(key: Buffer, id: string, input: EntryInput): Entry {
    const existing = this.getEntry(key, id);
    const now = Date.now();
    const passwordChanged = existing.password !== input.password;
    const history =
      passwordChanged && existing.password
        ? [{ password: existing.password, changedAt: now }, ...existing.history].slice(0, HISTORY_LIMIT)
        : existing.history;
    const data: EntryData = {
      ...input,
      categoryId: this.checkCategory(input.categoryId),
      passwordUpdatedAt: passwordChanged ? now : existing.passwordUpdatedAt,
      history,
      breach: passwordChanged ? null : existing.breach,
      // Kept: its key says whether it still applies, so a stale one is simply re-rated.
      ...(existing.strength ? { strength: existing.strength } : {}),
    };
    // Starring or filing an item isn't editing it: "Last edited" and the Recent order stay put.
    const strip = ({ favorite: _f, categoryId: _c, ...rest }: EntryData) => JSON.stringify(rest);
    const { id: _id, createdAt: _cr, updatedAt: _up, ...before } = existing;
    const updatedAt = strip(before) === strip(data) ? existing.updatedAt : now;
    this.store.update('entries', id, encryptJson(key, data, entryAad(id)), updatedAt);
    return { ...data, id, createdAt: existing.createdAt, updatedAt };
  }

  /** Internal update that doesn't count as a user edit (e.g. caching breach results). */
  patchEntryData(key: Buffer, id: string, patch: Partial<EntryData>, onlyIf?: (current: EntryData) => boolean): void {
    const row = this.store.get('entries', id);
    if (!row) return;
    const { id: _id, createdAt: _c, updatedAt: _u, ...data } = this.readEntry(key, row);
    if (onlyIf && !onlyIf(data)) return;
    this.store.update('entries', id, encryptJson(key, { ...data, ...patch }, entryAad(id)), row.updated_at);
  }

  clearHistory(key: Buffer, id: string): Entry {
    this.getEntry(key, id);
    this.patchEntryData(key, id, { history: [] });
    return this.getEntry(key, id);
  }

  /** Moves an item to Recently deleted. */
  deleteEntry(id: string): void {
    const row = this.store.get('entries', id);
    if (!row || row.deleted_at) throw new HttpError(404, 'Entry not found');
    this.store.setDeleted(id, Date.now());
  }

  // ---------------------------------------------------------- categories

  private insertCategory(key: Buffer, name: string, createdAt = Date.now()): Category {
    const id = randomId();
    this.store.insert('categories', {
      id,
      blob: encryptJson(key, { name, color: null }, categoryAad(id)),
      created_at: createdAt,
      updated_at: createdAt,
    });
    return { id, name, color: null, createdAt };
  }

  listCategories(key: Buffer): Category[] {
    return this.store.all('categories').flatMap((row) => {
      try {
        const data = decryptJson<{ name: string; color?: CategoryColor | null }>(key, row.blob, categoryAad(row.id));
        return [{ id: row.id, name: data.name, color: data.color ?? null, createdAt: row.created_at }];
      } catch (err) {
        if (!(err instanceof DecryptionError)) throw err;
        console.warn(`Skipping a category that can't be decrypted (${row.id})`);
        return [];
      }
    });
  }

  createCategory(key: Buffer, name: string): Category {
    const existing = this.listCategories(key).find((c) => c.name.toLowerCase() === name.toLowerCase());
    if (existing) throw new HttpError(409, 'A category with that name already exists');
    return this.insertCategory(key, name);
  }

  findOrCreateCategory(key: Buffer, name: string): { category: Category; created: boolean } {
    const existing = this.listCategories(key).find((c) => c.name.toLowerCase() === name.toLowerCase());
    if (existing) return { category: existing, created: false };
    return { category: this.insertCategory(key, name), created: true };
  }

  /** Renames and/or recolours a category; fields left undefined keep their value. */
  updateCategory(key: Buffer, id: string, patch: { name?: string; color?: CategoryColor | null }): Category {
    const current = this.listCategories(key).find((c) => c.id === id);
    if (!current) throw new HttpError(404, 'Category not found');
    const name = patch.name ?? current.name;
    const color = patch.color === undefined ? current.color : patch.color;
    const clash = this.listCategories(key).find((c) => c.id !== id && c.name.toLowerCase() === name.toLowerCase());
    if (clash) throw new HttpError(409, 'A category with that name already exists');
    this.store.update('categories', id, encryptJson(key, { name, color }, categoryAad(id)), Date.now());
    return { id, name, color, createdAt: current.createdAt };
  }

  /** Deletes a category; its entries become uncategorised. */
  deleteCategory(key: Buffer, id: string): void {
    this.store.transaction(() => {
      if (!this.store.delete('categories', id)) throw new HttpError(404, 'Category not found');
      this.rememberPurged([id]);
      for (const entry of this.listEntries(key)) {
        if (entry.categoryId === id) this.patchEntryData(key, entry.id, { categoryId: null });
      }
    });
  }
}
