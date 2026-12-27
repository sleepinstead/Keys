import { test } from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import type { AddressInfo } from 'node:net';
import { createApp } from '../server/app.ts';
import { Store } from '../server/db.ts';
import { publicEntry, Vault } from '../server/vault.ts';
import { exportVault, importVault } from '../server/importExport.ts';
import { sanitizeEntryInput } from '../server/validate.ts';
import { backUp, KEEP, listBackups, restoreFile, restoreInto } from '../server/backups.ts';
import { SessionManager } from '../server/session.ts';
import { createPasskey, originFor, signWith } from '../server/passkeys.ts';
import { codeFor, parseTotp, totpCode } from '../shared/totp.ts';
import { detailSubtitle, tidyExpiry } from '../shared/details.ts';

const MASTER = 'violet-anchor-tundra-58-quill';
const fixture = (name: string) => fs.readFileSync(new URL(`fixtures/${name}`, import.meta.url));
const login = (o: object = {}) => sanitizeEntryInput({ type: 'login', title: 'Site', username: 'me', password: 'pw-1', url: 'site.example', ...o });
async function fresh(file = ':memory:') {
  const store = new Store(file);
  const vault = new Vault(store);
  return { store, vault, key: await vault.setup(MASTER) };
}

test('two-factor codes match RFC 6238 and read every way sites show a key', async () => {
  const secret = 'GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ'; // "12345678901234567890"
  const spec = parseTotp(`otpauth://totp/x?secret=${secret}&digits=8`)!;
  assert.equal(await totpCode(spec, 59_000), '94287082');
  assert.equal(await totpCode(spec, 1111111109_000), '07081804');
  assert.equal(await totpCode(spec, 20000000000_000), '65353130');
  const long = Buffer.from('12345678901234567890123456789012');
  assert.equal(await totpCode({ ...spec, secret: new Uint8Array(long), algorithm: 'SHA-256' }, 59_000), '46119246');
  assert.equal(await codeFor('gezd gnbv-gy3t qojq gezd gnbv gy3t qojq', 59_000), '287082', 'a bare key with spaces');
  assert.match((await codeFor('steam://JBSWY3DPEHPK3PXP', 59_000))!, /^[2-9BCDFGHJKMNPQRTVWXY]{5}$/);
  for (const bad of ['', 'short', 'otpauth://hotp/x?secret=JBSWY3DPEHPK3PXP', 'otpauth://totp/x?secret=JBSWY3DPEHPK3PXP&digits=99', 'not a key!']) assert.equal(await codeFor(bad), null, bad);
  assert.throws(() => login({ totp: 'not a key!' }), /two-factor key/);
});

test('cards and identities keep only their own fields', () => {
  const card = sanitizeEntryInput({ type: 'card', title: 'Visa', details: { number: '4111 1111 1111 1111', expiry: '01/28', bogus: 'x', cvv: '' } });
  assert.deepEqual(card.details, { number: '4111 1111 1111 1111', expiry: '01/28' });
  assert.equal(detailSubtitle('card', card.details), 'Visa •••• 1111');
  assert.equal(detailSubtitle('identity', { firstName: 'Ana', lastName: 'Lima' }), 'Ana Lima');
  assert.deepEqual(['1/2028', '01 / 28', '2028-01', '0128', 'soon'].map(tidyExpiry), ['01/28', '01/28', '01/28', '01/28', 'soon']);
});

