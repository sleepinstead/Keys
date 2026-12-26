//! Other password managers' own files, turned into Keys' portable items.
//! Same rules as web/server/importers.ts: change both together.

use crate::details::tidy_expiry;
use crate::error::{HttpError, Result};
use crate::types::Passkey;
use crate::util::js_slice;
use base64::engine::general_purpose::{STANDARD, STANDARD_NO_PAD, URL_SAFE_NO_PAD};
use base64::Engine;
use serde::Serialize;
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::io::Read;

#[derive(Serialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct Foreign {
    #[serde(rename = "type")]
    kind: &'static str,
    title: String,
    username: String,
    password: String,
    url: String,
    urls: Vec<String>,
    notes: String,
    codes: String,
    totp: String,
    details: Map<String, Value>,
    category: Option<String>,
    favorite: bool,
    custom_fields: Vec<Value>,
    passkeys: Vec<Passkey>,
    files: Vec<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    created_at: Option<i64>,
    history: Vec<Value>,
}

fn text(v: Option<&Value>) -> String {
    match v {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Number(n)) => n.to_string(),
        _ => String::new(),
    }
}
fn list(v: Option<&Value>) -> &[Value] {
    v.and_then(|v| v.as_array()).map_or(&[], |a| a.as_slice())
}

fn blank(kind: &'static str, title: &str) -> Foreign {
    let title = js_slice(title.trim(), 200);
    Foreign { kind, title: if title.is_empty() { "Imported item".into() } else { title }, ..Default::default() }
}

fn field(label: &str, value: &str, hidden: bool) -> Value {
    json!({ "id": "", "label": js_slice(label, 100), "value": value, "hidden": hidden })
}

/// A key Keys can't turn into codes (counter-based, say) is kept as a hidden field instead of being lost.
pub fn place_totp(e: &mut Map<String, Value>) {
    let key = text(e.get("totp")).trim().to_string();
    let usable = key.is_empty() || crate::totp::parse(&key).is_some();
    if !usable {
        let mut fields = vec![field("Two-factor key", &key, true)];
        fields.extend_from_slice(list(e.get("customFields")));
        e.insert("customFields".into(), Value::Array(fields));
    }
    e.insert("totp".into(), json!(if usable { key } else { String::new() }));
}

impl Foreign {
    fn detail(&mut self, key: &str, value: &str) {
        if !value.trim().is_empty() {
            let v = if key == "expiry" { tidy_expiry(value) } else { js_slice(value.trim(), 500) };
            self.details.insert(key.into(), v.into());
        }
    }
    fn addresses(&mut self, all: impl Iterator<Item = String>) {
        let mut all = all.filter(|u| !u.is_empty());
        self.url = all.next().unwrap_or_default();
        self.urls = all.collect();
    }
}

// ----------------------------------------------------------- Bitwarden

const BW_IDENTITY: [(&str, &str); 11] = [
    ("firstName", "firstName"), ("lastName", "lastName"), ("email", "email"), ("phone", "phone"), ("company", "company"),
    ("address1", "address"), ("address2", "address2"), ("city", "city"), ("state", "state"), ("postalCode", "postcode"), ("country", "country"),
];
const BW_IDENTITY_REST: [(&str, &str, bool); 7] = [
    ("title", "Title", false), ("middleName", "Middle name", false), ("address3", "Address line 3", false), ("username", "Username", false),
    ("ssn", "Social security number", true), ("passportNumber", "Passport number", true), ("licenseNumber", "Licence number", true),
];

/// Base64 of either alphabet, padded or not.
fn any_b64(s: &str) -> Option<Vec<u8>> {
    let s = s.trim_end_matches('=');
    STANDARD_NO_PAD.decode(s).or_else(|_| URL_SAFE_NO_PAD.decode(s)).ok()
}

