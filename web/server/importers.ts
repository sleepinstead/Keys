import crypto from 'node:crypto';
import zlib from 'node:zlib';
import * as kdbx from 'kdbxweb';
import { HttpError } from './validate.ts';
import { tidyExpiry } from '../shared/details.ts';
import { parseTotp } from '../shared/totp.ts';
import type { EntryType, Passkey } from '../shared/types.ts';

/**
 * Other password managers' own files, turned into Keys' portable items (see PortableEntry).
 * Same rules as mac/server/src/importers.rs: change both together.
 */
export interface Foreign {
  type: EntryType;
  title: string;
  username: string;
  password: string;
  url: string;
  urls: string[];
  notes: string;
  codes: string;
  totp: string;
  details: Record<string, string>;
  category: string | null;
  favorite: boolean;
  customFields: { id: string; label: string; value: string; hidden: boolean }[];
  passkeys: Passkey[];
  files: { name: string; data: string }[];
  createdAt?: number;
  history?: { password: string; changedAt: number }[];
}

type Obj = Record<string, unknown>;
const obj = (v: unknown): Obj => (v && typeof v === 'object' && !Array.isArray(v) ? (v as Obj) : {});
const list = (v: unknown): unknown[] => (Array.isArray(v) ? v : []);
const text = (v: unknown): string => (typeof v === 'string' ? v : typeof v === 'number' ? String(v) : '');

export function blank(type: EntryType, title: string): Foreign {
  return {
    type, title: title.trim().slice(0, 200) || 'Imported item', username: '', password: '', url: '', urls: [], notes: '', codes: '', totp: '',
    details: {}, category: null, favorite: false, customFields: [], passkeys: [], files: [],
  };
}

const field = (label: string, value: string, hidden = false) => ({ id: '', label: label.slice(0, 100), value, hidden });

/** A key Keys can't turn into codes (counter-based, say) is kept as a hidden field instead of being lost. */
export function placeTotp(e: { totp?: unknown; customFields?: unknown }): void {
  const key = text(e.totp).trim();
  e.totp = key;
  if (key && !parseTotp(key)) {
    e.totp = '';
    e.customFields = [field('Two-factor key', key, true), ...list(e.customFields)];
  }
}

/** Puts "label: value" pairs into a card or identity; what has no place there becomes an extra field. */
function setDetail(e: Foreign, key: string, value: string): void {
  if (value.trim()) e.details[key] = key === 'expiry' ? tidyExpiry(value) : value.trim().slice(0, 500);
}

// ----------------------------------------------------------- Bitwarden

const BW_IDENTITY: [string, string][] = [
  ['firstName', 'firstName'], ['lastName', 'lastName'], ['email', 'email'], ['phone', 'phone'], ['company', 'company'],
  ['address1', 'address'], ['address2', 'address2'], ['city', 'city'], ['state', 'state'], ['postalCode', 'postcode'], ['country', 'country'],
];
const BW_IDENTITY_REST: [string, string, boolean][] = [
  ['title', 'Title', false], ['middleName', 'Middle name', false], ['address3', 'Address line 3', false], ['username', 'Username', false],
  ['ssn', 'Social security number', true], ['passportNumber', 'Passport number', true], ['licenseNumber', 'Licence number', true],
];

function bitwardenPasskey(raw: unknown): Passkey[] {
  const o = obj(raw);
  const id = text(o.credentialId);
  const uuid = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(id);
  const credentialId = id.startsWith('b64.') ? id.slice(4) : uuid ? Buffer.from(id.replace(/-/g, ''), 'hex').toString('base64url') : '';
  const privateKey = Buffer.from(text(o.keyValue), 'base64').toString('base64');
  if (!credentialId || !text(o.rpId) || !usableKey(privateKey)) return [];
  return [{
    credentialId, rpId: text(o.rpId), userHandle: text(o.userHandle), userName: text(o.userName), userDisplayName: text(o.userDisplayName),
    privateKey, createdAt: Date.parse(text(o.creationDate)) || Date.now(),
  }];
}

