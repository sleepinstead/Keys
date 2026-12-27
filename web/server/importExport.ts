import { decryptJson, deriveKey, DecryptionError, encryptJson, isValidKdf, newKdfParams } from './crypto.ts';
import { cleanFileName, HttpError, sanitizeEntryInput } from './validate.ts';
import { purgedIds } from './db.ts';
import type { Vault } from './vault.ts';
import { CATEGORY_COLORS, ENTRY_TYPES } from '../shared/types.ts';
import { from1pux, fromBitwarden, fromKdbx, fromLastPassNote, isKdbx, placeTotp, usableKey } from './importers.ts';
import { MAX_FILE_BYTES, MAX_FILES } from '../shared/types.ts';
import type { CategoryColor, CustomField, Passkey, EntryInput, EntryType, ExportFormat, ExportResult, ImportResult } from '../shared/types.ts';

// Kept from the app's original name: it is bound into every encrypted export, so changing it
// would make older backups unreadable.
const EXPORT_AAD = 'vaultx:export:v1';

/** Entry shape used in exports: categories by name so files are portable. */
interface PortableEntry {
  id?: string;
  type: EntryType;
  title: string;
  username: string;
  password: string;
  url: string;
  notes: string;
  codes: string;
  category: string | null;
  favorite: boolean;
  icon?: string;
  /** Index into the file's `icons` (version 2 files): many items share one website icon. */
  iconRef?: number;
  customFields: CustomField[];
  totp?: string;
  urls?: string[];
  details?: Record<string, string>;
  passkeys?: Passkey[];
  /** Attached files, base64. */
  files?: { name: string; data: string }[];
  createdAt?: number;
  passwordUpdatedAt?: number;
  history?: { password: string; changedAt: number }[];
}

interface PortableVault {
  categories: string[];
  categoryColors?: Record<string, CategoryColor | null>;
  /** Each distinct icon once (version 2 files); entries point here with `iconRef`. */
  icons?: string[];
  entries: PortableEntry[];
}

/** Backup files written now. Version 1 files (an icon inside every entry) still import. */
const BACKUP_VERSION = 2;

/**
 * A website icon is about 11 KB and several items often share one, so a backup lists each
 * distinct icon once and items refer to it by position.
 */
function shareIcons(data: PortableVault): PortableVault {
  const icons: string[] = [];
  const index = new Map<string, number>();
  const entries = data.entries.map(({ icon, ...e }) => {
    if (!icon) return e;
    let ref = index.get(icon);
    if (ref === undefined) {
      ref = icons.push(icon) - 1;
      index.set(icon, ref);
    }
    return { ...e, iconRef: ref };
  });
  return { ...data, icons, entries };
}

/** The icon an imported entry should get, from either file version. */
function iconOf(raw: PortableEntry, icons: unknown): unknown {
  if (!raw || typeof raw !== 'object') return undefined;
  if (Number.isInteger(raw.iconRef) && Array.isArray(icons)) {
    const icon: unknown = icons[raw.iconRef!];
    return typeof icon === 'string' ? icon : '';
  }
  return raw.icon;
}

function snapshot(vault: Vault, key: Buffer, types: readonly EntryType[] = ENTRY_TYPES, withFiles = true): PortableVault {
  const categories = vault.listCategories(key);
  const names = new Map(categories.map((c) => [c.id, c.name]));
  return {
    categories: categories.map((c) => c.name),
    categoryColors: Object.fromEntries(categories.map((c) => [c.name, c.color])),
    entries: vault.listEntries(key).filter((e) => types.includes(e.type)).map((e) => ({
      id: e.id,
      type: e.type,
      title: e.title,
      username: e.username,
      password: e.password,
      url: e.url,
      notes: e.notes,
      codes: e.codes,
      category: e.categoryId ? (names.get(e.categoryId) ?? null) : null,
      favorite: e.favorite,
      icon: e.icon,
      customFields: e.customFields,
      totp: e.totp,
      urls: e.urls,
      details: e.details,
      passkeys: e.passkeys,
      files: withFiles
        ? e.attachments.flatMap((a) => {
            if (!vault.store.getFile(a.id)) return []; // still syncing from another computer
            return [{ name: a.name, data: vault.readFile(key, e.id, a.id).data.toString('base64') }];
          })
        : [],
      createdAt: e.createdAt,
      passwordUpdatedAt: e.passwordUpdatedAt,
      history: e.history,
    })),
  };
}

