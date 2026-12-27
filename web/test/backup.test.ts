import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Store } from '../server/db.ts';
import { exportVault, importVault, parseCsv } from '../server/importExport.ts';
import { sanitizeEntryInput } from '../server/validate.ts';
import { Vault } from '../server/vault.ts';

const MASTER = 'violet-anchor-tundra-58-quill';
const fresh = async () => {
  const store = new Store(':memory:');
  const vault = new Vault(store);
  return { store, vault, key: await vault.setup(MASTER) };
};
// About the size of a real website icon.
const icon = (seed: string) => `data:image/png;base64,${Buffer.alloc(8000, seed).toString('base64')}`;

test('backups store each distinct icon once and restore every item’s icon', async () => {
  const a = await fresh();
  const github = icon('g');
  const mail = icon('m');
  for (let i = 0; i < 20; i++) a.vault.createEntry(a.key, sanitizeEntryInput({ type: 'login', title: `GitHub ${i}`, username: `me${i}`, password: 'p', icon: github }));
  a.vault.createEntry(a.key, sanitizeEntryInput({ type: 'login', title: 'Mail', password: 'q', icon: mail }));
  a.vault.createEntry(a.key, sanitizeEntryInput({ type: 'note', title: 'Plain', notes: 'n' }));
  a.vault.createEntry(a.key, sanitizeEntryInput({ type: 'login', title: 'Picked', password: 'r', icon: 'none' }));

  const plain = await exportVault(a.vault, a.key, 'json');
  const json = JSON.parse(plain.content);
  assert.equal(json.version, 2);
  assert.equal(json.icons.length, 3);
  assert.ok(json.entries.every((e: { icon?: string }) => e.icon === undefined));
  assert.ok(plain.content.length < 2 * (github.length + mail.length), `one copy of each icon (${plain.content.length} chars)`);
  const encrypted = await exportVault(a.vault, a.key, 'encrypted', 'export-password-1');
  assert.ok(encrypted.content.length < 3 * (github.length + mail.length));

  for (const [file, password] of [[plain.content, undefined], [encrypted.content, 'export-password-1']] as const) {
    const b = await fresh();
    const result = await importVault(b.vault, () => b.key, file, password);
    assert.equal(result.imported, 23);
    const byTitle = new Map(b.vault.listEntries(b.key).map((e) => [e.title, e.icon]));
    assert.equal(byTitle.get('GitHub 7'), github);
    assert.equal(byTitle.get('Mail'), mail);
    assert.equal(byTitle.get('Picked'), 'none');
    assert.equal(byTitle.get('Plain'), '');
    b.store.close();
  }
  a.store.close();
});

test('version 1 backups (an icon inside each item) still import, and bad icon references are ignored', async () => {
  const b = await fresh();
  const github = icon('g');
  const v1 = {
    format: 'keys-plain',
    version: 1,
    categories: [],
    entries: [
      { type: 'login', title: 'Old', username: '', password: 'p', url: '', notes: '', codes: '', category: null, favorite: false, icon: github, customFields: [] },
      { type: 'login', title: 'Dangling', username: '', password: 'q', url: '', notes: '', codes: '', category: null, favorite: false, iconRef: 9, customFields: [] },
    ],
  };
  assert.equal((await importVault(b.vault, () => b.key, JSON.stringify(v1))).imported, 2);
  const byTitle = new Map(b.vault.listEntries(b.key).map((e) => [e.title, e.icon]));
  assert.equal(byTitle.get('Old'), github);
  assert.equal(byTitle.get('Dangling'), '');
  b.store.close();
});

test('an export can include only some kinds of item', async () => {
  const a = new Vault(new Store(':memory:'));
  const key = await a.setup('violet-anchor-tundra-58-quill');
  a.createEntry(key, sanitizeEntryInput({ type: 'login', title: 'GitHub', password: 'p' }));
  a.createEntry(key, sanitizeEntryInput({ type: 'apiKey', title: 'Stripe', password: 'sk' }));
  a.createEntry(key, sanitizeEntryInput({ type: 'note', title: 'Wi-Fi', notes: 'x' }));
  const file = await exportVault(a, key, 'json', undefined, ['login', 'apiKey']);
  assert.match(file.filename, /-login-apiKey-UNENCRYPTED\.json$/);
  const b = new Vault(new Store(':memory:'));
  const other = await b.setup('violet-anchor-tundra-58-quill');
  await importVault(b, () => other, file.content);
  assert.deepEqual(b.listEntries(other).map((e) => e.type).sort(), ['apiKey', 'login']);
  await assert.rejects(exportVault(a, key, 'csv', undefined, ['recovery']), /no items/);
});