/** Whether this is a P-256 private key Keys can sign with. */
export function usableKey(pkcs8: string): boolean {
  try {
    const key = crypto.createPrivateKey({ key: Buffer.from(pkcs8, 'base64'), format: 'der', type: 'pkcs8' });
    return key.asymmetricKeyType === 'ec' && key.asymmetricKeyDetails?.namedCurve === 'prime256v1';
  } catch {
    return false;
  }
}

export function fromBitwarden(data: Obj): Foreign[] {
  if (data.folders != null && !Array.isArray(data.folders)) throw new HttpError(400, 'Invalid Bitwarden format: expected a folder list');
  const folders = new Map(list(data.folders).map(obj).map((f) => [text(f.id), text(f.name)]));
  const types: Record<number, EntryType> = { 1: 'login', 2: 'note', 3: 'card', 4: 'identity', 5: 'note' };
  return list(data.items).map(obj).flatMap((i) => {
    const type = types[i.type as number];
    if (!type) return [];
    const e = blank(type, text(i.name));
    e.notes = text(i.notes);
    e.favorite = Boolean(i.favorite);
    e.category = folders.get(text(i.folderId)) || null;
    const login = obj(i.login);
    if (type === 'login') {
      e.username = text(login.username);
      e.password = text(login.password);
      e.totp = text(login.totp);
      [e.url = '', ...e.urls] = list(login.uris).map((u) => text(obj(u).uri)).filter(Boolean);
      e.passkeys = list(login.fido2Credentials).flatMap(bitwardenPasskey);
    }
    if (type === 'card') {
      const c = obj(i.card);
      setDetail(e, 'holder', text(c.cardholderName));
      setDetail(e, 'number', text(c.number));
      if (text(c.expMonth) || text(c.expYear)) setDetail(e, 'expiry', `${text(c.expMonth)}/${text(c.expYear)}`);
      setDetail(e, 'cvv', text(c.code));
    }
    if (type === 'identity') {
      const p = obj(i.identity);
      for (const [from, to] of BW_IDENTITY) setDetail(e, to, text(p[from]));
      for (const [from, label, hidden] of BW_IDENTITY_REST) if (text(p[from])) e.customFields.push(field(label, text(p[from]), hidden));
    }
    if (i.type === 5) {
      const k = obj(i.sshKey);
      for (const [from, label, hidden] of [['privateKey', 'Private key', true], ['publicKey', 'Public key', false], ['keyFingerprint', 'Fingerprint', false]] as const) {
        if (text(k[from])) e.customFields.push(field(label, text(k[from]), hidden));
      }
    }
    for (const f of list(i.fields).map(obj)) e.customFields.push(field(text(f.name), text(f.value), f.type === 1));
    return [e];
  });
}

// ----------------------------------------------------------- LastPass notes

const LP_CARD: Record<string, string> = { 'Name on Card': 'holder', Number: 'number', 'Security Code': 'cvv', 'Expiration Date': 'expiry' };
const LP_IDENTITY: Record<string, string> = {
  'First Name': 'firstName', 'Last Name': 'lastName', 'Email Address': 'email', Phone: 'phone', Company: 'company', 'Address 1': 'address', 'Address 2': 'address2',
  'City / Town': 'city', State: 'state', 'Zip / Postal Code': 'postcode', Country: 'country', Birthday: 'birthday',
};
const MONTHS = ['january', 'february', 'march', 'april', 'may', 'june', 'july', 'august', 'september', 'october', 'november', 'december'];

