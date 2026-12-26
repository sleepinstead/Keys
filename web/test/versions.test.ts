// Every version of Keys opens the same database. Apps up to 0.0.2 refuse a `user_version` above 3, can't
// list a type they don't know, and don't know about files or the emergency kit.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { decrypt, decryptJson, deriveKey, encrypt, type KdfParams } from '../server/crypto.ts';
import { inspectDatabase, Store } from '../server/db.ts';
import { categoryAad, entryAad, fileAad, publicEntry, Vault } from '../server/vault.ts';
import { tidyOnUnlock } from '../server/backups.ts';
import { sanitizeEntryInput } from '../server/validate.ts';

const MASTER = 'correct horse battery staple 42';
const KIT = 'MKK7-E3P3-P49L-XBYW-3BLT-E6EG-RLD7-9NUB';
const version = (store: Store) => (store.db.prepare('PRAGMA user_version').get() as { user_version: number }).user_version;
const byTitle = (vault: Vault, key: Buffer) => Object.fromEntries(vault.listEntries(key).map((e) => [e.title, e]));
const onDisk = (store: Store, key: Buffer) => store.all('entries').map((r) => decryptJson<Record<string, unknown>>(key, r.blob, entryAad(r.id)));

/** test/fixtures/unsettled.sqlite: what an unreleased build wrote (version 4, files under the vault key). */
function unsettled() {
  const file = path.join(fs.mkdtempSync(path.join(os.tmpdir(), 'keys-versions-')), 'Keys.sqlite');
  fs.copyFileSync(new URL('fixtures/unsettled.sqlite', import.meta.url), file);
  assert.deepEqual(inspectDatabase(file), { empty: false });
  const store = new Store(file);
  return { file, store, vault: new Vault(store) };
}

/** Changing the password as 0.0.2 does: a new vault key, and only items and categories move to it. */
async function changePasswordIn002(store: Store, oldKey: Buffer, next: string): Promise<void> {
  const key = Buffer.alloc(32, 7);
  const kek = await deriveKey(next, JSON.parse(store.getMeta('kdf')!) as KdfParams);
  store.transaction(() => {
    for (const row of store.all('entries')) store.update('entries', row.id, encrypt(key, decrypt(oldKey, row.blob, entryAad(row.id)), entryAad(row.id)), row.updated_at);
    for (const row of store.all('categories')) store.update('categories', row.id, encrypt(key, decrypt(oldKey, row.blob, categoryAad(row.id)), categoryAad(row.id)), row.updated_at);
    store.setMeta('wrapped_key', encrypt(kek, key, 'vaultx:dek:v1').toString('base64'));
  });
}

test('an unreleased build’s database opens, and unlocking makes it one that every version opens', async () => {
  const { file, store, vault } = unsettled();
  assert.equal(version(store), 4);
  const key = await vault.unlock(MASTER);
  tidyOnUnlock(vault, key);
  assert.equal(version(store), 3);
  const { Site, Visa } = byTitle(vault, key);
  assert.deepEqual([Site!.type, Site!.totp, Visa!.type, Visa!.details.number], ['login', 'JBSWY3DPEHPK3PXP', 'card', '4111 1111 1111 1111']);
  assert.equal(vault.readFile(key, Site!.id, Site!.attachments[0]!.id).data.toString(), 'a private file');
  assert.equal(vault.listTrash(key)[0]!.type, 'identity');
  assert.deepEqual(onDisk(store, key).map((e) => [e.title, e.type, e.kind]).sort(), [['Me', 'note', 'identity'], ['Site', 'login', undefined], ['Visa', 'note', 'card']]);
  store.close();
  const again = new Store(file);
  assert.equal(version(again), 3, 'opening it again changes nothing');
  const vault2 = new Vault(again);
  await vault2.recover(KIT, 'brand-new-secret-42-fox', { type: 'password' });
  assert.equal(vault2.listEntries(await vault2.unlock('brand-new-secret-42-fox')).length, 2, 'the emergency kit still works');
  again.close();
});

test('files and new item types survive a password change in 0.0.2, and its old emergency kit is gone', async () => {
  const { store, vault } = unsettled();
  const key = await vault.unlock(MASTER);
  tidyOnUnlock(vault, key);
  assert.ok(vault.hasRecoveryKit());
  await changePasswordIn002(store, key, 'another-secret-77-heron');
  assert.ok(!vault.hasRecoveryKit(), 'it opened the old key: using it would lose everything');
  const next = await vault.unlock('another-secret-77-heron');
  const { Site, Visa } = byTitle(vault, next);
  assert.equal(Visa!.type, 'card');
  assert.equal(vault.readFile(next, Site!.id, Site!.attachments[0]!.id).data.toString(), 'a private file');
  store.db.prepare('DELETE FROM entries WHERE id = ?').run(Site!.id); // 0.0.2 deleting it for good
  assert.equal((store.db.prepare('SELECT count(*) AS n FROM files').get() as { n: number }).n, 0);
  store.close();
});

test('opening a 0.0.2 database brings it up to date by adding only', async () => {
  const file = path.join(fs.mkdtempSync(path.join(os.tmpdir(), 'keys-versions-')), 'Keys.sqlite');
  const old = new Store(file);
  old.db.exec('DROP TABLE files; DROP TRIGGER files_follow_entry; DROP TRIGGER recovery_follows_key');
  old.close();
  const store = new Store(file);
  const names = store.db.prepare("SELECT name FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY name").all().map((r) => r.name);
  assert.deepEqual(names, ['categories', 'entries', 'files', 'files_entry', 'files_follow_entry', 'meta', 'recovery_follows_key']);
  assert.equal(version(store), 3);
  store.db.exec('PRAGMA user_version = 9');
  store.close();
  assert.deepEqual(inspectDatabase(file), { empty: false }, 'and one from a later version isn’t refused');
  new Store(file).close();
});

test('what a later version adds to an item stays when this one edits it', async () => {
  const store = new Store(':memory:');
  const vault = new Vault(store);
  const key = await vault.setup(MASTER);
  const note = sanitizeEntryInput({ type: 'note', title: 'Home' });
  const { id } = vault.createEntry(key, note);
  vault.patchEntryData(key, id, { kind: 'wifi', wifi: { ssid: 'home' } } as object);
  assert.equal(vault.updateEntry(key, id, { ...note, title: 'Home 2' }).type, 'note');
  const saved = onDisk(store, key)[0]!;
  assert.deepEqual([saved.title, saved.type, saved.kind, saved.wifi], ['Home 2', 'note', 'wifi', { ssid: 'home' }]);
  store.close();
});

test('a file’s key never leaves the server, and files from an unreleased build still open unconverted', async () => {
  const { store, vault } = unsettled();
  const key = await vault.unlock(MASTER);
  const { Site } = byTitle(vault, key);
  assert.equal(vault.readFile(key, Site!.id, Site!.attachments[0]!.id).data.toString(), 'a private file');
  const added = vault.addFile(key, Site!.id, 'two.txt', Buffer.from('two'));
  const own = added.attachments.find((a) => a.name === 'two.txt')!;
  assert.ok(own.key);
  assert.throws(() => decrypt(key, store.getFile(own.id)!.blob, fileAad(own.id)));
  assert.ok(publicEntry(added).attachments.every((a) => !('key' in a)));
  store.close();
});
