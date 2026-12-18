//! The same primitives as web/server/crypto.ts, byte for byte:
//! Argon2id (v1.3) over the NFKC password, and AES-256-GCM blobs laid out as
//! version(1) | nonce(12) | tag(16) | ciphertext, authenticated with a context string (AAD).

use aes_gcm::aead::{Aead, KeyInit, Payload};
use aes_gcm::{Aes256Gcm, Nonce};
use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD};
use base64::Engine;
use rand::RngCore;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use unicode_normalization::UnicodeNormalization;
use zeroize::{Zeroize, Zeroizing};

pub const KEY_BYTES: usize = 32;
const NONCE_BYTES: usize = 12;
const TAG_BYTES: usize = 16;
const FORMAT_VERSION: u8 = 1;

/// A vault key, wiped from memory when dropped.
pub type Key = Zeroizing<Vec<u8>>;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct KdfParams {
    pub algorithm: String,
    /// KiB
    pub memory: u32,
    pub passes: u32,
    pub parallelism: u32,
    /// base64
    pub salt: String,
}

/// 128 MiB, 3 passes, 4 lanes.
pub const DEFAULT_KDF: (u32, u32, u32) = (131072, 3, 4);
/// PIN vaults: 512 MiB, 6 passes.
pub const PIN_KDF: (u32, u32, u32) = (524288, 6, 4);

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum KdfKind {
    Password,
    Pin,
}

pub fn new_kdf_params(kind: KdfKind) -> KdfParams {
    let (memory, passes, parallelism) = if kind == KdfKind::Pin { PIN_KDF } else { DEFAULT_KDF };
    KdfParams { algorithm: "argon2id".into(), memory, passes, parallelism, salt: STANDARD.encode(random_bytes(16)) }
}

/// KDF settings come from files the user opens, so they're bounded.
pub fn kdf_from_value(raw: &serde_json::Value) -> Option<KdfParams> {
    let o = raw.as_object()?;
    if o.get("algorithm")?.as_str()? != "argon2id" {
        return None;
    }
    let int = |k: &str, lo: u64, hi: u64| -> Option<u32> {
        let v = o.get(k)?;
        let n = v.as_u64().or_else(|| v.as_f64().filter(|f| f.fract() == 0.0 && *f >= 0.0).map(|f| f as u64))?;
        (lo..=hi).contains(&n).then_some(n as u32)
    };
    let memory = int("memory", 8192, 1_048_576)?;
    let passes = int("passes", 1, 10)?;
    let parallelism = int("parallelism", 1, 16)?;
    let salt = o.get("salt")?.as_str()?;
    let n = crate::util::js_len(salt);
    if !(16..=128).contains(&n) {
        return None;
    }
    Some(KdfParams { algorithm: "argon2id".into(), memory, passes, parallelism, salt: salt.to_string() })
}

/// Node's base64 decoder is lenient (ignores bad characters, accepts missing padding); so is this.
pub fn b64_lenient(text: &str) -> Vec<u8> {
    let cleaned: String = text
        .chars()
        .map(|c| match c {
            '-' => '+',
            '_' => '/',
            c => c,
        })
        .filter(|c| c.is_ascii_alphanumeric() || *c == '+' || *c == '/')
        .collect();
    let trimmed_len = cleaned.len() - cleaned.len() % 4;
    let rest = &cleaned[trimmed_len..];
    let mut out = base64::engine::general_purpose::STANDARD_NO_PAD.decode(&cleaned[..trimmed_len]).unwrap_or_default();
    if rest.len() >= 2 {
        if let Ok(tail) = base64::engine::general_purpose::STANDARD_NO_PAD.decode(rest) {
            out.extend(tail);
        }
    }
    out
}

/// Derives a 256-bit key. Slow on purpose: call it off the async runtime (spawn_blocking).
pub fn derive_key(password: &str, params: &KdfParams) -> Result<Key, crate::error::HttpError> {
    if params.algorithm != "argon2id" {
        return Err(crate::error::HttpError::new(400, "Unsupported KDF"));
    }
    let mut message: Vec<u8> = password.nfkc().collect::<String>().into_bytes();
    let salt = b64_lenient(&params.salt);
    let argon_params = argon2::Params::new(params.memory, params.passes, params.parallelism, Some(KEY_BYTES))
        .map_err(|_| crate::error::HttpError::new(400, "This database has invalid key settings"))?;
    let argon = argon2::Argon2::new(argon2::Algorithm::Argon2id, argon2::Version::V0x13, argon_params);
    let mut out = Zeroizing::new(vec![0u8; KEY_BYTES]);
    let result = argon.hash_password_into(&message, &salt, &mut out);
    message.zeroize();
    result.map_err(|_| crate::error::HttpError::new(400, "This database has invalid key settings"))?;
    Ok(out)
}

