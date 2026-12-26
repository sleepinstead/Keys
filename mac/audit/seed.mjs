// Fills a scratch server with the sample vault: node seed.mjs PORT [extra logins]
// Start the server with a scratch HOME first. Never point this at a real vault.
import zlib from 'node:zlib';
const [port, extra = '0'] = process.argv.slice(2);
if (!port || port === '5174' || port === '5173') throw new Error('Use a scratch server on another port');
const base = `http://127.0.0.1:${port}`;
export const PASSWORD = 'correct horse battery staple 42';
let token = '';
const api = async (method, path, body) => {
  const r = await fetch(`${base}/api${path}`, { method, headers: { 'x-keys-request': '1', 'content-type': 'application/json', ...(token ? { 'x-keys-session': token } : {}) }, body: body === undefined ? undefined : JSON.stringify(body) });
  const v = await r.json().catch(() => null);
  if (!r.ok) throw new Error(`${method} ${path}: ${r.status} ${JSON.stringify(v)}`);
  return v;
};
// A flat 32 px PNG with a disc, so icons need no network.
const crcT = Array.from({ length: 256 }, (_, n) => { for (let k = 0; k < 8; k++) n = n & 1 ? 0xedb88320 ^ (n >>> 1) : n >>> 1; return n >>> 0; });
const crc = (b) => { let c = ~0; for (const x of b) c = crcT[(c ^ x) & 255] ^ (c >>> 8); return ~c >>> 0; };
const chunk = (t, d) => { const l = Buffer.alloc(4); l.writeUInt32BE(d.length); const b = Buffer.concat([Buffer.from(t), d]); const c = Buffer.alloc(4); c.writeUInt32BE(crc(b)); return Buffer.concat([l, b, c]); };
const png = (bg, fg) => {
  const n = 64, raw = [];
  for (let y = 0; y < n; y++) { raw.push(0); for (let x = 0; x < n; x++) { const d = Math.hypot(x - 31.5, y - 31.5) < 17; raw.push(...(d ? fg : bg), 255); } }
  const h = Buffer.alloc(13); h.writeUInt32BE(n, 0); h.writeUInt32BE(n, 4); h.set([8, 6, 0, 0, 0], 8);
  return 'data:image/png;base64,' + Buffer.concat([Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]), chunk('IHDR', h), chunk('IDAT', zlib.deflateSync(Buffer.from(raw))), chunk('IEND', Buffer.alloc(0))]).toString('base64');
};
token = (await api('POST', '/setup', { password: PASSWORD, type: 'password' })).sessionToken;
await api('PUT', '/settings', { autoLockMinutes: 60 });
const cats = {};
for (const c of await api('GET', '/categories')) cats[c.name] = c.id;
for (const [name, color] of [['Work', 'blue'], ['Personal', 'green'], ['Finance', 'amber'], ['Travel', null]]) if (!cats[name]) cats[name] = (await api('POST', '/categories', { name, color })).id;
const add = (e) => api('POST', '/entries', { username: '', password: '', url: '', notes: '', codes: '', categoryId: null, favorite: false, icon: 'none', customFields: [], ...e });
const gh = await add({ type: 'login', title: 'GitHub', username: 'sample@example.com', password: 'aB3$kd9!Lm2#Qx7', url: 'https://github.com', categoryId: cats.Work, favorite: true, icon: png([24, 24, 27], [250, 250, 250]), notes: 'Recovery email is the personal one.\nTwo-factor is on.', customFields: [{ id: 'c1', label: 'Support PIN', value: '4821', hidden: true }, { id: 'c2', label: 'Team', value: 'Platform', hidden: false }] });
await api('PUT', `/entries/${gh.id}`, { ...gh, password: 'vT8&nq4^Wz6*Rp1', baseRevision: gh.revision });
await add({ type: 'login', title: 'Amazon', username: 'sample@example.com', password: 'summer2019', url: 'https://amazon.com', categoryId: cats.Personal, icon: png([255, 153, 0], [20, 20, 20]) });
await add({ type: 'login', title: 'Apple', username: 'sample@example.com', password: 'Orchard-Velvet-Tundra-9-Lantern', url: 'https://apple.com', favorite: true });
await add({ type: 'login', title: 'Bank of Somewhere', username: 'sample.person', password: 'summer2019', url: 'https://bank.example.com', categoryId: cats.Finance });
await add({ type: 'login', title: 'Figma', username: 'design@example.com', password: 'Qm4)tR9_vB2;xK7', url: 'https://figma.com', categoryId: cats.Work, icon: png([162, 89, 255], [255, 255, 255]) });
await add({ type: 'login', title: 'Figma', username: 'design@example.com', password: 'Qm4)tR9_vB2;xK7', url: 'https://www.figma.com/login', categoryId: cats.Work });
await add({ type: 'login', title: 'Hotel Booking', username: 'sample@example.com', password: 'password1', url: 'https://hotels.example.org', categoryId: cats.Travel });
await add({ type: 'login', title: 'Netflix', username: 'family@example.com', password: 'xY7-pLm-2Qz-88w', url: 'https://netflix.com', categoryId: cats.Personal, icon: png([229, 9, 20], [255, 255, 255]) });
await add({ type: 'login', title: 'Router', username: 'admin', password: 'admin', url: 'http://192.168.1.1' });
await add({ type: 'note', title: 'Wi-Fi at the office', notes: 'Network: Office-5G\nPassword is on the whiteboard behind the door.\n\nAsk reception for the guest network.', categoryId: cats.Work });
await add({ type: 'note', title: 'Passport details', notes: 'Expires in June 2031.', categoryId: cats.Travel, favorite: true });
await add({ type: 'apiKey', title: 'Stripe test key', username: 'pk_test_51Hx', password: 'sk_test_sample_not_a_real_key_00', url: 'https://dashboard.stripe.com', categoryId: cats.Work });
await add({ type: 'recovery', title: 'GitHub recovery codes', username: 'sample@example.com', codes: 'a1b2c-3d4e5\nf6g7h-8i9j0\nk1l2m-3n4o5\np6q7r-8s9t0\nu1v2w-3x4y5\nz6a7b-8c9d0', categoryId: cats.Work });
await add({ type: 'login', title: 'Mail', username: 'sample@example.com', password: 'Tk7!wq9#Zp2^Lm', url: 'https://mail.example.com', urls: ['https://calendar.example.com'], totp: 'JBSWY3DPEHPK3PXP' });
await add({ type: 'card', title: 'Everyday card', details: { holder: 'Sample Person', number: '4242 4242 4242 4242', expiry: '08/29', cvv: '123' }, categoryId: cats.Finance });
await add({ type: 'identity', title: 'Home', details: { firstName: 'Sample', lastName: 'Person', email: 'sample@example.com', phone: '+44 20 7946 0000', address: '1 Example Street', city: 'London', postcode: 'EC1A 1BB', country: 'United Kingdom' } });
const old = await add({ type: 'login', title: 'Old forum', username: 'sample', password: 'forum-pass-77', url: 'https://forum.example.net' });
const old2 = await add({ type: 'note', title: 'Shopping list', notes: 'Milk' });
await api('POST', '/entries/delete', { ids: [old.id, old2.id] }).catch(async () => { for (const e of [old, old2]) await api('DELETE', `/entries/${e.id}`); });
for (let i = 0; i < +extra; i++) await add({ type: 'login', title: `${'ABCDEFGHIJKLMNOPQRSTUVWXYZ'[i % 26]} site ${i}`, username: `user${i}@example.com`, password: `pw-${i}-Zk3!x${i * 7919}`, url: `https://site${i}.example.com`, categoryId: Object.values(cats)[i % 4] });
await api('POST', '/lock');
console.log('seeded', (Object.keys(cats)).join(', '));
