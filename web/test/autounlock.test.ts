import { afterEach, beforeEach, test } from 'node:test';
import assert from 'node:assert/strict';
import path from 'node:path';
import type { AddressInfo } from 'node:net';
import type { Server } from 'node:http';
import { createApp } from '../server/app.ts';

const MASTER = 'violet-anchor-tundra-58-quill';
const NEXT = 'saffron-glacier-orbit-91-harp';
let server: Server;
let base: string;
let ctx: ReturnType<typeof createApp>;
let token = '';

async function call(method: string, url: string, body?: unknown) {
  const res = await fetch(base + url, {
    method,
    headers: { 'content-type': 'application/json', 'x-keys-request': '1', ...(token ? { 'x-keys-session': token } : {}) },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  const text = await res.text();
  const parsed = text ? JSON.parse(text) : null;
  if (parsed?.sessionToken) token = parsed.sessionToken;
  if (url === '/lock') token = '';
  return { status: res.status, body: parsed };
}

beforeEach(async () => {
  token = '';
  ctx = createApp({ dbFile: ':memory:', allowedOrigins: [], fetchRange: async () => 'AAAA:0' });
  await new Promise<void>((resolve) => {
    server = ctx.app.listen(0, '127.0.0.1', () => resolve());
  });
  base = `http://127.0.0.1:${(server.address() as AddressInfo).port}/api`;
});

afterEach(() => {
  ctx.sessions.dispose();
  server.close();
  ctx.store.close();
});

test('no credential is explicit, survives a database move, and can be replaced with a password', async () => {
  assert.equal((await call('POST', '/setup', {})).status, 400);
  const setup = await call('POST', '/setup', { type: 'none' });
  assert.equal(setup.status, 200);
  assert.deepEqual(setup.body.credential, { type: 'none' });
  const entry = await call('POST', '/entries', { type: 'login', title: 'Example', password: 'saved-secret' });
  assert.equal(entry.status, 201);
  const id = entry.body.id;

  await call('POST', '/lock');
  assert.equal((await call('GET', '/entries')).status, 401);
  assert.equal((await call('POST', '/storage/default')).status, 401);
  assert.equal((await call('POST', '/account/change-password', { next: MASTER })).status, 401);
  assert.equal((await call('POST', '/unlock')).status, 200);
  assert.equal((await call('GET', `/entries/${id}`)).body.password, 'saved-secret');

  assert.equal((await call('POST', '/export', { format: 'encrypted' })).body.code, 'NEEDS_EXPORT_PASSWORD');
  assert.equal((await call('POST', '/export', { format: 'encrypted', exportPassword: 'short' })).status, 400);
  assert.equal((await call('POST', '/export', { format: 'encrypted', exportPassword: MASTER })).status, 200);
  assert.equal((await call('POST', '/export', { format: 'json' })).status, 200);

  const file = path.join(process.env.HOME!, 'moved-without-credential.sqlite');
  assert.equal((await call('POST', '/storage/move', { path: file })).status, 200);
  await call('POST', '/lock');
  assert.equal((await call('POST', '/unlock')).body.credential.type, 'none');
  assert.equal((await call('GET', `/entries/${id}`)).body.password, 'saved-secret');

  assert.equal((await call('POST', '/account/change-password', { next: MASTER })).status, 200);
  await call('POST', '/lock');
  assert.equal((await call('POST', '/unlock')).status, 400);
  assert.equal((await call('POST', '/unlock', { password: MASTER })).status, 200);
  assert.equal((await call('GET', `/entries/${id}`)).body.password, 'saved-secret');

  assert.equal((await call('POST', '/account/change-password', { type: 'none' })).status, 400);
  assert.equal((await call('POST', '/auto-unlock', { current: MASTER })).status, 200);
  assert.equal((await call('POST', '/account/change-password', { type: 'none', current: MASTER })).status, 200);
  await call('POST', '/lock');
  assert.equal((await call('GET', '/status')).body.autoUnlock, false);
  assert.equal((await call('POST', '/unlock/auto')).status, 401);
  assert.equal((await call('POST', '/unlock')).status, 200);
  assert.equal((await call('GET', `/entries/${id}`)).body.password, 'saved-secret');
  assert.equal((await call('DELETE', `/entries/${id}`)).status, 200);
  assert.equal((await call('POST', '/trash/purge', { ids: [id] })).body.purged, 1);
  assert.equal((await call('POST', '/storage/wipe')).body.initialized, false);
});

test('opening without a password: off by default, needs the password to turn on, survives a password change', async () => {
  assert.equal((await call('POST', '/setup', { password: MASTER })).status, 200);
  assert.equal((await call('GET', '/status')).body.autoUnlock, false);

  await call('POST', '/lock');
  assert.equal((await call('POST', '/unlock/auto')).status, 401, 'refused while off');
  assert.equal((await call('POST', '/auto-unlock', { current: MASTER })).status, 401, 'needs a session');

  await call('POST', '/unlock', { password: MASTER });
  assert.equal((await call('POST', '/auto-unlock', { current: 'wrong-password-here' })).status, 401);
  const on = await call('POST', '/auto-unlock', { current: MASTER });
  assert.equal(on.status, 200);
  assert.equal(on.body.autoUnlock, true);

  await call('POST', '/lock');
  const opened = await call('POST', '/unlock/auto');
  assert.equal(opened.status, 200);
  assert.equal(opened.body.unlocked, true);
  assert.equal((await call('GET', '/entries')).status, 200);

  const file = path.join(process.env.HOME!, 'moved-with-auto-unlock.sqlite');
  const moved = await call('POST', '/storage/move', { path: file, current: MASTER });
  assert.equal(moved.status, 200);
  assert.equal(moved.body.autoUnlock, true);
  await call('POST', '/lock');
  assert.equal((await call('POST', '/unlock/auto')).status, 200);

  // A new password re-files the saved key under the new one.
  assert.equal((await call('POST', '/account/change-password', { current: MASTER, next: NEXT })).status, 200);
  await call('POST', '/lock');
  assert.equal((await call('POST', '/unlock/auto')).status, 200);

  const off = await call('DELETE', '/auto-unlock');
  assert.equal(off.body.autoUnlock, false);
  await call('POST', '/lock');
  assert.equal((await call('POST', '/unlock/auto')).status, 401);
});

test('a lock from an old app tab does not lock a newer session', async () => {
  const original = (await call('POST', '/setup', { password: MASTER })).body.sessionToken;
  const replacement = (await call('POST', '/unlock', { password: MASTER })).body.sessionToken;
  token = original;
  assert.equal((await call('POST', '/lock')).status, 200);
  token = replacement;
  assert.equal((await call('GET', '/status')).body.unlocked, true);
  assert.equal((await call('POST', '/lock')).status, 200);
  assert.equal((await call('GET', '/status')).body.unlocked, false);
});