#[derive(Debug, Clone, Copy)]
pub struct DecryptionError;
#[derive(Debug, Clone, Copy)]
pub struct KeyWiped;

impl From<KeyWiped> for DecryptionError {
    fn from(_: KeyWiped) -> Self {
        DecryptionError
    }
}

fn assert_live(key: &[u8]) -> Result<(), KeyWiped> {
    if key.len() != KEY_BYTES || key.iter().all(|b| *b == 0) {
        return Err(KeyWiped);
    }
    Ok(())
}

pub fn encrypt(key: &[u8], plaintext: &[u8], aad: &str) -> Result<Vec<u8>, KeyWiped> {
    assert_live(key)?;
    let cipher = Aes256Gcm::new_from_slice(key).map_err(|_| KeyWiped)?;
    let nonce = random_bytes(NONCE_BYTES);
    let sealed = cipher
        .encrypt(Nonce::from_slice(&nonce), Payload { msg: plaintext, aad: aad.as_bytes() })
        .map_err(|_| KeyWiped)?;
    // aes-gcm appends the tag; the file format puts it before the ciphertext.
    let (ct, tag) = sealed.split_at(sealed.len() - TAG_BYTES);
    let mut out = Vec::with_capacity(1 + NONCE_BYTES + sealed.len());
    out.push(FORMAT_VERSION);
    out.extend_from_slice(&nonce);
    out.extend_from_slice(tag);
    out.extend_from_slice(ct);
    Ok(out)
}

pub enum DecryptFail {
    Wiped,
    Bad,
}

pub fn decrypt(key: &[u8], blob: &[u8], aad: &str) -> Result<Zeroizing<Vec<u8>>, DecryptionError> {
    assert_live(key)?;
    if blob.len() < 1 + NONCE_BYTES + TAG_BYTES || blob[0] != FORMAT_VERSION {
        return Err(DecryptionError);
    }
    let nonce = &blob[1..1 + NONCE_BYTES];
    let tag = &blob[1 + NONCE_BYTES..1 + NONCE_BYTES + TAG_BYTES];
    let ct = &blob[1 + NONCE_BYTES + TAG_BYTES..];
    let mut joined = Vec::with_capacity(ct.len() + TAG_BYTES);
    joined.extend_from_slice(ct);
    joined.extend_from_slice(tag);
    let cipher = Aes256Gcm::new_from_slice(key).map_err(|_| DecryptionError)?;
    let plain = cipher
        .decrypt(Nonce::from_slice(nonce), Payload { msg: &joined, aad: aad.as_bytes() })
        .map_err(|_| DecryptionError)?;
    Ok(Zeroizing::new(plain))
}

pub fn encrypt_json<T: Serialize + ?Sized>(key: &[u8], value: &T, aad: &str) -> Result<Vec<u8>, KeyWiped> {
    let plain = Zeroizing::new(serde_json::to_vec(value).expect("serialisable"));
    encrypt(key, &plain, aad)
}

pub fn decrypt_json<T: serde::de::DeserializeOwned>(key: &[u8], blob: &[u8], aad: &str) -> Result<T, DecryptionError> {
    let plain = decrypt(key, blob, aad)?;
    serde_json::from_slice(&plain).map_err(|_| DecryptionError)
}

pub fn random_bytes(n: usize) -> Vec<u8> {
    let mut v = vec![0u8; n];
    rand::rngs::OsRng.fill_bytes(&mut v);
    v
}

pub fn random_id() -> String {
    uuid::Uuid::new_v4().to_string()
}

pub fn random_token() -> String {
    URL_SAFE_NO_PAD.encode(random_bytes(32))
}

/// Compares two strings in constant time (via their hashes, as crypto.ts does).
pub fn safe_equal(a: &str, b: &str) -> bool {
    let ha = Sha256::digest(a.as_bytes());
    let hb = Sha256::digest(b.as_bytes());
    ha.iter().zip(hb.iter()).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

pub fn sha256_b64(data: &[u8]) -> String {
    STANDARD.encode(Sha256::digest(data))
}

pub fn sha256_hex(data: &[u8]) -> String {
    Sha256::digest(data).iter().map(|b| format!("{b:02x}")).collect()
}