fn bitwarden_passkey(o: &Value) -> Option<Passkey> {
    let id = text(o.get("credentialId"));
    let hex: String = id.chars().filter(|c| *c != '-').collect();
    let credential_id = if let Some(b64) = id.strip_prefix("b64.") {
        b64.to_string()
    } else if id.len() == 36 && hex.len() == 32 && hex.bytes().all(|b| b.is_ascii_hexdigit()) {
        let bytes: Vec<u8> = (0..16).map(|i| u8::from_str_radix(&hex[i * 2..i * 2 + 2], 16).unwrap()).collect();
        URL_SAFE_NO_PAD.encode(bytes)
    } else {
        return None;
    };
    let private_key = STANDARD.encode(any_b64(&text(o.get("keyValue")))?);
    let rp_id = text(o.get("rpId"));
    if rp_id.is_empty() || !crate::passkeys::usable_key(&private_key) {
        return None;
    }
    let made = chrono::DateTime::parse_from_rfc3339(&text(o.get("creationDate"))).map(|d| d.timestamp_millis());
    Some(Passkey {
        credential_id,
        rp_id,
        user_handle: text(o.get("userHandle")),
        user_name: text(o.get("userName")),
        user_display_name: text(o.get("userDisplayName")),
        private_key,
        created_at: made.unwrap_or_else(|_| crate::util::now_ms()),
    })
}

pub fn from_bitwarden(data: &Value) -> Result<Vec<Foreign>> {
    if data.get("folders").is_some_and(|f| !f.is_null() && !f.is_array()) {
        return Err(HttpError::new(400, "Invalid Bitwarden format: expected a folder list"));
    }
    let folders: HashMap<String, String> = list(data.get("folders")).iter().map(|f| (text(f.get("id")), text(f.get("name")))).collect();
    let mut out = vec![];
    for i in list(data.get("items")) {
        let n = i.get("type").and_then(|t| t.as_i64()).unwrap_or(0);
        let kind = match n {
            1 => "login",
            2 | 5 => "note",
            3 => "card",
            4 => "identity",
            _ => continue,
        };
        let mut e = blank(kind, &text(i.get("name")));
        e.notes = text(i.get("notes"));
        e.favorite = crate::validate::truthy(i.get("favorite"));
        e.category = folders.get(&text(i.get("folderId"))).filter(|n| !n.is_empty()).cloned();
        match n {
            1 => {
                let l = &i["login"];
                e.username = text(l.get("username"));
                e.password = text(l.get("password"));
                e.totp = text(l.get("totp"));
                e.addresses(list(l.get("uris")).iter().map(|u| text(u.get("uri"))));
                e.passkeys = list(l.get("fido2Credentials")).iter().filter_map(bitwarden_passkey).collect();
            }
            3 => {
                let c = &i["card"];
                e.detail("holder", &text(c.get("cardholderName")));
                e.detail("number", &text(c.get("number")));
                let (month, year) = (text(c.get("expMonth")), text(c.get("expYear")));
                if !month.is_empty() || !year.is_empty() {
                    e.detail("expiry", &format!("{month}/{year}"));
                }
                e.detail("cvv", &text(c.get("code")));
            }
            4 => {
                let p = &i["identity"];
                for (from, to) in BW_IDENTITY {
                    e.detail(to, &text(p.get(from)));
                }
                for (from, label, hidden) in BW_IDENTITY_REST {
                    let v = text(p.get(from));
                    if !v.is_empty() {
                        e.custom_fields.push(field(label, &v, hidden));
                    }
                }
            }
            5 => {
                for (from, label, hidden) in [("privateKey", "Private key", true), ("publicKey", "Public key", false), ("keyFingerprint", "Fingerprint", false)] {
                    let v = text(i["sshKey"].get(from));
                    if !v.is_empty() {
                        e.custom_fields.push(field(label, &v, hidden));
                    }
                }
            }
            _ => {}
        }
        for f in list(i.get("fields")) {
            e.custom_fields.push(field(&text(f.get("name")), &text(f.get("value")), f.get("type").and_then(|t| t.as_i64()) == Some(1)));
        }
        out.push(e);
    }
    Ok(out)
}

// ----------------------------------------------------------- LastPass notes