/** LastPass keeps cards and addresses as notes made of "Label:value" lines. */
export function fromLastPassNote(title: string, extra: string): Foreign {
  const kind = /^NoteType:(.*)$/m.exec(extra)?.[1]?.trim();
  const map = kind === 'Credit Card' ? LP_CARD : kind === 'Address' ? LP_IDENTITY : null;
  if (!map) {
    const note = blank('note', title);
    note.notes = extra;
    return note;
  }
  const e = blank(kind === 'Credit Card' ? 'card' : 'identity', title);
  const lines = extra.split(/\r?\n/);
  for (let n = 0; n < lines.length; n++) {
    const at = lines[n]!.indexOf(':');
    if (at < 0) continue;
    const label = lines[n]!.slice(0, at);
    let value = lines[n]!.slice(at + 1).trim();
    if (label === 'Notes') {
      e.notes = [value, ...lines.slice(n + 1)].join('\n').trim();
      break;
    }
    if (!value || value === ',' || value === ',,' || label === 'NoteType' || label === 'Language') continue;
    if (label === 'Phone' && value.startsWith('{')) {
      try {
        value = text(obj(JSON.parse(value)).num);
      } catch {
        /* kept as it is */
      }
    }
    const date = value.split(',').map((s) => s.trim());
    const month = MONTHS.indexOf((date[0] ?? '').toLowerCase()) + 1;
    if (label === 'Expiration Date' && month) value = `${month}/${date[1] ?? ''}`;
    if (label === 'Birthday' && month && date.length === 3) value = `${date[2]}-${String(month).padStart(2, '0')}-${date[1]!.padStart(2, '0')}`;
    const key = map[label];
    if (key) setDetail(e, key, value);
    else e.customFields.push(field(label, value));
  }
  return e;
}

// ----------------------------------------------------------- 1Password (.1pux)

/** Reads a zip's files. Only what .1pux needs: stored or deflated, no encryption, no zip64. */
export function unzip(zip: Buffer, maxBytes = 400 * 1024 * 1024): Map<string, Buffer> {
  const bad = () => new HttpError(400, 'That file is damaged');
  const out = new Map<string, Buffer>();
  let end = zip.length - 22;
  while (end >= 0 && zip.readUInt32LE(end) !== 0x06054b50) end--;
  if (end < 0) throw bad();
  const count = zip.readUInt16LE(end + 10);
  let at = zip.readUInt32LE(end + 16);
  let total = 0;
  try {
    for (let n = 0; n < count; n++) {
      if (zip.readUInt32LE(at) !== 0x02014b50) throw bad();
      const method = zip.readUInt16LE(at + 10);
      const packed = zip.readUInt32LE(at + 20);
      const size = zip.readUInt32LE(at + 24);
      const [nameLen, extraLen, noteLen] = [zip.readUInt16LE(at + 28), zip.readUInt16LE(at + 30), zip.readUInt16LE(at + 32)];
      const local = zip.readUInt32LE(at + 42);
      const name = zip.toString('utf8', at + 46, at + 46 + nameLen);
      at += 46 + nameLen + extraLen + noteLen;
      if (name.endsWith('/')) continue;
      total += size;
      if (total > maxBytes) throw new HttpError(413, 'That file is too large');
      const start = local + 30 + zip.readUInt16LE(local + 26) + zip.readUInt16LE(local + 28);
      const data = zip.subarray(start, start + packed);
      if (method !== 0 && method !== 8) throw bad();
      const plain = method === 0 ? data : zlib.inflateRawSync(data, { maxOutputLength: size || 1 });
      if (plain.length !== size) throw bad();
      out.set(name, plain);
    }
  } catch (err) {
    throw err instanceof HttpError ? err : bad();
  }
  return out;
}

const OP_CARD: Record<string, string> = { cardholder: 'holder', ccnum: 'number', cvv: 'cvv', expiry: 'expiry', pin: 'pin' };
const OP_IDENTITY: Record<string, string> = { firstname: 'firstName', lastname: 'lastName', company: 'company', birthdate: 'birthday', defphone: 'phone', email: 'email' };

/** One of 1Password's typed values as text. */
function opValue(raw: unknown): { value: string; hidden: boolean; kind: string } {
  const [kind = '', v] = Object.entries(obj(raw))[0] ?? [];
  if (kind === 'monthYear' && typeof v === 'number') return { value: `${String(v % 100).padStart(2, '0')}/${Math.floor(v / 100)}`, hidden: false, kind };
  if (kind === 'date' && typeof v === 'number') return { value: new Date(v * 1000).toISOString().slice(0, 10), hidden: false, kind };
  if (kind === 'email' && v && typeof v === 'object') return { value: text(obj(v).email_address), hidden: false, kind };
  if (kind === 'address') {
    const a = obj(v);
    return { value: ['street', 'city', 'state', 'zip', 'country'].map((k) => text(a[k])).filter(Boolean).join(', '), hidden: false, kind };
  }
  if (kind === 'sshKey') return { value: text(obj(v).privateKey), hidden: true, kind };
  return { value: text(v), hidden: kind === 'concealed', kind };
}

