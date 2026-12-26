//! Two-factor codes (RFC 6238): the same rules as web/shared/totp.ts.

use hmac::{Hmac, Mac};

const STEAM: &[u8] = b"23456789BCDFGHJKMNPQRTVWXY";

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Algorithm {
    Sha1,
    Sha256,
    Sha512,
}

#[derive(Clone, Debug)]
pub struct Spec {
    pub secret: Vec<u8>,
    pub algorithm: Algorithm,
    pub digits: u32,
    pub period: i64,
    pub steam: bool,
}

fn base32(text: &str) -> Option<Vec<u8>> {
    let clean: String = text.chars().filter(|c| !c.is_whitespace() && *c != '-').collect();
    let clean = clean.trim_end_matches('=').to_uppercase();
    if clean.len() < 8 {
        return None;
    }
    let (mut out, mut value, mut bits) = (vec![], 0u32, 0u32);
    for c in clean.bytes() {
        let v = match c {
            b'A'..=b'Z' => c - b'A',
            b'2'..=b'7' => c - b'2' + 26,
            _ => return None,
        };
        value = ((value << 5) | v as u32) & 0xffff;
        bits += 5;
        if bits >= 8 {
            bits -= 8;
            out.push((value >> bits) as u8);
        }
    }
    Some(out)
}

pub fn parse(raw: &str) -> Option<Spec> {
    let text = raw.trim();
    let starts = |p: &str| text.get(..p.len()).is_some_and(|t| t.eq_ignore_ascii_case(p));
    let plain = |secret, digits, steam| Spec { secret, algorithm: Algorithm::Sha1, digits, period: 30, steam };
    if starts("steam://") {
        return base32(&text[8..]).map(|s| plain(s, 5, true));
    }
    if !starts("otpauth:") {
        return base32(text).map(|s| plain(s, 6, false));
    }
    if !starts("otpauth://totp/") {
        return None; // counter-based keys can't be shown without a counter
    }
    let query = text.split_once('?')?.1.split('#').next()?;
    let get = |name: &str| url::form_urlencoded::parse(query.as_bytes()).find(|(k, _)| k == name).map(|(_, v)| v.into_owned());
    let secret = base32(&get("secret")?)?;
    let algorithm = match get("algorithm").unwrap_or_else(|| "SHA1".into()).to_uppercase().replacen('-', "", 1).as_str() {
        "SHA1" => Algorithm::Sha1,
        "SHA256" => Algorithm::Sha256,
        "SHA512" => Algorithm::Sha512,
        _ => return None,
    };
    let number = |name: &str, or: i64| get(name).map_or(Some(or), |v| v.trim().parse().ok());
    let (digits, period) = (number("digits", 6)?, number("period", 30)?);
    if !(6..=8).contains(&digits) || !(5..=300).contains(&period) {
        return None;
    }
    Some(Spec { secret, algorithm, digits: digits as u32, period, steam: false })
}

pub fn code(spec: &Spec, now_ms: i64) -> String {
    let counter = ((now_ms / 1000).div_euclid(spec.period) as u64).to_be_bytes();
    macro_rules! mac {
        ($h:ty) => {{
            let mut m = Hmac::<$h>::new_from_slice(&spec.secret).expect("hmac key");
            m.update(&counter);
            m.finalize().into_bytes().to_vec()
        }};
    }
    let mac = match spec.algorithm {
        Algorithm::Sha1 => mac!(sha1::Sha1),
        Algorithm::Sha256 => mac!(sha2::Sha256),
        Algorithm::Sha512 => mac!(sha2::Sha512),
    };
    let at = (mac[mac.len() - 1] & 0xf) as usize;
    let mut value = u32::from_be_bytes([mac[at], mac[at + 1], mac[at + 2], mac[at + 3]]) & 0x7fff_ffff;
    if !spec.steam {
        return format!("{:0width$}", value % 10u32.pow(spec.digits), width = spec.digits as usize);
    }
    let n = STEAM.len() as u32;
    (0..5)
        .map(|_| {
            let c = STEAM[(value % n) as usize] as char;
            value /= n;
            c
        })
        .collect()
}

/// The code for a saved key right now, or None when there is none.
pub fn code_for(raw: &str, now_ms: i64) -> Option<String> {
    parse(raw).map(|s| code(&s, now_ms))
}