test('a backup restores same-name notes and recovery items without dropping their distinct contents', async () => {
  const a = await fresh();
  const b = await fresh();
  try {
    for (const notes of ['first note', 'second note']) {
      a.vault.createEntry(a.key, sanitizeEntryInput({ type: 'note', title: 'Personal', notes }));
    }
    for (const codes of ['first recovery code', 'second recovery code']) {
      a.vault.createEntry(a.key, sanitizeEntryInput({ type: 'recovery', title: 'Service', codes }));
    }
    for (const value of ['first answer', 'second answer']) {
      a.vault.createEntry(a.key, sanitizeEntryInput({
        type: 'login', title: 'Same login', username: 'same user', password: 'same password',
        customFields: [{ label: 'Answer', value, hidden: true }],
      }));
    }
    const file = await exportVault(a.vault, a.key, 'json');
    assert.equal((await importVault(b.vault, () => b.key, file.content)).imported, 6);
    assert.equal((await importVault(b.vault, () => b.key, file.content)).skipped, 6);
  } finally {
    a.store.close();
    b.store.close();
  }
});

test('CSV keeps literal quotes inside unquoted fields and checks the last column', () => {
  assert.deepEqual(parseCsv('name,password\nExample,p"ass\n'), [['name', 'password'], ['Example', 'p"ass']]);
  assert.throws(() => parseCsv(Array(201).fill('x').join(',')), /too many columns/i);
});

test('native backups preserve distinct records with the same body and keep folder colors', async () => {
  const a = await fresh();
  const b = await fresh();
  try {
    const folder = a.vault.createCategory(a.key, 'Fixtures');
    a.vault.updateCategory(a.key, folder.id, { color: 'blue' });
    const input = sanitizeEntryInput({ type: 'login', title: 'Example', password: 'fixture current password' });
    const first = a.vault.createEntry(a.key, input, { history: [{ password: 'previous fixture 1', changedAt: 1 }] });
    const second = a.vault.createEntry(a.key, { ...input, categoryId: folder.id }, { history: [{ password: 'previous fixture 2', changedAt: 2 }] });
    const password = 'fixture backup file password';
    const file = await exportVault(a.vault, a.key, 'encrypted', password);
    assert.equal((await importVault(b.vault, () => b.key, file.content, password)).imported, 2);
    const restored = b.vault.listCategories(b.key).find((c) => c.name === 'Fixtures')!;
    assert.equal(restored.color, 'blue');
    assert.deepEqual(b.vault.getEntry(b.key, first.id).history, first.history);
    assert.equal(b.vault.getEntry(b.key, second.id).categoryId, restored.id);
    assert.deepEqual(b.vault.getEntry(b.key, second.id).history, second.history);
    assert.equal((await importVault(b.vault, () => b.key, file.content, password)).skipped, 2);
  } finally {
    a.store.close();
    b.store.close();
  }
});

test('Bitwarden: a two-factor key Keys can’t read is kept as a hidden field, unknown items are reported', async () => {
  const { vault, store, key } = await fresh();
  try {
    const file = JSON.stringify({ items: [
      { type: 1, name: 'Example', login: { password: 'fixture password', totp: 'otpauth://hotp/x?secret=ABC' } },
      { type: 9, name: 'From the future' },
    ] });
    const result = await importVault(vault, () => key, file);
    assert.equal(result.imported, 1);
    assert.equal(result.unsupported, 1);
    const [{ label, value, hidden }] = vault.listEntries(key)[0]!.customFields as [{ label: string; value: string; hidden: boolean }];
    assert.deepEqual({ label, value, hidden }, { label: 'Two-factor key', value: 'otpauth://hotp/x?secret=ABC', hidden: true });
  } finally {
    store.close();
  }
});

test('an item with something too long in it is named, not counted as already there', async () => {
  const { vault, store, key } = await fresh();
  try {
    const csv = `name,url,username,password\nLong,https://a.example/${'x'.repeat(2100)},ana,pw\nFine,https://b.example,ana,pw\nFine,https://b.example,ana,pw\n`;
    const r = await importVault(vault, () => key, csv);
    assert.deepEqual([r.imported, r.skipped, r.rejected], [1, 1, ['Long']]);
  } finally {
    store.close();
  }
});

test('malformed and encrypted Bitwarden files return readable import errors', async () => {
  const { vault, store, key } = await fresh();
  try {
    await assert.rejects(
      importVault(vault, () => key, JSON.stringify({ encrypted: true, passwordProtected: true, data: 'encrypted' })),
      /Encrypted Bitwarden exports/,
    );
    await assert.rejects(
      importVault(vault, () => key, JSON.stringify({ encrypted: false, folders: {}, items: [null] })),
      /invalid Bitwarden format/i,
    );
    assert.equal(vault.listEntries(key).length, 0);
  } finally {
    store.close();
  }
});
