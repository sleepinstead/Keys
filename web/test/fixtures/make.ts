// Writes the import fixtures both test suites read (web/test and mac/server/tests). Run once: node test/fixtures/make.ts
import fs from 'node:fs';
import zlib from 'node:zlib';
import '../../server/importers.ts'; // sets up Argon2 for kdbxweb
import * as kdbx from 'kdbxweb';

const here = new URL('.', import.meta.url);
export const KDBX_PASSWORD = 'fixture-password';

for (const version of [3, 4] as const) {
  const db = kdbx.Kdbx.create(new kdbx.Credentials(kdbx.ProtectedValue.fromString(KDBX_PASSWORD)), 'Fixture');
  if (version === 3) db.setVersion(3);
  else db.setKdf(kdbx.Consts.KdfId.Argon2id);
  const group = db.createGroup(db.getDefaultGroup(), 'Servers');
  const e = db.createEntry(group);
  e.fields.set('Title', 'Router');
  e.fields.set('UserName', 'admin');
  e.fields.set('URL', 'https://router.example');
  e.fields.set('Notes', 'Line one\nLine <two> & três');
  e.fields.set('Password', kdbx.ProtectedValue.fromString('old-pass'));
  e.pushHistory();
  e.fields.set('Password', kdbx.ProtectedValue.fromString('n€w-pass'));
  e.fields.set('otp', kdbx.ProtectedValue.fromString('otpauth://totp/Router?secret=JBSWY3DPEHPK3PXP&period=30&digits=6'));
  e.fields.set('KP2A_URL_1', 'https://router2.example');
  e.fields.set('Serial', kdbx.ProtectedValue.fromString('SN-1'));
  e.fields.set('Room', 'Attic');
  e.binaries.set('hello.txt', await db.createBinary(new TextEncoder().encode('hello file').buffer as ArrayBuffer));
  const gone = db.createEntry(db.getDefaultGroup());
  gone.fields.set('Title', 'In the bin');
  db.remove(gone);
  fs.writeFileSync(new URL(`keepass${version}.kdbx`, here), Buffer.from(await db.save()));
}

function zip(files: Record<string, string>): Buffer {
  const parts: Buffer[] = [];
  const index: Buffer[] = [];
  let at = 0;
  for (const [name, text] of Object.entries(files)) {
    const data = Buffer.from(text);
    const packed = zlib.deflateRawSync(data);
    const local = Buffer.alloc(30);
    local.writeUInt32LE(0x04034b50, 0);
    local.writeUInt16LE(20, 4);
    local.writeUInt16LE(8, 8);
    local.writeUInt32LE(zlib.crc32(data), 14);
    local.writeUInt32LE(packed.length, 18);
    local.writeUInt32LE(data.length, 22);
    local.writeUInt16LE(name.length, 26);
    const central = Buffer.alloc(46);
    central.writeUInt32LE(0x02014b50, 0);
    central.writeUInt16LE(8, 10);
    central.writeUInt32LE(zlib.crc32(data), 16);
    central.writeUInt32LE(packed.length, 20);
    central.writeUInt32LE(data.length, 24);
    central.writeUInt16LE(name.length, 28);
    central.writeUInt32LE(at, 42);
    parts.push(local, Buffer.from(name), packed);
    index.push(central, Buffer.from(name));
    at += 30 + name.length + packed.length;
  }
  const directory = Buffer.concat(index);
  const end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50, 0);
  end.writeUInt16LE(index.length / 2, 10);
  end.writeUInt32LE(directory.length, 12);
  end.writeUInt32LE(at, 16);
  return Buffer.concat([...parts, directory, end]);
}

const item = (categoryUuid: string, title: string, details: object, overview: object = {}) => ({
  uuid: title, favIndex: title === 'Shop' ? 1 : 0, createdAt: 1700000000, updatedAt: 1700000000, state: 'active', categoryUuid, details, overview: { title, ...overview },
});
const data = {
  accounts: [{ attrs: {}, vaults: [{ attrs: { name: 'Home' }, items: [
    item('001', 'Shop', {
      loginFields: [{ value: 'ana', name: 'username', fieldType: 'T', designation: 'username' }, { value: 'pw-1', name: 'password', fieldType: 'P', designation: 'password' }],
      notesPlain: 'note',
      sections: [{ title: '', fields: [
        { title: 'one-time password', id: 'TOTP_1', value: { totp: 'otpauth://totp/Shop?secret=JBSWY3DPEHPK3PXP' } },
        { title: 'hint', id: 'x', value: { concealed: 'blue' } },
      ] }],
      passwordHistory: [{ value: 'pw-0', time: 1690000000 }],
    }, { url: 'https://shop.example', urls: [{ url: 'https://shop.example' }, { url: 'https://pay.shop.example' }] }),
    item('002', 'Visa', { sections: [{ fields: [
      { title: 'cardholder name', id: 'cardholder', value: { string: 'Ana Lima' } }, { title: 'number', id: 'ccnum', value: { creditCardNumber: '4111111111111111' } },
      { title: 'verification number', id: 'cvv', value: { concealed: '123' } }, { title: 'expiry date', id: 'expiry', value: { monthYear: 202811 } }, { title: 'PIN', id: 'pin', value: { concealed: '9876' } },
    ] }] }),
    item('004', 'Me', { sections: [{ fields: [
      { title: 'first name', id: 'firstname', value: { string: 'Ana' } }, { title: 'address', id: 'address', value: { address: { street: 'Rua 1', city: 'Lisboa', zip: '1000', state: '', country: 'pt' } } },
      { title: 'email', id: 'email', value: { email: { email_address: 'ana@example.com' } } },
    ] }] }),
    item('006', 'Paper', { documentAttributes: { fileName: 'scan.txt', documentId: 'doc1', decryptedSize: 4 } }),
    { ...item('001', 'Trashed', {}), state: 'deleted' },
  ] }] }],
};
fs.writeFileSync(new URL('onepassword.1pux', here), zip({ 'export.attributes': '{"version":3}', 'export.data': JSON.stringify(data), 'files/doc1__scan.txt': 'scan' }));