export function from1pux(zip: Buffer): { entries: Foreign[]; unsupported: number } {
  const files = unzip(zip);
  let data: Obj;
  try {
    data = obj(JSON.parse(files.get('export.data')!.toString('utf8')));
  } catch {
    throw new HttpError(400, 'That isn’t a 1Password export (.1pux)');
  }
  const entries: Foreign[] = [];
  let unsupported = 0;
  for (const vault of list(data.accounts).flatMap((a) => list(obj(a).vaults)).map(obj)) {
    const folder = text(obj(vault.attrs).name) || null;
    for (const item of list(vault.items).map((i) => obj(obj(i).item ?? i))) {
      if (item.state === 'deleted' || item.trashed === true) {
        unsupported++;
        continue;
      }
      const over = obj(item.overview);
      const det = obj(item.details);
      const kind = text(item.categoryUuid);
      const type: EntryType = kind === '002' ? 'card' : kind === '004' ? 'identity' : kind === '112' ? 'apiKey' : kind === '003' || kind === '006' ? 'note' : 'login';
      const e = blank(type, text(over.title));
      e.category = folder;
      e.favorite = Number(item.favIndex) > 0;
      e.notes = text(det.notesPlain);
      e.password = text(det.password);
      if (Number(item.createdAt) > 0) e.createdAt = Number(item.createdAt) * 1000;
      [e.url = '', ...e.urls] = [...new Set([text(over.url), ...list(over.urls).map((u) => text(obj(u).url))].filter(Boolean))];
      for (const f of list(det.loginFields).map(obj)) {
        const value = text(f.value);
        if (!value) continue;
        if (f.designation === 'username') e.username = value;
        else if (f.designation === 'password') e.password = value;
        else e.customFields.push(field(text(f.name) || 'Field', value, f.fieldType === 'P'));
      }
      for (const f of list(det.sections).flatMap((s) => list(obj(s).fields)).map(obj)) {
        const { value, hidden, kind: shape } = opValue(f.value);
        const id = text(f.id);
        if (!value) {
          const file = obj(obj(f.value).file);
          if (text(file.documentId)) attach(e, files, file);
          continue;
        }
        const known = type === 'card' ? OP_CARD[id] : type === 'identity' ? OP_IDENTITY[id] : undefined;
        if (known) setDetail(e, known, value);
        else if (type === 'identity' && shape === 'address' && !e.details.address) {
          const a = obj(obj(f.value).address);
          for (const [from, to] of [['street', 'address'], ['city', 'city'], ['state', 'state'], ['zip', 'postcode'], ['country', 'country']] as const) setDetail(e, to, text(a[from]));
        } else if (shape === 'totp' && !e.totp && type === 'login') e.totp = value;
        else if (type === 'apiKey' && id === 'username' && !e.username) e.username = value;
        else if (type === 'apiKey' && id === 'credential' && !e.password) e.password = value;
        else e.customFields.push(field(text(f.title) || 'Field', value, hidden));
      }
      if (text(obj(det.documentAttributes).documentId)) attach(e, files, obj(det.documentAttributes));
      e.history = list(det.passwordHistory).map(obj).filter((h) => text(h.value)).map((h) => ({ password: text(h.value), changedAt: (Number(h.time) || 0) * 1000 }));
      entries.push(e);
    }
  }
  return { entries, unsupported };
}

function attach(e: Foreign, files: Map<string, Buffer>, meta: Obj): void {
  const id = text(meta.documentId);
  const found = [...files].find(([name]) => name.startsWith(`files/${id}__`) || name === `files/${id}`);
  if (found) e.files.push({ name: text(meta.fileName) || found[0].slice(6 + id.length + 2) || 'file', data: found[1].toString('base64') });
}

// ----------------------------------------------------------- KeePass (.kdbx)