test('files are encrypted apart from items and follow them through export, a new password and deletion', async () => {
  const { store, vault, key } = await fresh();
  try {
    const { id } = vault.createEntry(key, login());
    const text = Buffer.from('a private file');
    const file = vault.addFile(key, id, 'note.txt', text).attachments[0]!;
    assert.deepEqual([file.name, file.size], ['note.txt', text.length]);
    assert.ok(!Buffer.from(store.getFile(file.id)!.blob).includes(text));
    assert.equal(vault.updateEntry(key, id, login({ title: 'New' })).attachments.length, 1, 'saving the item keeps its files');

    const backup = await exportVault(vault, key, 'json');
    const other = await fresh();
    await importVault(other.vault, () => other.key, backup.content);
    const copy = other.vault.getEntry(other.key, id);
    assert.deepEqual(other.vault.readFile(other.key, id, copy.attachments[0]!.id).data, text);
    other.store.close();

    const next = await vault.changePassword(MASTER, 'another-long-secret-77-lamp');
    assert.deepEqual(vault.readFile(next, id, file.id).data, text);
    vault.deleteEntry(id);
    vault.purgeEntries([id]);
    assert.equal(store.fileIds().length, 0);
  } finally {
    store.close();
  }
});

test('an emergency kit opens the vault once with a new password, and a changed password ends it', async () => {
  const { store, vault, key } = await fresh();
  try {
    const { id } = vault.createEntry(key, login());
    const recovery = await vault.createRecoveryKey(() => key);
    assert.match(recovery, /^([A-Z2-9]{4}-){7}[A-Z2-9]{4}$/);
    assert.ok(!JSON.stringify(store.getMeta('recovery')).includes(recovery));
    await assert.rejects(vault.recover('AAAA-BBBB', 'brand-new-secret-42-fox', { type: 'password' }), /recovery key is incorrect/);
    const opened = await vault.recover(recovery.toLowerCase().replace(/-/g, ' '), 'brand-new-secret-42-fox', { type: 'password' });
    assert.equal(vault.getEntry(opened, id).password, 'pw-1');
    assert.equal(vault.hasRecoveryKit(), false);
    await assert.rejects(vault.unlock(MASTER), /Incorrect/);
    await vault.createRecoveryKey(() => opened);
    await vault.changePassword('brand-new-secret-42-fox', MASTER);
    assert.equal(vault.hasRecoveryKit(), false);
  } finally {
    store.close();
  }
});