const LP_CARD: [(&str, &str); 4] = [("Name on Card", "holder"), ("Number", "number"), ("Security Code", "cvv"), ("Expiration Date", "expiry")];
const LP_IDENTITY: [(&str, &str); 12] = [
    ("First Name", "firstName"), ("Last Name", "lastName"), ("Email Address", "email"), ("Phone", "phone"), ("Company", "company"), ("Address 1", "address"),
    ("Address 2", "address2"), ("City / Town", "city"), ("State", "state"), ("Zip / Postal Code", "postcode"), ("Country", "country"), ("Birthday", "birthday"),
];
const MONTHS: [&str; 12] =
    ["january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"];

/// LastPass keeps cards and addresses as notes made of "Label:value" lines.
pub fn from_lastpass_note(title: &str, extra: &str, category: Option<String>, favorite: bool) -> Foreign {
    let lines: Vec<&str> = extra.split('\n').map(|l| l.strip_suffix('\r').unwrap_or(l)).collect();
    let kind = lines.iter().find_map(|l| l.strip_prefix("NoteType:")).map(|k| k.trim());
    let (kind, map): (&'static str, &[(&str, &str)]) = match kind {
        Some("Credit Card") => ("card", &LP_CARD),
        Some("Address") => ("identity", &LP_IDENTITY),
        _ => return Foreign { notes: extra.into(), category, favorite, ..blank("note", title) },
    };
    let mut e = Foreign { category, favorite, ..blank(kind, title) };
    for (n, line) in lines.iter().enumerate() {
        let Some((label, value)) = line.split_once(':') else { continue };
        let mut value = value.trim().to_string();
        if label == "Notes" {
            let mut rest = vec![value.as_str()];
            rest.extend_from_slice(&lines[n + 1..]);
            e.notes = rest.join("\n").trim().to_string();
            break;
        }
        if matches!(value.as_str(), "" | "," | ",,") || label == "NoteType" || label == "Language" {
            continue;
        }
        if label == "Phone" && value.starts_with('{') {
            if let Ok(v) = serde_json::from_str::<Value>(&value) {
                value = text(v.get("num"));
            }
        }
        let date: Vec<String> = value.split(',').map(|s| s.trim().to_string()).collect();
        if let Some(month) = MONTHS.iter().position(|m| *m == date[0].to_lowercase()).map(|m| m + 1) {
            if label == "Expiration Date" {
                value = format!("{month}/{}", date.get(1).map_or("", |s| s));
            } else if label == "Birthday" && date.len() == 3 {
                value = format!("{}-{month:02}-{:0>2}", date[2], date[1]);
            }
        }
        match map.iter().find(|(l, _)| *l == label) {
            Some((_, key)) => e.detail(key, &value),
            None => e.custom_fields.push(field(label, &value, false)),
        }
    }
    e
}

// ----------------------------------------------------------- 1Password (.1pux)

const MAX_UNZIPPED: usize = 400 * 1024 * 1024;

/// Reads a zip's files. Only what .1pux needs: stored or deflated, no encryption, no zip64.
pub fn unzip(zip: &[u8]) -> Result<BTreeMap<String, Vec<u8>>> {
    let bad = || HttpError::new(400, "That file is damaged");
    let u16_at = |at: usize| Some(u16::from_le_bytes(zip.get(at..at + 2)?.try_into().ok()?) as usize);
    let u32_at = |at: usize| Some(u32::from_le_bytes(zip.get(at..at + 4)?.try_into().ok()?) as usize);
    let end = (0..=zip.len().saturating_sub(22)).rev().find(|at| u32_at(*at) == Some(0x0605_4b50)).ok_or_else(bad)?;
    let mut out = BTreeMap::new();
    let mut total = 0;
    let mut at = u32_at(end + 16).ok_or_else(bad)?;
    for _ in 0..u16_at(end + 10).ok_or_else(bad)? {
        let next = (|| {
            if u32_at(at)? != 0x0201_4b50 {
                return None;
            }
            let (method, packed, size) = (u16_at(at + 10)?, u32_at(at + 20)?, u32_at(at + 24)?);
            let (name_len, extra, note) = (u16_at(at + 28)?, u16_at(at + 30)?, u16_at(at + 32)?);
            let local = u32_at(at + 42)?;
            let name = String::from_utf8_lossy(zip.get(at + 46..at + 46 + name_len)?).into_owned();
            at += 46 + name_len + extra + note;
            let start = local + 30 + u16_at(local + 26)? + u16_at(local + 28)?;
            Some((name, method, size, zip.get(start..start + packed)?))
        })();
        let (name, method, size, data) = next.ok_or_else(bad)?;
        if name.ends_with('/') {
            continue;
        }
        total += size;
        if total > MAX_UNZIPPED {
            return Err(HttpError::new(413, "That file is too large"));
        }
        let plain = match method {
            0 => data.to_vec(),
            8 => {
                let mut plain = vec![];
                flate2::read::DeflateDecoder::new(data).take(size as u64 + 1).read_to_end(&mut plain).map_err(|_| bad())?;
                plain
            }
            _ => return Err(bad()),
        };
        if plain.len() != size {
            return Err(bad());
        }
        out.insert(name, plain);
    }
    Ok(out)
}