kdbx.CryptoEngine.setArgon2Impl(async (password, salt, memory, iterations, length, parallelism, type) => {
  // The settings come from the file: refuse ones that would use up the computer's memory.
  if (memory > 1_048_576 || iterations > 1000 || parallelism > 64) throw new HttpError(400, 'This KeePass file uses key settings Keys can’t open');
  return new Promise((resolve, reject) => {
    const params = { message: Buffer.from(password), nonce: Buffer.from(salt), memory, passes: iterations, tagLength: length, parallelism };
    crypto.argon2(type === kdbx.CryptoEngine.Argon2TypeArgon2d ? 'argon2d' : 'argon2id', params, (err, key) =>
      err ? reject(err) : resolve(new Uint8Array(key).buffer),
    );
  });
});

export const isKdbx = (b: Buffer) => b.length > 12 && b.readUInt32LE(0) === 0x9aa2d903 && b.readUInt32LE(4) === 0xb54bfb67;

export async function fromKdbx(data: Buffer, password: string): Promise<Foreign[]> {
  let db: kdbx.Kdbx;
  try {
    const credentials = new kdbx.Credentials(kdbx.ProtectedValue.fromString(password));
    db = await kdbx.Kdbx.load(new Uint8Array(data).buffer, credentials);
  } catch (err) {
    if (err instanceof HttpError) throw err;
    if (err instanceof kdbx.KdbxError && err.code === kdbx.Consts.ErrorCodes.InvalidKey) throw new HttpError(400, 'Wrong password for this KeePass file (files that also need a key file can’t be imported)', 'BAD_PASSWORD');
    throw new HttpError(400, 'This KeePass file can’t be read');
  }
  const out: Foreign[] = [];
  const bin = db.meta.recycleBinEnabled ? db.meta.recycleBinUuid?.id : undefined;
  const plain = (v: kdbx.KdbxEntryField | undefined) => (v === undefined ? '' : typeof v === 'string' ? v : v.getText());
  const walk = (group: kdbx.KdbxGroup, folder: string | null) => {
    if (bin && group.uuid.id === bin) return;
    for (const item of group.entries) {
      const e = blank('login', plain(item.fields.get('Title')));
      e.category = folder;
      e.username = plain(item.fields.get('UserName'));
      e.password = plain(item.fields.get('Password'));
      e.url = plain(item.fields.get('URL'));
      e.notes = plain(item.fields.get('Notes'));
      let seed = '';
      for (const [name, raw] of item.fields) {
        const value = plain(raw);
        if (['Title', 'UserName', 'Password', 'URL', 'Notes'].includes(name) || !value) continue;
        if (name === 'otp' || name === 'TimeOtp-Secret-Base32') e.totp = value;
        else if (name === 'TOTP Seed') seed = value;
        else if (/^KP2A_URL(_\d+)?$/.test(name)) e.urls.push(value);
        else if (name !== 'TOTP Settings' && !name.startsWith('TimeOtp-')) e.customFields.push(field(name, value, typeof raw !== 'string'));
      }
      e.totp ||= seed;
      if (!e.username && !e.password && !e.url && !e.totp) e.type = 'note';
      for (const [name, file] of item.binaries) {
        const value = kdbx.KdbxBinaries.isKdbxBinaryWithHash(file) ? file.value : file;
        const bytes = value instanceof kdbx.ProtectedValue ? value.getBinary() : value instanceof ArrayBuffer ? new Uint8Array(value) : (value as Uint8Array);
        e.files.push({ name, data: Buffer.from(bytes).toString('base64') });
      }
      const seen = new Set([e.password]);
      e.history = [...item.history].reverse().flatMap((h) => {
        const old = plain(h.fields.get('Password'));
        if (!old || seen.has(old)) return [];
        seen.add(old);
        return [{ password: old, changedAt: h.times.lastModTime?.getTime() ?? 0 }];
      });
      const made = item.times.creationTime?.getTime();
      if (made) e.createdAt = made;
      out.push(e);
    }
    for (const g of group.groups) walk(g, g.name || folder);
  };
  for (const root of db.groups) walk(root, null);
  return out;
}
