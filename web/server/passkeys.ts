import crypto from 'node:crypto';
import { getPublicSuffix } from 'tldts';
import { HttpError } from './validate.ts';
import type { Passkey } from '../shared/types.ts';

/**
 * Passkeys (WebAuthn, ES256) kept in a login. The site only ever gets a public key and signatures
 * for its own address: the private key stays in the vault. Same bytes as mac/server/src/passkeys.rs.
 */

/** User present, user verified (Keys had to be unlocked), and kept in a synced vault rather than one device. */
const FLAGS = 0x01 | 0x04 | 0x08 | 0x10;
const WITH_KEY = 0x40;

const sha256 = (data: string | Buffer) => crypto.createHash('sha256').update(data).digest();

/** The page's origin, once it's certain this page may use passkeys of `rpId`. */
export function originFor(pageUrl: string, rpId: string): string {
  let url: URL;
  try {
    url = new URL(pageUrl);
  } catch {
    throw new HttpError(400, 'Only websites can use passkeys');
  }
  const host = url.hostname.toLowerCase();
  const secure = url.protocol === 'https:' || (url.protocol === 'http:' && host === 'localhost');
  const shared = rpId !== 'localhost' && (!rpId.includes('.') || getPublicSuffix(rpId, { allowPrivateDomains: true }) === rpId);
  if (!secure || shared || (host !== rpId && !host.endsWith(`.${rpId}`))) throw new HttpError(403, 'That passkey isn’t for this site', 'WRONG_SITE');
  return url.origin;
}

function clientData(type: 'webauthn.create' | 'webauthn.get', challenge: string, origin: string): Buffer {
  if (!/^[A-Za-z0-9_-]{1,4096}$/.test(challenge)) throw new HttpError(400, 'Invalid passkey request');
  return Buffer.from(JSON.stringify({ type, challenge, origin, crossOrigin: false }));
}

const authData = (rpId: string, flags: number, rest: Buffer = Buffer.alloc(0)) => Buffer.concat([sha256(rpId), Buffer.from([flags, 0, 0, 0, 0]), rest]);

export interface NewPasskey {
  rpId: string;
  userHandle: string;
  userName: string;
  userDisplayName: string;
}

export function createPasskey(input: NewPasskey, challenge: string, origin: string) {
  const { privateKey, publicKey } = crypto.generateKeyPairSync('ec', { namedCurve: 'P-256' });
  const credentialId = crypto.randomBytes(16);
  const jwk = publicKey.export({ format: 'jwk' });
  const [x, y] = [Buffer.from(jwk.x!, 'base64url'), Buffer.from(jwk.y!, 'base64url')];
  // COSE key: {1: 2 (EC2), 3: -7 (ES256), -1: 1 (P-256), -2: x, -3: y}
  const cose = Buffer.concat([Buffer.from('a5010203262001215820', 'hex'), x, Buffer.from('225820', 'hex'), y]);
  const data = authData(input.rpId, FLAGS | WITH_KEY, Buffer.concat([Buffer.alloc(16), Buffer.from([0, credentialId.length]), credentialId, cose]));
  // CBOR: {"fmt": "none", "attStmt": {}, "authData": data}
  const attestation = Buffer.concat([Buffer.from('a363666d74646e6f6e656761747453746d74a068617574684461746158', 'hex'), Buffer.from([data.length]), data]);
  const passkey: Passkey = {
    credentialId: credentialId.toString('base64url'),
    ...input,
    privateKey: privateKey.export({ format: 'der', type: 'pkcs8' }).toString('base64'),
    createdAt: Date.now(),
  };
  return {
    passkey,
    response: {
      credentialId: passkey.credentialId,
      clientDataJSON: clientData('webauthn.create', challenge, origin).toString('base64url'),
      attestationObject: attestation.toString('base64url'),
      authenticatorData: data.toString('base64url'),
      publicKey: publicKey.export({ format: 'der', type: 'spki' }).toString('base64url'),
    },
  };
}

export function signWith(passkey: Passkey, challenge: string, origin: string) {
  const client = clientData('webauthn.get', challenge, origin);
  const data = authData(passkey.rpId, FLAGS);
  const key = crypto.createPrivateKey({ key: Buffer.from(passkey.privateKey, 'base64'), format: 'der', type: 'pkcs8' });
  return {
    credentialId: passkey.credentialId,
    clientDataJSON: client.toString('base64url'),
    authenticatorData: data.toString('base64url'),
    signature: crypto.sign('sha256', Buffer.concat([data, sha256(client)]), key).toString('base64url'),
    userHandle: passkey.userHandle,
  };
}