/// One of 1Password's typed values as text: (value, hidden, kind).
fn op_value(raw: Option<&Value>) -> (String, bool, String) {
    let Some((kind, v)) = raw.and_then(|r| r.as_object()).and_then(|o| o.iter().next()) else { return Default::default() };
    let n = v.as_i64();
    let value = match (kind.as_str(), n) {
        ("monthYear", Some(n)) => format!("{:02}/{}", n % 100, n / 100),
        ("date", Some(n)) => chrono::DateTime::from_timestamp(n, 0).map(|d| d.format("%Y-%m-%d").to_string()).unwrap_or_default(),
        ("email", _) if v.is_object() => text(v.get("email_address")),
        ("address", _) => ["street", "city", "state", "zip", "country"].iter().map(|k| text(v.get(k))).filter(|s| !s.is_empty()).collect::<Vec<_>>().join(", "),
        ("sshKey", _) => text(v.get("privateKey")),
        _ => text(Some(v)),
    };
    (value, matches!(kind.as_str(), "concealed" | "sshKey"), kind.clone())
}

fn attach(e: &mut Foreign, files: &BTreeMap<String, Vec<u8>>, meta: &Value) {
    let id = text(meta.get("documentId"));
    if id.is_empty() {
        return;
    }
    let prefix = format!("files/{id}__");
    if let Some((path, data)) = files.iter().find(|(n, _)| n.starts_with(&prefix) || **n == format!("files/{id}")) {
        let given = text(meta.get("fileName"));
        let name = if given.is_empty() { path.strip_prefix(&prefix).unwrap_or("file").to_string() } else { given };
        e.files.push(json!({ "name": name, "data": STANDARD.encode(data) }));
    }
}

