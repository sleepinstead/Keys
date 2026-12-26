/**
 * Two-factor codes (RFC 6238). `raw` is what a site shows when 2FA is set up: an otpauth:// link,
 * a steam:// link, or the bare base32 key. Same rules as mac/server/src/totp.rs.
 */
export interface TotpSpec {
  secret: Uint8Array<ArrayBuffer>;
  algorithm: 'SHA-1' | 'SHA-256' | 'SHA-512';
  digits: number;
  period: number;
  steam: boolean;
}

const BASE32 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';
const STEAM = '23456789BCDFGHJKMNPQRTVWXY';

function base32(text: string): Uint8Array<ArrayBuffer> | null {
  const clean = text.replace(/[\s-]/g, '').replace(/=+$/, '').toUpperCase();
  if (!/^[A-Z2-7]{8,}$/.test(clean)) return null;
  const out = new Uint8Array(Math.floor((clean.length * 5) / 8));
  let bits = 0;
  let value = 0;
  let at = 0;
  for (const c of clean) {
    value = ((value << 5) | BASE32.indexOf(c)) & 0xffff;
    bits += 5;
    if (bits >= 8) {
      bits -= 8;
      out[at++] = (value >>> bits) & 0xff;
    }
  }
  return out;
}

export function parseTotp(raw: string): TotpSpec | null {
  const text = raw.trim();
  if (/^steam:\/\//i.test(text)) {
    const secret = base32(text.slice(8));
    return secret && { secret, algorithm: 'SHA-1', digits: 5, period: 30, steam: true };
  }
  if (!/^otpauth:/i.test(text)) {
    const secret = base32(text);
    return secret && { secret, algorithm: 'SHA-1', digits: 6, period: 30, steam: false };
  }
  if (!/^otpauth:\/\/totp\//i.test(text)) return null; // counter-based keys can't be shown without a counter
  const at = text.indexOf('?');
  if (at < 0) return null;
  const q = new URLSearchParams(text.slice(at + 1).split('#')[0]);
  const secret = base32(q.get('secret') ?? '');
  const algorithm = ({ SHA1: 'SHA-1', SHA256: 'SHA-256', SHA512: 'SHA-512' } as const)[(q.get('algorithm') ?? 'SHA1').toUpperCase().replace('-', '') as 'SHA1'];
  const digits = Number(q.get('digits') ?? 6);
  const period = Number(q.get('period') ?? 30);
  if (!secret || !algorithm || !Number.isInteger(digits) || digits < 6 || digits > 8 || !Number.isInteger(period) || period < 5 || period > 300) return null;
  return { secret, algorithm, digits, period, steam: (q.get('issuer') ?? '').toLowerCase() === 'steam' && digits === 5 };
}

export async function totpCode(spec: TotpSpec, now = Date.now()): Promise<string> {
  const counter = new DataView(new ArrayBuffer(8));
  const step = Math.floor(now / 1000 / spec.period);
  counter.setUint32(0, Math.floor(step / 2 ** 32));
  counter.setUint32(4, step >>> 0);
  const key = await crypto.subtle.importKey('raw', spec.secret, { name: 'HMAC', hash: spec.algorithm }, false, ['sign']);
  const mac = new Uint8Array(await crypto.subtle.sign('HMAC', key, counter));
  const offset = mac[mac.length - 1]! & 0xf;
  let value = new DataView(mac.buffer).getUint32(offset) & 0x7fffffff;
  if (!spec.steam) return String(value % 10 ** spec.digits).padStart(spec.digits, '0');
  let out = '';
  for (let i = 0; i < 5; i++) {
    out += STEAM[value % STEAM.length];
    value = Math.floor(value / STEAM.length);
  }
  return out;
}

/** The code for a saved key right now, or null when there is none (or it can't be read). */
export async function codeFor(raw: string, now = Date.now()): Promise<string | null> {
  const spec = raw ? parseTotp(raw) : null;
  return spec ? totpCode(spec, now) : null;
}