test('automatic backups: one a day, the last few, restorable into the vault or in place of a lost file', async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'keys-backups-'));
  const file = path.join(dir, 'Keys.sqlite');
  const folder = path.join(dir, 'Backups');
  const { store, vault, key } = await fresh(file);
  try {
    const { id } = vault.createEntry(key, login());
    assert.equal(backUp(store, false, folder), true);
    vault.updateEntry(key, id, login({ title: 'Changed' }));
    assert.equal(backUp(store, false, folder), false, 'today’s is already made');
    const [first] = listBackups(null, folder);
    assert.equal(fs.statSync(path.join(folder, first!.name)).mode & 0o777, 0o600);

    restoreInto(store, first!.name, folder);
    assert.equal(vault.getEntry(await vault.unlock(MASTER), id).title, 'Site');
    assert.equal(listBackups(null, folder).length, 2, 'what was there before the restore is kept');
    assert.throws(() => restoreInto(store, '../Keys.sqlite', folder), /Choose a backup/);

    for (let n = 0; n < KEEP + 2; n++) {
      backUp(store, true, folder);
      await new Promise((r) => setTimeout(r, 2));
    }
    assert.equal(listBackups(store.getMeta('created_at'), folder).length, KEEP);

    fs.writeFileSync(path.join(dir, 'lost.sqlite'), 'damaged');
    restoreFile(path.join(dir, 'lost.sqlite'), listBackups(null, folder)[0]!.name, folder);
    const back = new Store(path.join(dir, 'lost.sqlite'));
    assert.equal(new Vault(back).listEntries(key).length, 1);
    back.close();
    assert.ok(fs.readdirSync(dir).some((n) => n.endsWith('.damaged')), 'the damaged file is kept');
  } finally {
    store.close();
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('waking from sleep finds Keys locked', () => {
  const sessions = new SessionManager(() => 60 * 60_000);
  sessions.open(Buffer.alloc(32, 1));
  sessions.tick(Date.now() + 5000);
  assert.ok(sessions.unlocked, 'a short pause is fine');
  sessions.tick(Date.now() + 10 * 60_000);
  assert.ok(!sessions.unlocked);
  sessions.dispose();

  const stays = new SessionManager(() => 60 * 60_000, () => false);
  stays.open(Buffer.alloc(32, 1));
  stays.tick(Date.now() + 10 * 60_000);
  assert.ok(stays.unlocked, '“Lock when this computer sleeps” is off');
  stays.dispose();
});

test('imports KeePass files of both versions', async () => {
  for (const name of ['keepass3.kdbx', 'keepass4.kdbx']) {
    const { store, vault, key } = await fresh();
    try {
      await assert.rejects(importVault(vault, () => key, fixture(name)), { code: 'NEEDS_PASSWORD' });
      await assert.rejects(importVault(vault, () => key, fixture(name), 'wrong'), { code: 'BAD_PASSWORD' });
      const r = await importVault(vault, () => key, fixture(name), 'fixture-password');
      assert.deepEqual([r.source, r.imported], ['KeePass', 1], 'nothing from the recycle bin');
      const [e] = vault.listEntries(key);
      assert.deepEqual([e!.title, e!.username, e!.password, e!.url, e!.urls], ['Router', 'admin', 'n€w-pass', 'https://router.example', ['https://router2.example']]);
      assert.equal(e!.notes, 'Line one\nLine <two> & três');
      assert.ok(e!.totp.startsWith('otpauth://'));
      assert.deepEqual(e!.customFields.map((f) => [f.label, f.value, f.hidden]).sort(), [['Room', 'Attic', false], ['Serial', 'SN-1', true]]);
      assert.deepEqual(e!.history.map((h) => h.password), ['old-pass']);
      assert.equal(vault.readFile(key, e!.id, e!.attachments[0]!.id).data.toString(), 'hello file');
      assert.equal(vault.listCategories(key).find((c) => c.id === e!.categoryId)?.name, 'Servers');
    } finally {
      store.close();
    }
  }
});

test('imports a 1Password export', async () => {
  const { store, vault, key } = await fresh();
  try {
    const r = await importVault(vault, () => key, fixture('onepassword.1pux'));
    assert.deepEqual([r.source, r.imported, r.unsupported], ['1Password', 4, 1]);
    const by = Object.fromEntries(vault.listEntries(key).map((e) => [e.title, e]));
    assert.deepEqual([by.Shop!.username, by.Shop!.password, by.Shop!.url, by.Shop!.urls, by.Shop!.favorite], ['ana', 'pw-1', 'https://shop.example', ['https://pay.shop.example'], true]);
    assert.ok(by.Shop!.totp);
    assert.deepEqual(by.Shop!.customFields.map((f) => [f.label, f.value, f.hidden]), [['hint', 'blue', true]]);
    assert.deepEqual(by.Shop!.history.map((h) => h.password), ['pw-0']);
    assert.deepEqual(by.Visa!.details, { holder: 'Ana Lima', number: '4111111111111111', expiry: '11/28', cvv: '123', pin: '9876' });
    assert.deepEqual(by.Me!.details, { firstName: 'Ana', email: 'ana@example.com', address: 'Rua 1', city: 'Lisboa', postcode: '1000', country: 'pt' });
    assert.equal(vault.readFile(key, by.Paper!.id, by.Paper!.attachments[0]!.id).data.toString(), 'scan');
    await assert.rejects(importVault(vault, () => key, fixture('onepassword.1pux').subarray(0, 400)), /damaged/);
  } finally {
    store.close();
  }
});

test('imports LastPass logins, cards and addresses, and Bitwarden cards, identities and passkeys', async () => {
  const { store, vault, key } = await fresh();
  try {
    const card = 'NoteType:Credit Card\nLanguage:en-US\nName on Card:Ana Lima\nType:Visa\nNumber:4111111111111111\nSecurity Code:123\nStart Date:,\nExpiration Date:December,2028\nNotes:first\nsecond';
    const address = 'NoteType:Address\nFirst Name:Ana\nBirthday:January,2,1990\nCity / Town:Lisboa\nPhone:{""num"":""912345678""}\nNotes:';
    const csv = `url,username,password,totp,extra,name,grouping,fav\nhttps://a.example,ana,pw,JBSWY3DPEHPK3PXP,hi,A,Work,1\nhttp://sn,,,,"${card}",My card,,0\nhttp://sn,,,,"${address}",Me,,0\nhttp://sn,,,,just text,Note,,0\n`;
    assert.equal((await importVault(vault, () => key, csv)).imported, 4);
    let by = Object.fromEntries(vault.listEntries(key).map((e) => [e.title, e]));
    assert.equal(by.A!.totp, 'JBSWY3DPEHPK3PXP');
    assert.deepEqual([by['My card']!.type, by['My card']!.details, by['My card']!.notes], ['card', { holder: 'Ana Lima', number: '4111111111111111', cvv: '123', expiry: '12/28' }, 'first\nsecond']);
    assert.deepEqual(by.Me!.details, { firstName: 'Ana', birthday: '1990-01-02', city: 'Lisboa', phone: '912345678' });
    assert.deepEqual([by.Note!.type, by.Note!.notes], ['note', 'just text']);

    const pair = crypto.generateKeyPairSync('ec', { namedCurve: 'P-256' });
    const keyValue = pair.privateKey.export({ format: 'der', type: 'pkcs8' }).toString('base64url');
    const file = { items: [
      { type: 1, name: 'PK', login: { username: 'ana', uris: [{ uri: 'https://pk.example' }, { uri: 'https://pk2.example' }], fido2Credentials: [{ credentialId: '00112233-4455-6677-8899-aabbccddeeff', keyValue, rpId: 'pk.example', userHandle: 'dXNlcg', userName: 'ana', creationDate: '2025-01-01T00:00:00Z' }] } },
      { type: 3, name: 'BW card', card: { cardholderName: 'Ana', number: '5555', expMonth: '3', expYear: '2030', code: '9' } },
      { type: 4, name: 'BW me', identity: { firstName: 'Ana', postalCode: '1000', ssn: '123' } },
    ] };
    assert.equal((await importVault(vault, () => key, JSON.stringify(file))).imported, 3);
    by = Object.fromEntries(vault.listEntries(key).map((e) => [e.title, e]));
    assert.deepEqual(by.PK!.urls, ['https://pk2.example']);
    assert.equal(by.PK!.passkeys[0]!.credentialId, Buffer.from('00112233445566778899aabbccddeeff', 'hex').toString('base64url'));
    assert.equal(by['BW card']!.details.expiry, '03/30');
    assert.deepEqual([by['BW me']!.details, by['BW me']!.customFields.map((f) => [f.label, f.hidden])], [{ firstName: 'Ana', postcode: '1000' }, [['Social security number', true]]]);
    assert.ok(!('privateKey' in publicEntry(by.PK!).passkeys[0]!), 'the app never gets the private key');

    const csvBack = await fresh();
    await importVault(csvBack.vault, () => csvBack.key, (await exportVault(vault, key, 'csv')).content);
    by = Object.fromEntries(csvBack.vault.listEntries(csvBack.key).map((e) => [e.title, e]));
    assert.deepEqual([by['My card']!.details.number, by.PK!.urls, by.A!.totp], ['4111111111111111', ['https://pk2.example'], 'JBSWY3DPEHPK3PXP']);
    csvBack.store.close();
  } finally {
    store.close();
  }
});

test('passkeys: a site can check what Keys makes and signs, and only for its own address', () => {
  const origin = originFor('https://accounts.shop.example/login', 'shop.example');
  assert.equal(origin, 'https://accounts.shop.example');
  for (const [url, rp] of [['https://shop.example.evil.test/', 'shop.example'], ['http://shop.example/', 'shop.example'], ['https://a.github.io/', 'github.io'], ['https://a.com/', 'com'], ['https://notshop.example/', 'shop.example']] as const) {
    assert.throws(() => originFor(url, rp), { code: 'WRONG_SITE' }, `${url} ${rp}`);
  }
  const { passkey, response } = createPasskey({ rpId: 'shop.example', userHandle: 'dQ', userName: 'ana', userDisplayName: 'Ana' }, 'Y2hhbGxlbmdl', origin);
  const publicKey = crypto.createPublicKey({ key: Buffer.from(response.publicKey, 'base64url'), format: 'der', type: 'spki' });
  const auth = Buffer.from(response.authenticatorData, 'base64url');
  assert.equal(auth.length, 32 + 5 + 16 + 2 + 16 + 77);
  assert.ok(Buffer.from(response.attestationObject, 'base64url').subarray(-auth.length).equals(auth));
  assert.ok(auth.includes(Buffer.from(publicKey.export({ format: 'jwk' }).x!, 'base64url')));
  assert.equal(JSON.parse(Buffer.from(response.clientDataJSON, 'base64url').toString()).origin, origin);
  const signed = signWith(passkey, 'bmV4dA', origin);
  const client = crypto.createHash('sha256').update(Buffer.from(signed.clientDataJSON, 'base64url')).digest();
  assert.ok(crypto.verify('sha256', Buffer.concat([Buffer.from(signed.authenticatorData, 'base64url'), client]), publicKey, Buffer.from(signed.signature, 'base64url')));
});

test('the app’s requests: files, recovery kit, lost password, and what the extension may read', async () => {
  const ctx = createApp({ dbFile: ':memory:', allowedOrigins: [] });
  const server = await new Promise<ReturnType<typeof ctx.app.listen>>((resolve) => {
    const s = ctx.app.listen(0, '127.0.0.1', () => resolve(s));
  });
  let session = '';
  const app = async (method: string, url: string, body?: unknown) => {
    const res = await fetch(`http://127.0.0.1:${(server.address() as AddressInfo).port}/api${url}`, {
      method, headers: { 'content-type': 'application/json', 'x-keys-request': '1', 'x-keys-session': session }, body: body === undefined ? undefined : JSON.stringify(body),
    });
    const out = (await res.json()) as any;
    if (out.sessionToken) session = out.sessionToken;
    return { status: res.status, body: out };
  };
  try {
    await app('POST', '/setup', { password: MASTER });
    const { id } = (await app('POST', '/entries', login({ totp: 'JBSWY3DPEHPK3PXP' }))).body;
    assert.equal((await app('GET', '/entries')).body[0].hasTotp, true);
    const withFile = await app('POST', `/entries/${id}/files`, { name: '../../etc/pass\u0000wd', data: Buffer.from('hi').toString('base64') });
    assert.deepEqual([withFile.status, withFile.body.attachments[0].name], [201, 'passwd']);
    const file = withFile.body.attachments[0].id;
    assert.equal(Buffer.from((await app('GET', `/entries/${id}/files/${file}`)).body.data, 'base64').toString(), 'hi');
    assert.equal((await app('DELETE', `/entries/${id}/files/${file}`)).body.attachments.length, 0);
    assert.equal((await app('GET', `/entries/${id}/files/${file}`)).status, 404);

    assert.equal((await app('POST', '/recovery-kit', { current: 'wrong' })).status, 401);
    const kit = (await app('POST', '/recovery-kit', { current: MASTER })).body.recoveryKey as string;
    assert.equal((await app('GET', '/status')).body.recoveryKit, true);
    await app('POST', '/lock');
    assert.equal((await app('POST', '/unlock/recovery', { recoveryKey: kit, next: 'short' })).status, 400);
    const back = await app('POST', '/unlock/recovery', { recoveryKey: kit, next: 'brand-new-secret-42-fox' });
    assert.deepEqual([back.status, back.body.unlocked, back.body.recoveryKit], [200, true, false]);
    assert.equal((await app('GET', `/entries/${id}`)).body.password, 'pw-1');
  } finally {
    ctx.sessions.dispose();
    server.close();
    ctx.storage.close();
  }
});