pub fn from_1pux(zip: &[u8]) -> Result<(Vec<Foreign>, usize)> {
    let files = unzip(zip)?;
    let data: Value = files
        .get("export.data")
        .and_then(|d| serde_json::from_slice(d).ok())
        .ok_or_else(|| HttpError::new(400, "That isn’t a 1Password export (.1pux)"))?;
    let mut out = vec![];
    let mut unsupported = 0;
    for vault in list(data.get("accounts")).iter().flat_map(|a| list(a.get("vaults"))) {
        let folder = Some(text(vault["attrs"].get("name"))).filter(|n| !n.is_empty());
        for item in list(vault.get("items")) {
            let item = item.get("item").unwrap_or(item);
            if item.get("state").and_then(|s| s.as_str()) == Some("deleted") || item.get("trashed") == Some(&Value::Bool(true)) {
                unsupported += 1;
                continue;
            }
            let (over, det) = (&item["overview"], &item["details"]);
            let kind = match text(item.get("categoryUuid")).as_str() {
                "002" => "card",
                "004" => "identity",
                "112" => "apiKey",
                "003" | "006" => "note",
                _ => "login",
            };
            let mut e = blank(kind, &text(over.get("title")));
            e.category = folder.clone();
            let number = |v: Option<&Value>| v.and_then(|v| v.as_f64()).unwrap_or(0.0);
            e.favorite = number(item.get("favIndex")) > 0.0;
            e.notes = text(det.get("notesPlain"));
            e.password = text(det.get("password"));
            e.created_at = Some(number(item.get("createdAt")) as i64 * 1000).filter(|t| *t > 0);
            let mut seen = HashSet::new();
            let addresses = std::iter::once(text(over.get("url"))).chain(list(over.get("urls")).iter().map(|u| text(u.get("url"))));
            e.addresses(addresses.filter(|u| seen.insert(u.clone())));
            for f in list(det.get("loginFields")) {
                let value = text(f.get("value"));
                if value.is_empty() {
                    continue;
                }
                match f.get("designation").and_then(|d| d.as_str()) {
                    Some("username") => e.username = value,
                    Some("password") => e.password = value,
                    _ => {
                        let name = text(f.get("name"));
                        let hidden = f.get("fieldType").and_then(|t| t.as_str()) == Some("P");
                        e.custom_fields.push(field(if name.is_empty() { "Field" } else { &name }, &value, hidden));
                    }
                }
            }
            for f in list(det.get("sections")).iter().flat_map(|s| list(s.get("fields"))) {
                let (value, hidden, shape) = op_value(f.get("value"));
                let id = text(f.get("id"));
                if value.is_empty() {
                    attach(&mut e, &files, &f["value"]["file"]);
                    continue;
                }
                let known = match (kind, id.as_str()) {
                    ("card", "cardholder") => "holder",
                    ("card", "ccnum") => "number",
                    ("card", "cvv" | "expiry" | "pin") => &id,
                    ("identity", "firstname") => "firstName",
                    ("identity", "lastname") => "lastName",
                    ("identity", "birthdate") => "birthday",
                    ("identity", "defphone") => "phone",
                    ("identity", "company" | "email") => &id,
                    _ => "",
                };
                if !known.is_empty() {
                    e.detail(known, &value);
                } else if kind == "identity" && shape == "address" && !e.details.contains_key("address") {
                    for (from, to) in [("street", "address"), ("city", "city"), ("state", "state"), ("zip", "postcode"), ("country", "country")] {
                        e.detail(to, &text(f["value"]["address"].get(from)));
                    }
                } else if shape == "totp" && e.totp.is_empty() && kind == "login" {
                    e.totp = value;
                } else if kind == "apiKey" && id == "username" && e.username.is_empty() {
                    e.username = value;
                } else if kind == "apiKey" && id == "credential" && e.password.is_empty() {
                    e.password = value;
                } else {
                    let title = text(f.get("title"));
                    e.custom_fields.push(field(if title.is_empty() { "Field" } else { &title }, &value, hidden));
                }
            }
            attach(&mut e, &files, &det["documentAttributes"]);
            e.history = list(det.get("passwordHistory"))
                .iter()
                .filter(|h| !text(h.get("value")).is_empty())
                .map(|h| json!({ "password": text(h.get("value")), "changedAt": number(h.get("time")) as i64 * 1000 }))
                .collect();
            out.push(e);
        }
    }
    Ok((out, unsupported))
}

// ----------------------------------------------------------- KeePass (.kdbx)

pub fn is_kdbx(b: &[u8]) -> bool {
    b.len() > 12 && b[..8] == [0x03, 0xd9, 0xa2, 0x9a, 0x67, 0xfb, 0x4b, 0xb5]
}

/// The key settings come from the file: refuse ones that would use up the computer's memory.
fn sane_kdf(b: &[u8]) -> bool {
    if b[10] < 4 {
        return true; // KDBX 3 has no memory setting
    }
    let u32_at = |b: &[u8], at: usize| Some(u32::from_le_bytes(b.get(at..at + 4)?.try_into().ok()?) as usize);
    let check = || {
        let mut at = 12;
        loop {
            let (id, len) = (*b.get(at)?, u32_at(b, at + 1)?);
            let value = b.get(at + 5..(at + 5).checked_add(len)?)?;
            if id == 0 {
                return Some(true);
            }
            if id == 11 {
                // A KeePass "variant dictionary": version, then type, name and value, repeated.
                let mut p = 2;
                while *value.get(p)? != 0 {
                    let name_len = u32_at(value, p + 1)?;
                    let name = value.get(p + 5..(p + 5).checked_add(name_len)?)?;
                    let v = p + 5 + name_len;
                    let len = u32_at(value, v)?;
                    let data = value.get(v + 4..(v + 4).checked_add(len)?)?;
                    let number = data.iter().rev().fold(0u128, |n, b| (n << 8) | *b as u128);
                    let limit = match name {
                        b"M" => 1u128 << 30,
                        b"I" => 1000,
                        b"P" => 64,
                        _ => u128::MAX,
                    };
                    if data.len() <= 16 && number > limit {
                        return Some(false);
                    }
                    p = v + 4 + len;
                }
            }
            at += 5 + len;
        }
    };
    check().unwrap_or(false)
}

