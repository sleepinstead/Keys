//! Passkeys (WebAuthn, ES256) kept in a login: the same bytes as web/server/passkeys.ts.
//! The site only ever gets a public key and signatures for its own address.

use crate::error::{HttpError, Result};
use crate::types::Passkey;
use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD};
use base64::Engine;
use p256::ecdsa::{signature::Signer, Signature, SigningKey};
use p256::pkcs8::{DecodePrivateKey, EncodePrivateKey, EncodePublicKey};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};

/// User present, user verified (Keys had to be unlocked), and kept in a synced vault rather than one device.
const FLAGS: u8 = 0x01 | 0x04 | 0x08 | 0x10;
const WITH_KEY: u8 = 0x40;

/// An address many people share (github.io, co.uk): never one person's site.
pub fn is_public_suffix(host: &str) -> bool {
    psl::suffix_str(host) == Some(host)
}

/// The page's origin, once it's certain this page may use passkeys of `rp_id`.
pub fn origin_for(page: &str, rp_id: &str) -> Result<String> {
    let url = url::Url::parse(page).map_err(|_| HttpError::new(400, "Only websites can use passkeys"))?;
    let host = url.host_str().unwrap_or("").to_lowercase();
    let secure = url.scheme() == "https" || (url.scheme() == "http" && host == "localhost");
    let shared = rp_id != "localhost" && (!rp_id.contains('.') || is_public_suffix(rp_id));
    if !secure || shared || (host != rp_id && !host.ends_with(&format!(".{rp_id}"))) {
        return Err(HttpError::coded(403, "That passkey isn’t for this site", "WRONG_SITE"));
    }
    Ok(url.origin().ascii_serialization())
}

fn client_data(kind: &str, challenge: &str, origin: &str) -> Result<Vec<u8>> {
    let ok = (1..=4096).contains(&challenge.len()) && challenge.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_');
    if !ok {
        return Err(HttpError::new(400, "Invalid passkey request"));
    }
    Ok(json!({ "type": kind, "challenge": challenge, "origin": origin, "crossOrigin": false }).to_string().into_bytes())
}

fn auth_data(rp_id: &str, flags: u8, rest: &[u8]) -> Vec<u8> {
    [Sha256::digest(rp_id.as_bytes()).as_slice(), &[flags, 0, 0, 0, 0], rest].concat()
}

fn b64u(data: impl AsRef<[u8]>) -> String {
    URL_SAFE_NO_PAD.encode(data)
}

/// Whether this is a P-256 private key Keys can sign with.
pub fn usable_key(pkcs8: &str) -> bool {
    STANDARD.decode(pkcs8).is_ok_and(|der| SigningKey::from_pkcs8_der(&der).is_ok())
}

pub fn create(rp_id: &str, user_handle: String, user_name: String, user_display_name: String, challenge: &str, origin: &str) -> Result<(Passkey, Value)> {
    let client = client_data("webauthn.create", challenge, origin)?;
    let key = SigningKey::random(&mut rand::rngs::OsRng);
    let public = key.verifying_key();
    let point = public.to_encoded_point(false);
    let id = crate::crypto::random_bytes(16);
    // COSE key: {1: 2 (EC2), 3: -7 (ES256), -1: 1 (P-256), -2: x, -3: y}
    let cose = [&[0xa5, 0x01, 0x02, 0x03, 0x26, 0x20, 0x01, 0x21, 0x58, 0x20][..], point.x().unwrap(), &[0x22, 0x58, 0x20], point.y().unwrap()].concat();
    let data = auth_data(rp_id, FLAGS | WITH_KEY, &[&[0u8; 16][..], &[0, id.len() as u8], &id, &cose].concat());
    // CBOR: {"fmt": "none", "attStmt": {}, "authData": data}
    let attestation = [&b"\xa3\x63fmt\x64none\x67attStmt\xa0\x68authData\x58"[..], &[data.len() as u8], &data].concat();
    let private = key.to_pkcs8_der().map_err(|_| HttpError::internal())?;
    let spki = public.to_public_key_der().map_err(|_| HttpError::internal())?;
    let passkey = Passkey {
        credential_id: b64u(&id),
        rp_id: rp_id.into(),
        user_handle,
        user_name,
        user_display_name,
        private_key: STANDARD.encode(private.as_bytes()),
        created_at: crate::util::now_ms(),
    };
    let response = json!({
        "credentialId": passkey.credential_id, "clientDataJSON": b64u(client), "attestationObject": b64u(attestation),
        "authenticatorData": b64u(data), "publicKey": b64u(spki.as_bytes()),
    });
    Ok((passkey, response))
}

pub fn sign(passkey: &Passkey, challenge: &str, origin: &str) -> Result<Value> {
    let client = client_data("webauthn.get", challenge, origin)?;
    let data = auth_data(&passkey.rp_id, FLAGS, &[]);
    let bad = || HttpError::new(500, "That passkey can’t be used");
    let key = SigningKey::from_pkcs8_der(&STANDARD.decode(&passkey.private_key).map_err(|_| bad())?).map_err(|_| bad())?;
    let signature: Signature = key.sign(&[&data[..], Sha256::digest(&client).as_slice()].concat());
    Ok(json!({
        "credentialId": passkey.credential_id, "clientDataJSON": b64u(client), "authenticatorData": b64u(data),
        "signature": b64u(signature.to_der().as_bytes()), "userHandle": passkey.user_handle,
    }))
}