// ------------------------------------------------------------------ CSV

/** Stops early on absurd files instead of building millions of strings first. */
const MAX_CSV_ROWS = 100_001;
const MAX_CSV_FIELDS = 200;

export function parseCsv(text: string): string[][] {
  const rows: string[][] = [];
  let row: string[] = [];
  let field = '';
  let quoted = false;
  const src = text.replace(/^﻿/, '');
  for (let i = 0; i < src.length; i++) {
    const c = src[i];
    if (quoted) {
      if (c === '"') {
        if (src[i + 1] === '"') {
          field += '"';
          i++;
        } else quoted = false;
      } else field += c;
    } else if (c === '"' && field === '') quoted = true;
    else if (c === ',') {
      row.push(field);
      field = '';
      if (row.length >= MAX_CSV_FIELDS) throw new HttpError(400, 'This CSV has too many columns');
    } else if (c === '\n' || c === '\r') {
      if (c === '\r' && src[i + 1] === '\n') i++;
      row.push(field);
      rows.push(row);
      row = [];
      field = '';
      if (rows.length > MAX_CSV_ROWS) throw new HttpError(400, 'This CSV has too many rows');
    } else field += c;
  }
  if (quoted) throw new HttpError(400, 'Malformed CSV: unterminated quote');
  if (field !== '' || row.length > 0) {
    row.push(field);
    rows.push(row);
    if (rows.length > MAX_CSV_ROWS) throw new HttpError(400, 'This CSV has too many rows');
  }
  return rows.filter((r) => r.some((v) => v.trim() !== ''));
}

/**
 * Spreadsheets run cells that start with = + - @ (or a tab/return) as formulas, so a saved username
 * like "=WEBSERVICE(...)" could act when the export is opened. Those cells get a leading apostrophe,
 * which spreadsheets hide and Keys strips again on import.
 */
const FORMULA_START = /^[=+\-@\t\r]/;
const OLD_CSV_HEADER = ['type', 'title', 'username', 'password', 'url', 'notes', 'codes', 'category', 'favorite'];
const KEYS_CSV_HEADER = [...OLD_CSV_HEADER, 'totp', 'websites', 'details'];