/// Slow (the file's own key settings): run it off the async threads.
pub fn from_kdbx(data: &[u8], password: &str) -> Result<Vec<Foreign>> {
    use keepass::db::{DatabaseOpenError, GroupRef};
    if !sane_kdf(data) {
        return Err(HttpError::new(400, "This KeePass file uses key settings Keys can’t open"));
    }
    let key = keepass::DatabaseKey::new().with_password(password);
    let db = keepass::Database::parse(data, key).map_err(|e| match e {
        // With a wrong password an older file's padding usually fails before its key check does.
        DatabaseOpenError::Key(_) | DatabaseOpenError::Cryptography(_) => HttpError::coded(400, "Wrong password for this KeePass file (files that also need a key file can’t be imported)", "BAD_PASSWORD"),
        _ => HttpError::new(400, "This KeePass file can’t be read"),
    })?;
    let bin = db.meta.recyclebin_uuid.filter(|_| db.meta.recyclebin_enabled != Some(false));
    let mut out = vec![];
    fn walk(group: GroupRef<'_>, folder: Option<String>, bin: Option<uuid::Uuid>, out: &mut Vec<Foreign>) {
        if bin == Some(group.id().uuid()) {
            return;
        }
        for item in group.entries() {
            let get = |k: &str| item.get(k).unwrap_or("").to_string();
            let mut e = blank("login", &get("Title"));
            e.category = folder.clone();
            e.username = get("UserName");
            e.password = get("Password");
            e.url = get("URL");
            e.notes = get("Notes");
            let mut seed = String::new();
            let mut fields: Vec<_> = item.fields.iter().filter(|(_, v)| !v.get().is_empty()).collect();
            fields.sort_by_key(|(name, _)| name.as_str());
            for (name, raw) in fields {
                let value = raw.get().to_string();
                match name.as_str() {
                    "Title" | "UserName" | "Password" | "URL" | "Notes" | "TOTP Settings" => {}
                    "otp" | "TimeOtp-Secret-Base32" => e.totp = value,
                    "TOTP Seed" => seed = value,
                    n if n.starts_with("KP2A_URL") => e.urls.push(value),
                    n if n.starts_with("TimeOtp-") => {}
                    n => e.custom_fields.push(field(n, &value, raw.is_protected())),
                }
            }
            if e.totp.is_empty() {
                e.totp = seed;
            }
            if e.username.is_empty() && e.password.is_empty() && e.url.is_empty() && e.totp.is_empty() {
                e.kind = "note";
            }
            for (name, file) in item.attachments_named() {
                e.files.push(json!({ "name": name, "data": STANDARD.encode(file.data.get()) }));
            }
            let mut seen = HashSet::from([e.password.clone()]);
            let mut past: Vec<(i64, String)> = item
                .history
                .iter()
                .flat_map(|h| h.get_entries())
                .filter_map(|h| Some((h.times.last_modification.map_or(0, |t| t.and_utc().timestamp_millis()), h.get("Password")?.to_string())))
                .collect();
            past.sort_by_key(|(at, _)| std::cmp::Reverse(*at));
            e.history = past.into_iter().filter(|(_, p)| !p.is_empty() && seen.insert(p.clone())).map(|(at, p)| json!({ "password": p, "changedAt": at })).collect();
            e.created_at = item.times.creation.map(|t| t.and_utc().timestamp_millis()).filter(|t| *t > 0);
            out.push(e);
        }
        for g in group.groups() {
            let name = if g.name.is_empty() { folder.clone() } else { Some(g.name.clone()) };
            walk(g, name, bin, out);
        }
    }
    walk(db.root(), None, bin, &mut out);
    Ok(out)
}