function csvCell(value: string): string {
  // A value already starting with an apostrophe gets one too, so stripping one on import gives it back exactly.
  const safe = FORMULA_START.test(value) || value.startsWith("'") ? `'${value}` : value;
  return /[",\r\n]/.test(safe) ? `"${safe.replace(/"/g, '""')}"` : safe;
}

export function toCsv(rows: string[][]): string {
  return rows.map((r) => r.map(csvCell).join(',')).join('\r\n') + '\r\n';
}

const COLUMN_ALIASES: Record<keyof Omit<PortableEntry, 'id' | 'icon' | 'iconRef' | 'customFields' | 'passkeys' | 'files' | 'createdAt' | 'passwordUpdatedAt' | 'history'>, string[]> = {
  type: ['type'],
  title: ['title', 'name', 'account', 'site name', 'item name'],
  url: ['url', 'login_uri', 'website', 'uri', 'web site', 'login url', 'site'],
  username: ['username', 'login_username', 'user', 'user name', 'login', 'login name', 'email', 'e-mail'],
  password: ['password', 'login_password', 'pass'],
  notes: ['notes', 'note', 'extra', 'comments', 'comment'],
  codes: ['codes', 'recovery codes'],
  category: ['category', 'folder', 'grouping', 'group'],
  favorite: ['favorite', 'fav', 'favourite'],
  totp: ['totp', 'login_totp', 'otpauth', 'otp', 'one-time password', 'two-factor key'],
  urls: ['websites'],
  details: ['details'],
};

function hostTitle(url: string): string {
  try {
    return new URL(url.includes('://') ? url : `https://${url}`).hostname.replace(/^www\./, '');
  } catch {
    return '';
  }
}

function fromCsv(text: string): PortableEntry[] {
  const rows = parseCsv(text);
  if (rows.length < 2) throw new HttpError(400, 'CSV has no data rows');
  const header = rows[0]!.map((h) => h.trim().toLowerCase());
  // Only Keys' own exports carry the apostrophe guard; other apps' values are taken as they are.
  const ours = [KEYS_CSV_HEADER, OLD_CSV_HEADER].some((h) => h.join(',') === header.join(','));
  const col = (field: keyof typeof COLUMN_ALIASES) => header.findIndex((h) => COLUMN_ALIASES[field].includes(h));
  const idx = Object.fromEntries(Object.keys(COLUMN_ALIASES).map((f) => [f, col(f as keyof typeof COLUMN_ALIASES)]));
  if (idx.password! < 0 && idx.notes! < 0) {
    throw new HttpError(400, 'Unrecognised CSV: expected at least a "password" or "notes" column');
  }
  return rows.slice(1).map((r) => {
    const get = (f: string) => {
      const v = idx[f]! >= 0 ? (r[idx[f]!] ?? '') : '';
      return ours && v.startsWith("'") && (FORMULA_START.test(v.slice(1)) || v.startsWith("''")) ? v.slice(1) : v; // undo the export's guard
    };
    const rawType = get('type').trim();
    const type: EntryType = ENTRY_TYPES.includes(rawType as EntryType)
      ? (rawType as EntryType)
      : rawType === 'note' || (!get('password') && !get('username') && get('notes'))
        ? 'note'
        : 'login';
    const url = get('url');
    if (url === 'http://sn') return { ...fromLastPassNote(get('title'), get('notes')), category: get('category').trim() || null, favorite: get('favorite') === '1' };
    let details: Record<string, string> = {};
    try {
      if (ours && get('details')) details = JSON.parse(get('details')) as Record<string, string>;
    } catch {
      /* edited by hand: left out */
    }
    return {
      type,
      title: get('title').trim() || hostTitle(url) || 'Imported item',
      username: get('username'),
      password: get('password'),
      url,
      notes: get('notes'),
      codes: get('codes'),
      category: get('category').trim() || null,
      favorite: ['1', 'true', 'yes', 'y'].includes(get('favorite').trim().toLowerCase()),
      customFields: [],
      totp: get('totp'),
      urls: ours ? get('urls').split('\n').filter(Boolean) : [],
      details,
    };
  });
}

// --------------------------------------------------------------- export

export async function exportVault(
  vault: Vault,
  key: Buffer,
  format: ExportFormat,
  exportPassword?: string,
  types: readonly EntryType[] = ENTRY_TYPES,
): Promise<ExportResult> {
  const data = snapshot(vault, key, types, format !== 'csv');
  if (!data.entries.length) throw new HttpError(400, 'There are no items of those kinds to export');
  const packed = format === 'csv' ? data : shareIcons(data);
  // A partial export says what's in it: keys-2026-11-18-login-apiKey.csv
  const stamp = new Date().toISOString().slice(0, 10) + (types.length < ENTRY_TYPES.length ? `-${types.join('-')}` : '');
  const createdAt = new Date().toISOString();

  if (format === 'encrypted') {
    if (!exportPassword) throw new HttpError(400, 'An export password is required');
    const kdf = newKdfParams();
    const exportKey = await deriveKey(exportPassword, kdf);
    try {
      const blob = encryptJson(exportKey, packed, EXPORT_AAD);
      const file = { format: 'keys-export', version: BACKUP_VERSION, createdAt, kdf, data: blob.toString('base64') };
      return { filename: `keys-${stamp}.keys.json`, mime: 'application/json', content: JSON.stringify(file, null, 2) };
    } finally {
      exportKey.fill(0);
    }
  }

  if (format === 'json') {
    const file = { format: 'keys-plain', version: BACKUP_VERSION, createdAt, ...packed };
    return { filename: `keys-${stamp}-UNENCRYPTED.json`, mime: 'application/json', content: JSON.stringify(file, null, 2) };
  }

  if (format === 'csv') {
    const header = KEYS_CSV_HEADER;
    const rows = data.entries.map((e) => [
      e.type,
      e.title,
      e.username,
      e.password,
      e.url,
      e.notes,
      e.codes,
      e.category ?? '',
      e.favorite ? '1' : '0',
      e.totp ?? '',
      (e.urls ?? []).join('\n'),
      Object.keys(e.details ?? {}).length ? JSON.stringify(e.details) : '',
    ]);
    return { filename: `keys-${stamp}-UNENCRYPTED.csv`, mime: 'text/csv', content: toCsv([header, ...rows]) };
  }

  throw new HttpError(400, 'Unknown export format');
}

// --------------------------------------------------------------- import

async function parseImport(content: string | Buffer, password?: string): Promise<{ source: string; data: PortableVault; native?: boolean; unsupported?: number }> {
  if (typeof content !== 'string') {
    if (isKdbx(content)) {
      if (!password) throw new HttpError(400, 'This KeePass file is encrypted; enter its password', 'NEEDS_PASSWORD');
      return { source: 'KeePass', data: { categories: [], entries: await fromKdbx(content, password) } };
    }
    if (content.subarray(0, 4).toString('latin1') === 'PK\u0003\u0004') {
      const { entries, unsupported } = from1pux(content);
      return { source: '1Password', data: { categories: [], entries }, unsupported };
    }
    throw new HttpError(400, 'Keys can’t read this kind of file');
  }
  const trimmed = content.trim();
  if (!trimmed) throw new HttpError(400, 'File is empty');
  if (!trimmed.startsWith('{')) {
    return { source: 'CSV', data: { categories: [], entries: fromCsv(content) } };
  }
  let json: Record<string, unknown>;
  try {
    json = JSON.parse(trimmed) as Record<string, unknown>;
  } catch {
    throw new HttpError(400, 'File is not valid JSON or CSV');
  }
  // 'vaultx-*' formats are files exported before the app was renamed to Keys.
  if (json.format === 'keys-export' || json.format === 'vaultx-export') {
    if (!password) throw new HttpError(400, 'This export is encrypted; enter its password', 'NEEDS_PASSWORD');
    if (!isValidKdf(json.kdf)) throw new HttpError(400, 'Export file has invalid key-derivation parameters');
    const key = await deriveKey(password, json.kdf);
    try {
      const data = decryptJson<PortableVault>(key, Buffer.from(String(json.data), 'base64'), EXPORT_AAD);
      return { source: 'Keys encrypted export', data, native: true };
    } catch (err) {
      if (err instanceof DecryptionError) throw new HttpError(400, 'Wrong password for this export', 'BAD_PASSWORD');
      throw err;
    } finally {
      key.fill(0);
    }
  }
  if (json.format === 'keys-plain' || json.format === 'vaultx-plain') {
    return { source: 'Keys JSON', data: json as unknown as PortableVault, native: true };
  }
  if (json.encrypted === true) throw new HttpError(400, 'Encrypted Bitwarden exports are not supported; export as unencrypted JSON');
  if (Array.isArray(json.items)) {
    const entries = fromBitwarden(json);
    return { source: 'Bitwarden JSON', data: { categories: [], entries }, unsupported: json.items.length - entries.length };
  }
  throw new HttpError(400, 'Unrecognised JSON format');
}

function passkeysOf(raw: unknown): Passkey[] {
  if (!Array.isArray(raw)) return [];
  const short = (v: unknown, max = 512) => (typeof v === 'string' ? v.slice(0, max) : '');
  return raw.slice(0, 20).flatMap((p: Partial<Passkey> | null) => {
    if (!p || !short(p.credentialId, 2048) || !short(p.rpId) || typeof p.privateKey !== 'string' || !usableKey(p.privateKey)) return [];
    return [{
      credentialId: short(p.credentialId, 2048), rpId: short(p.rpId), userHandle: short(p.userHandle), userName: short(p.userName), userDisplayName: short(p.userDisplayName),
      privateKey: p.privateKey, createdAt: Number.isFinite(p.createdAt) ? p.createdAt! : Date.now(),
    }];
  });
}

function filesOf(raw: unknown): { name: string; data: Buffer }[] {
  if (!Array.isArray(raw)) return [];
  return raw.slice(0, MAX_FILES).flatMap((f: { name?: unknown; data?: unknown } | null) => {
    if (typeof f?.data !== 'string') return [];
    const data = Buffer.from(f.data, 'base64');
    return data.length <= MAX_FILE_BYTES ? [{ name: cleanFileName(f.name), data }] : [];
  });
}

/** What to call an item that couldn't be imported, so it can be found in the other app. */
function rejectedName(raw: { title?: unknown } | null): string {
  return (typeof raw?.title === 'string' && raw.title.trim().slice(0, 60)) || 'An unnamed item';
}

/** `getKey` is called after parsing (which may await key derivation) so a session that locked meanwhile is caught. */
export async function importVault(
  vault: Vault,
  getKey: () => Buffer,
  content: string | Buffer,
  password?: string,
): Promise<ImportResult> {
  const { source, data, native, unsupported } = await parseImport(content, password);
  const key = getKey();
  if (!Array.isArray(data?.entries)) throw new HttpError(400, 'Import file has no entries');
  if (data.entries.length > 100_000) throw new HttpError(413, 'That file has more than 100,000 items. Split it and import each part.');
  if (Array.isArray(data.categories) && data.categories.length > 1000) throw new HttpError(413, 'That file has more than 1,000 categories');
  if (Array.isArray(data.icons) && data.icons.length > 100_000) throw new HttpError(413, 'That file has more than 100,000 icons');

  const fingerprint = (e: EntryInput, history: PortableEntry['history'] = []) => JSON.stringify([
    e.type, e.title.trim(), e.username.trim(), e.password, e.url.trim(), e.notes, e.codes,
    e.customFields.map(({ label, value, hidden }) => [label, value, hidden]), e.totp, e.urls, e.details,
    ...(native ? [e.categoryId, e.favorite, e.icon, history.map((h) => [h.password, h.changedAt])] : []),
  ]);

  let imported = 0;
  let skipped = 0;
  const rejected: string[] = [];
  let categoriesCreated = 0;

  vault.store.transaction(() => {
    const existing = new Map<string, number>();
    for (const entry of vault.listEntries(key)) {
      const signature = fingerprint(entry, entry.history);
      existing.set(signature, (existing.get(signature) ?? 0) + 1);
    }
    const purged = native ? purgedIds(vault.store.db) : new Set<string>();
    const categoryIds = new Map(vault.listCategories(key).map((c) => [c.name.toLowerCase(), c.id]));
    const categoryFor = (name: string | null | undefined): string | null => {
      if (typeof name !== 'string' || !name.trim()) return null;
      const norm = name.trim().slice(0, 60);
      const cached = categoryIds.get(norm.toLowerCase());
      if (cached) return cached;
      if (categoriesCreated >= 1000) return null;
      const color = data.categoryColors?.[name];
      const category = vault.insertCategory(key, norm, Date.now(), typeof color === 'string' && Object.hasOwn(CATEGORY_COLORS, color) ? color : null);
      categoriesCreated++;
      categoryIds.set(norm.toLowerCase(), category.id);
      return category.id;
    };

    for (const name of Array.isArray(data.categories) ? data.categories : []) categoryFor(name);
    for (const raw of data.entries) {
      let input;
      try {
        placeTotp(raw);
        input = sanitizeEntryInput({ ...raw, icon: iconOf(raw, data.icons), categoryId: null });
      } catch {
        rejected.push(rejectedName(raw));
        continue;
      }
      const id = native && typeof raw.id === 'string' && /^[a-f\d]{8}(?:-[a-f\d]{4}){3}-[a-f\d]{12}$/i.test(raw.id) && !purged.has(raw.id) ? raw.id : undefined;
      if (id && vault.store.get('entries', id)) {
        skipped++;
        continue;
      }
      if (native) input.categoryId = categoryFor(raw.category);
      const history = Array.isArray(raw.history)
        ? raw.history
            .filter((h) => h && typeof h.password === 'string' && Number.isFinite(h.changedAt))
            .slice(0, 20)
            .map((h) => ({ password: h.password.slice(0, 4096), changedAt: h.changedAt }))
        : [];
      const signature = fingerprint(input, history);
      const matches = existing.get(signature) ?? 0;
      if (!id && matches > 0) {
        // Older native backups have no IDs. Match each existing record at most once.
        if (native) existing.set(signature, matches - 1);
        skipped++;
        continue;
      }
      if (!native) input.categoryId = categoryFor(raw.category);
      vault.createEntry(key, input, {
        id,
        createdAt: Number.isFinite(raw.createdAt) ? raw.createdAt : undefined,
        passwordUpdatedAt: Number.isFinite(raw.passwordUpdatedAt) ? raw.passwordUpdatedAt : undefined,
        history,
        passkeys: passkeysOf(raw.passkeys),
        files: filesOf(raw.files),
      });
      if (!native) existing.set(signature, 1);
      imported++;
    }
  });

  return { imported, skipped, categoriesCreated, source, ...(unsupported ? { unsupported } : {}), ...(rejected.length ? { rejected } : {}) };
}
