//! The key hierarchy and encrypted records (web/server/vault.ts).
//!
//!   master password --Argon2id--> KEK --AES-GCM unwrap--> DEK (random 256-bit vault key)
//!   DEK --AES-GCM--> every entry and category, each bound to its row id via AAD.
//!
//! The slow key derivations happen outside these functions (see app.rs): everything here is
//! quick and runs while the caller holds the app lock.

use crate::crypto::{decrypt, decrypt_json, encrypt, encrypt_json, random_bytes, random_id, DecryptionError, KdfParams, Key, KEY_BYTES};
use crate::db::{entry_revision, FileRow, Row, Store, Table};
use crate::error::{HttpError, Result};
use crate::types::*;
use crate::util::now_ms;
use base64::engine::general_purpose::STANDARD;
use base64::Engine;
use serde_json::Value;
use zeroize::Zeroizing;

// The app's original name, authenticated into every ciphertext on disk: never change these.
pub const DEK_AAD: &str = "vaultx:dek:v1";
const PIN_AAD: &str = "vaultx:pin:v1";
const RECOVERY_AAD: &str = "vaultx:recovery:v1";
pub fn file_aad(id: &str) -> String {
    format!("vaultx:file:{id}")
}
pub fn entry_aad(id: &str) -> String {
    format!("vaultx:entry:{id}")
}
pub fn category_aad(id: &str) -> String {
    format!("vaultx:category:{id}")
}

const HISTORY_LIMIT: usize = 20;
const FREE_ATTEMPTS: i64 = 5;
const MAX_LOCKOUT_MS: i64 = 15 * 60 * 1000;
pub const MIN_MASTER_LENGTH: usize = 10;
const DEFAULT_CATEGORIES: [&str; 5] = ["Personal", "Work", "Finance", "Social", "Development"];

pub fn is_initialized(store: &mut Store) -> Result<bool> {
    Ok(store.get_meta("wrapped_key")?.is_some())
}

/// Older "passphrase" and "pattern" vaults open with the password field.
pub fn credential(store: &mut Store) -> Result<Credential> {
    let raw = store.get_meta("credential")?;
    let v: Value = raw.and_then(|r| serde_json::from_str(&r).ok()).unwrap_or(Value::Null);
    let kind = v.get("type").and_then(|t| t.as_str());
    let length = v.get("length").and_then(|l| l.as_i64());
    Ok(match (kind, length) {
        (Some("none"), _) => Credential::None,
        (Some("pin"), Some(4)) => Credential::Pin(4),
        (Some("pin"), Some(6)) => Credential::Pin(6),
        _ => Credential::Password,
    })
}

pub fn credential_json(c: &Credential) -> String {
    serde_json::to_string(&c.to_json()).unwrap()
}

/// Writes a new vault. `kek` was derived from the password with `kdf`.
pub fn setup_commit(store: &mut Store, kdf: &KdfParams, kek: &[u8], cred: Credential) -> Result<Key> {
    let dek: Key = Zeroizing::new(random_bytes(KEY_BYTES));
    let wrapped = encrypt(kek, &dek, DEK_AAD)?;
    let now = now_ms();
    store.transaction(|s| {
        if is_initialized(s)? {
            return Err(HttpError::new(409, "Setup is already done"));
        }
        s.set_meta("kdf", &serde_json::to_string(kdf).unwrap())?;
        s.set_meta("wrapped_key", &STANDARD.encode(&wrapped))?;
        s.set_meta("credential", &credential_json(&cred))?;
        s.set_meta("settings", &serde_json::to_string(&Settings::default()).unwrap())?;
        s.set_meta("created_at", &now.to_string())?;
        for (i, name) in DEFAULT_CATEGORIES.iter().enumerate() {
            insert_category(s, &dek, name, now + i as i64, None)?;
        }
        Ok(())
    })?;
    Ok(dek)
}

pub fn lockout_until(store: &mut Store) -> Result<Option<i64>> {
    let until = store.get_meta("lockout_until")?.and_then(|v| v.parse::<f64>().ok()).unwrap_or(0.0) as i64;
    Ok((until > now_ms()).then_some(until))
}

/// The KDF settings and wrapped key, for a password check.
pub fn read_kdf(store: &mut Store) -> Result<(KdfParams, String)> {
    let raw = store.get_meta("kdf")?.unwrap_or_default();
    let v: Value = serde_json::from_str(&raw).unwrap_or(Value::Null);
    let kdf = crate::crypto::kdf_from_value(&v).ok_or_else(|| HttpError::new(400, "This database has invalid key settings"))?;
    let wrapped = store.get_meta("wrapped_key")?.ok_or_else(|| HttpError::new(409, "Setup isn’t finished yet"))?;
    Ok((kdf, wrapped))
}

/// None for a wrong password.
pub fn unwrap_dek(kek: &[u8], wrapped: &str) -> Option<Key> {
    decrypt(kek, &crate::crypto::b64_lenient(wrapped), DEK_AAD).ok()
}

pub fn clear_failures(store: &mut Store) -> Result<()> {
    for k in ["failed_attempts", "lockout_until"] {
        let v = store.get_meta(k)?;
        if v.is_some() && v.as_deref() != Some("0") {
            store.set_meta(k, "0")?;
        }
    }
    Ok(())
}

pub fn record_failure(store: &mut Store) -> Result<()> {
    let attempts = store.get_meta("failed_attempts")?.and_then(|v| v.parse::<f64>().ok()).unwrap_or(0.0) as i64 + 1;
    store.set_meta("failed_attempts", &attempts.to_string())?;
    if attempts >= FREE_ATTEMPTS {
        let exp = (attempts - FREE_ATTEMPTS).min(20) as u32;
        let delay = MAX_LOCKOUT_MS.min(5000 * 2i64.pow(exp));
        store.set_meta("lockout_until", &(now_ms() + delay).to_string())?;
    }
    Ok(())
}

/// Re-encrypts everything under a new key in one transaction (vault.ts changePassword).
pub fn change_password_commit(
    store: &mut Store,
    old_dek: &[u8],
    previous_wrapped: &str,
    kdf: &KdfParams,
    kek: &[u8],
    cred: Credential,
) -> Result<Key> {
    let dek: Key = Zeroizing::new(random_bytes(KEY_BYTES));
    let wrapped = encrypt(kek, &dek, DEK_AAD)?;
    store.transaction(|s| {
        if s.get_meta("wrapped_key")?.as_deref() != Some(previous_wrapped) {
            return Err(HttpError::new(409, "The database changed meanwhile. Try again."));
        }
        seal_files(s, old_dek)?;
        for table in [Table::Entries, Table::Categories] {
            for row in s.all(table)? {
                let aad = if table == Table::Entries { entry_aad(&row.id) } else { category_aad(&row.id) };
                let Ok(plain) = decrypt(old_dek, &row.blob, &aad) else { continue };
                s.update(table, &row.id, &encrypt(&dek, &plain, &aad)?, row.updated_at, None)?;
            }
        }
        s.delete_meta("recovery")?; // the kit opened the old key only: a new one has to be made
        let pin = if cred == Credential::Password { read_pin(s, old_dek)? } else { None };
        match pin {
            Some(pin) => save_pin(s, &dek, &pin)?,
            None => s.delete_meta("pin")?,
        }
        s.set_meta("kdf", &serde_json::to_string(kdf).unwrap())?;
        s.set_meta("wrapped_key", &STANDARD.encode(&wrapped))?;
        s.set_meta("credential", &credential_json(&cred))?;
        clear_failures(s)?;
        Ok(())
    })?;
    Ok(dek)
}

// ------------------------------------------------------- emergency kit

const RECOVERY_ALPHABET: &[u8; 32] = b"ABCDEFGHJKLMNPQRSTUVWXYZ23456789"; // no I, O, 0 or 1

pub fn has_recovery_kit(store: &mut Store) -> Result<bool> {
    Ok(store.get_meta("recovery")?.is_some())
}

/// 32 characters of 32 kinds: 160 random bits, in groups of four.
pub fn new_recovery_key() -> String {
    let chars: Vec<char> = random_bytes(32).iter().map(|b| RECOVERY_ALPHABET[(b % 32) as usize] as char).collect();
    chars.chunks(4).map(|c| c.iter().collect::<String>()).collect::<Vec<_>>().join("-")
}

/// Typed from paper: spaces, dashes and case don't matter.
pub fn clean_recovery_key(raw: &str) -> String {
    raw.to_uppercase().chars().filter(|c| c.is_ascii_alphanumeric()).collect()
}

/// Saves a new recovery key (replacing any older one). `kek` was derived from it with `kdf`.
pub fn save_recovery(store: &mut Store, dek: &[u8], kdf: &KdfParams, kek: &[u8]) -> Result<()> {
    let wrapped = STANDARD.encode(encrypt(kek, dek, RECOVERY_AAD)?);
    store.set_meta("recovery", &serde_json::json!({ "kdf": kdf, "wrapped": wrapped }).to_string())
}

pub fn read_recovery(store: &mut Store) -> Result<(KdfParams, String)> {
    let raw = store.get_meta("recovery")?.ok_or_else(|| HttpError::coded(409, "This vault has no emergency kit", "NO_RECOVERY_KIT"))?;
    let v: Value = serde_json::from_str(&raw).unwrap_or(Value::Null);
    let kdf = crate::crypto::kdf_from_value(&v["kdf"]).ok_or_else(|| HttpError::new(400, "This database has invalid key settings"))?;
    Ok((kdf, v["wrapped"].as_str().unwrap_or("").to_string()))
}

pub fn unwrap_recovery(kek: &[u8], wrapped: &str) -> Option<Key> {
    decrypt(kek, &crate::crypto::b64_lenient(wrapped), RECOVERY_AAD).ok()
}

// ------------------------------------------------------ attached files

fn store_file(store: &mut Store, entry_id: &str, name: &str, data: &[u8]) -> Result<Attachment> {
    let id = random_id();
    let created_at = now_ms();
    let own = Zeroizing::new(random_bytes(KEY_BYTES));
    let blob = encrypt(&own, data, &file_aad(&id))?;
    store.put_file(&FileRow { id: id.clone(), entry_id: entry_id.into(), blob, created_at })?;
    Ok(Attachment { id, name: name.into(), size: data.len() as i64, created_at, key: STANDARD.encode(&own) })
}

/// Unreleased builds encrypted files with the vault key: gives those their own (see Attachment::key).
pub fn seal_files(store: &mut Store, key: &[u8]) -> Result<()> {
    for row in store.all(Table::Entries)? {
        let Ok(Entry { mut data, .. }) = read_entry(key, &row) else { continue };
        let mut changed = false;
        for a in data.attachments.iter_mut().filter(|a| a.key.is_empty()) {
            let Some(mut file) = store.get_file(&a.id)? else { continue };
            let Ok(plain) = decrypt(key, &file.blob, &file_aad(&a.id)) else { continue };
            let own = Zeroizing::new(random_bytes(KEY_BYTES));
            file.blob = encrypt(&own, &plain, &file_aad(&a.id))?;
            store.put_file(&file)?;
            a.key = STANDARD.encode(&own);
            changed = true;
        }
        if changed {
            store.update(Table::Entries, &row.id, &seal_entry(key, &row.id, &data)?, row.updated_at, None)?;
        }
    }
    Ok(())
}

/// Rewrites what an unreleased build saved so that every version of Keys can open it.
pub fn settle_format(store: &mut Store, key: &[u8]) -> Result<()> {
    store.transaction(|s| {
        seal_files(s, key)?;
        for row in s.all(Table::Entries)? {
            let Ok(entry) = read_entry(key, &row) else { continue };
            if !FIRST_TYPES.contains(&entry.data.kind.as_str()) {
                s.update(Table::Entries, &row.id, &seal_entry(key, &row.id, &entry.data)?, row.updated_at, None)?;
            }
        }
        s.settle()
    })
}

pub fn add_file(store: &mut Store, key: &[u8], id: &str, name: &str, data: &[u8]) -> Result<Entry> {
    if data.len() > MAX_FILE_BYTES {
        return Err(HttpError::new(413, "That file is too large (max 10 MB)"));
    }
    store.transaction(|s| {
        if get_entry(s, key, id)?.data.attachments.len() >= MAX_FILES {
            return Err(HttpError::new(400, format!("An item can have up to {MAX_FILES} files")));
        }
        let file = store_file(s, id, name, data)?;
        patch_entry(s, key, id, |d| d.attachments.push(file), None, true)?;
        get_entry(s, key, id)
    })
}

fn no_file() -> HttpError {
    HttpError::new(404, "That file isn’t here any more")
}

pub fn read_file(store: &mut Store, key: &[u8], id: &str, file_id: &str) -> Result<(String, Zeroizing<Vec<u8>>)> {
    let meta = get_entry(store, key, id)?.data.attachments.into_iter().find(|a| a.id == file_id).ok_or_else(no_file)?;
    let row = store.get_file(file_id)?.ok_or_else(no_file)?;
    let own = Zeroizing::new(crate::crypto::b64_lenient(&meta.key));
    Ok((meta.name, decrypt(if own.is_empty() { key } else { &own }, &row.blob, &file_aad(file_id))?))
}

pub fn remove_file(store: &mut Store, key: &[u8], id: &str, file_id: &str) -> Result<Entry> {
    store.transaction(|s| {
        if !get_entry(s, key, id)?.data.attachments.iter().any(|a| a.id == file_id) {
            return Err(no_file());
        }
        patch_entry(s, key, id, |d| d.attachments.retain(|a| a.id != file_id), None, true)?;
        s.delete_file(file_id)?;
        get_entry(s, key, id)
    })
}

// ----------------------------------------------------------------- PIN

pub fn pin_length(store: &mut Store) -> Result<Option<i64>> {
    let raw = store.get_meta("pin")?;
    Ok(raw.and_then(|r| serde_json::from_str::<Value>(&r).ok()).and_then(|v| v.get("length").and_then(|l| l.as_i64())))
}

pub fn save_pin(store: &mut Store, key: &[u8], pin: &str) -> Result<()> {
    let blob = STANDARD.encode(encrypt_json(key, &serde_json::json!({ "pin": pin }), PIN_AAD)?);
    store.set_meta("pin", &serde_json::to_string(&serde_json::json!({ "length": pin.len(), "blob": blob })).unwrap())
}

pub fn read_pin(store: &mut Store, key: &[u8]) -> Result<Option<String>> {
    let Some(raw) = store.get_meta("pin")? else { return Ok(None) };
    let v: Value = serde_json::from_str(&raw).unwrap_or(Value::Null);
    let blob = v.get("blob").and_then(|b| b.as_str()).unwrap_or("");
    match decrypt_json::<Value>(key, &crate::crypto::b64_lenient(blob), PIN_AAD) {
        Ok(p) => Ok(p.get("pin").and_then(|p| p.as_str()).map(String::from)),
        Err(_) => Ok(None),
    }
}

// ------------------------------------------------------------ settings

pub fn get_settings(store: &mut Store) -> Result<Settings> {
    let raw = store.get_meta("settings")?;
    let v: Value = raw.and_then(|r| serde_json::from_str(&r).ok()).unwrap_or(Value::Object(Default::default()));
    Ok(crate::validate::sanitize_settings(&v, &Settings::default()))
}

pub fn update_settings(store: &mut Store, patch: &Value) -> Result<Settings> {
    let next = crate::validate::sanitize_settings(patch, &get_settings(store)?);
    store.set_meta("settings", &serde_json::to_string(&next).unwrap())?;
    Ok(next)
}

// ------------------------------------------------------------- entries

pub fn read_entry(key: &[u8], row: &Row) -> std::result::Result<Entry, DecryptionError> {
    let mut data: EntryData = decrypt_json(key, &row.blob, &entry_aad(&row.id))?;
    // A type newer than this version stays a note, and keeps its `kind`.
    if data.extra.get("kind").and_then(Value::as_str).is_some_and(|k| ENTRY_TYPES.contains(&k)) {
        if let (Some(Value::String(kind)), "note") = (data.extra.shift_remove("kind"), data.kind.as_str()) {
            data.kind = kind;
        }
    }
    Ok(Entry {
        data,
        id: row.id.clone(),
        created_at: row.created_at,
        updated_at: row.updated_at,
        revision: entry_revision(row.revision, row.updated_at, row.deleted_at),
    })
}

fn seal_entry(key: &[u8], id: &str, data: &EntryData) -> Result<Vec<u8>> {
    if FIRST_TYPES.contains(&data.kind.as_str()) {
        return Ok(encrypt_json(key, data, &entry_aad(id))?);
    }
    let mut data = data.clone();
    data.extra.insert("kind".into(), Value::String(std::mem::replace(&mut data.kind, "note".into())));
    Ok(encrypt_json(key, &data, &entry_aad(id))?)
}

fn readable(key: &[u8], rows: &[Row]) -> Result<Vec<Entry>> {
    let mut out = Vec::with_capacity(rows.len());
    for row in rows {
        match read_entry(key, row) {
            Ok(e) => out.push(e),
            Err(_) => {
                if key.iter().all(|b| *b == 0) {
                    return Err(HttpError::locked());
                }
                eprintln!("Skipping an item that can't be decrypted ({})", row.id);
            }
        }
    }
    Ok(out)
}

pub fn list_entries(store: &mut Store, key: &[u8]) -> Result<Vec<Entry>> {
    let rows: Vec<Row> = store.all(Table::Entries)?.into_iter().filter(|r| r.deleted_at.is_none_or(|d| d == 0)).collect();
    readable(key, &rows)
}

pub fn list_summaries(store: &mut Store, key: &[u8]) -> Result<Vec<EntrySummary>> {
    Ok(list_entries(store, key)?.iter().map(EntrySummary::of).collect())
}

pub fn list_trash(store: &mut Store, key: &[u8]) -> Result<Vec<EntrySummary>> {
    let rows: Vec<Row> = store.all(Table::Entries)?.into_iter().filter(|r| r.deleted_at.is_some_and(|d| d != 0)).collect();
    let mut out: Vec<EntrySummary> = readable(key, &rows)?
        .iter()
        .map(|e| {
            let mut s = EntrySummary::of(e);
            s.deleted_at = rows.iter().find(|r| r.id == e.id).and_then(|r| r.deleted_at);
            s
        })
        .collect();
    out.sort_by_key(|e| std::cmp::Reverse(e.deleted_at));
    Ok(out)
}

pub fn restore_entries(store: &mut Store, key: &[u8], ids: &[String]) -> Result<()> {
    store.transaction(|s| {
        for id in ids {
            let row = s.get(Table::Entries, id)?.filter(|r| r.deleted_at.is_some_and(|d| d != 0));
            let Some(row) = row else { return Err(HttpError::new(404, "That item isn’t in Recently deleted")) };
            s.set_deleted(id, None)?;
            let entry = read_entry(key, &row)?;
            if let Some(cat) = &entry.data.category_id {
                if s.get(Table::Categories, cat)?.is_none() {
                    patch_entry(s, key, id, |d| d.category_id = None, None, false)?;
                }
            }
        }
        Ok(())
    })
}

pub fn purge_entries(store: &mut Store, ids: &[String]) -> Result<()> {
    store.transaction(|s| {
        for id in ids {
            if !s.get(Table::Entries, id)?.is_some_and(|r| r.deleted_at.is_some_and(|d| d != 0)) {
                return Err(HttpError::new(404, "That item isn’t in Recently deleted"));
            }
            s.delete(Table::Entries, id)?;
            for file in s.file_ids(id)? {
                s.delete_file(&file)?;
            }
        }
        s.remember_purged(ids)
    })
}

pub fn get_entry(store: &mut Store, key: &[u8], id: &str) -> Result<Entry> {
    let row = store.get(Table::Entries, id)?.filter(|r| r.deleted_at.is_none_or(|d| d == 0));
    let row = row.ok_or_else(|| HttpError::new(404, "Entry not found"))?;
    Ok(read_entry(key, &row)?)
}

fn check_category(store: &mut Store, id: Option<String>) -> Result<Option<String>> {
    match id {
        None => Ok(None),
        Some(id) => Ok(store.get(Table::Categories, &id)?.map(|_| id)),
    }
}

#[derive(Default)]
pub struct EntryExtras {
    pub id: Option<String>,
    pub created_at: Option<i64>,
    pub password_updated_at: Option<i64>,
    pub history: Vec<HistoryItem>,
    pub passkeys: Vec<Passkey>,
    pub files: Vec<(String, Vec<u8>)>,
}

pub fn create_entry(store: &mut Store, key: &[u8], input: EntryInput, extras: EntryExtras) -> Result<Entry> {
    let id = extras.id.unwrap_or_else(random_id);
    let now = now_ms();
    let mut data = EntryData::from_input(input);
    data.category_id = check_category(store, data.category_id.take())?;
    data.password_updated_at = extras.password_updated_at.unwrap_or(now);
    data.history = extras.history.into_iter().take(HISTORY_LIMIT).collect();
    data.passkeys = extras.passkeys;
    for (name, file) in &extras.files {
        data.attachments.push(store_file(store, &id, name, file)?);
    }
    data.breach = None;
    let created_at = extras.created_at.unwrap_or(now);
    store.insert(Table::Entries, &Row {
        id: id.clone(),
        blob: seal_entry(key, &id, &data)?,
        created_at,
        updated_at: now,
        deleted_at: None,
        revision: None,
    })?;
    Ok(Entry { data, id, created_at, updated_at: now, revision: now })
}

pub fn update_entry(store: &mut Store, key: &[u8], id: &str, input: EntryInput) -> Result<Entry> {
    let existing = get_entry(store, key, id)?;
    let now = now_ms();
    let old = &existing.data;
    let password_changed = old.password != input.password;
    let history = if password_changed && !old.password.is_empty() {
        let mut h = vec![HistoryItem { password: old.password.clone(), changed_at: now }];
        h.extend(old.history.iter().cloned());
        h.truncate(HISTORY_LIMIT);
        h
    } else {
        old.history.clone()
    };
    let mut data = EntryData::from_input(input);
    data.category_id = check_category(store, data.category_id.take())?;
    data.password_updated_at = if password_changed { now } else { old.password_updated_at };
    data.history = history;
    data.breach = if password_changed { None } else { old.breach.clone() };
    data.strength = old.strength.clone();
    data.extra = old.extra.clone();
    data.attachments = old.attachments.clone();
    data.passkeys = old.passkeys.clone();
    // Starring or filing an item isn't editing it: "Last edited" stays put.
    let strip = |d: &EntryData| {
        let mut d = d.clone();
        d.favorite = false;
        d.category_id = None;
        d
    };
    let updated_at = if strip(old) == strip(&data) { existing.updated_at } else { now };
    let revision = now.max(existing.revision + 1);
    store.update(Table::Entries, id, &seal_entry(key, id, &data)?, updated_at, Some(revision))?;
    Ok(Entry { data, id: id.to_string(), created_at: existing.created_at, updated_at, revision })
}

/// An update that isn't a user edit (caching breach results, a fetched icon...).
/// `only_if` sees the current data; `user_change` advances the revision.
pub fn patch_entry(
    store: &mut Store,
    key: &[u8],
    id: &str,
    patch: impl FnOnce(&mut EntryData),
    only_if: Option<&dyn Fn(&EntryData) -> bool>,
    user_change: bool,
) -> Result<()> {
    let Some(row) = store.get(Table::Entries, id)? else { return Ok(()) };
    let entry = read_entry(key, &row)?;
    let mut data = entry.data;
    if let Some(check) = only_if {
        if !check(&data) {
            return Ok(());
        }
    }
    patch(&mut data);
    let revision = user_change.then(|| now_ms().max(entry.revision + 1));
    store.update(Table::Entries, id, &seal_entry(key, id, &data)?, row.updated_at, revision)?;
    Ok(())
}

pub fn clear_history(store: &mut Store, key: &[u8], id: &str) -> Result<Entry> {
    get_entry(store, key, id)?;
    patch_entry(store, key, id, |d| d.history.clear(), None, true)?;
    get_entry(store, key, id)
}

pub fn delete_entry(store: &mut Store, id: &str) -> Result<()> {
    let row = store.get(Table::Entries, id)?.filter(|r| r.deleted_at.is_none_or(|d| d == 0));
    if row.is_none() {
        return Err(HttpError::new(404, "Entry not found"));
    }
    store.set_deleted(id, Some(now_ms()))?;
    Ok(())
}

// ---------------------------------------------------------- categories

pub fn insert_category(store: &mut Store, key: &[u8], name: &str, created_at: i64, color: Option<String>) -> Result<Category> {
    let id = random_id();
    let blob = encrypt_json(key, &CategoryData { name: name.to_string(), color: color.clone() }, &category_aad(&id))?;
    store.insert(Table::Categories, &Row { id: id.clone(), blob, created_at, updated_at: created_at, deleted_at: None, revision: None })?;
    Ok(Category { id, name: name.to_string(), color, created_at })
}

pub fn list_categories(store: &mut Store, key: &[u8]) -> Result<Vec<Category>> {
    let mut out = vec![];
    for row in store.all(Table::Categories)? {
        match decrypt_json::<CategoryData>(key, &row.blob, &category_aad(&row.id)) {
            Ok(d) => out.push(Category { id: row.id, name: d.name, color: d.color, created_at: row.created_at }),
            Err(_) => {
                if key.iter().all(|b| *b == 0) {
                    return Err(HttpError::locked());
                }
                eprintln!("Skipping a category that can't be decrypted ({})", row.id);
            }
        }
    }
    Ok(out)
}

pub fn create_category(store: &mut Store, key: &[u8], name: &str) -> Result<Category> {
    if list_categories(store, key)?.iter().any(|c| c.name.to_lowercase() == name.to_lowercase()) {
        return Err(HttpError::new(409, "A category with that name already exists"));
    }
    insert_category(store, key, name, now_ms(), None)
}

pub fn update_category(store: &mut Store, key: &[u8], id: &str, name: Option<String>, color: Option<Option<String>>) -> Result<Category> {
    let all = list_categories(store, key)?;
    let current = all.iter().find(|c| c.id == id).ok_or_else(|| HttpError::new(404, "Category not found"))?;
    let name = name.unwrap_or_else(|| current.name.clone());
    let color = color.unwrap_or_else(|| current.color.clone());
    if all.iter().any(|c| c.id != id && c.name.to_lowercase() == name.to_lowercase()) {
        return Err(HttpError::new(409, "A category with that name already exists"));
    }
    let blob = encrypt_json(key, &CategoryData { name: name.clone(), color: color.clone() }, &category_aad(id))?;
    store.update(Table::Categories, id, &blob, now_ms(), None)?;
    Ok(Category { id: id.to_string(), name, color, created_at: current.created_at })
}

pub fn delete_category(store: &mut Store, key: &[u8], id: &str) -> Result<()> {
    store.transaction(|s| {
        if !s.delete(Table::Categories, id)? {
            return Err(HttpError::new(404, "Category not found"));
        }
        s.remember_purged([&id.to_string()])?;
        for entry in list_entries(s, key)? {
            if entry.data.category_id.as_deref() == Some(id) {
                patch_entry(s, key, &entry.id, |d| d.category_id = None, None, true)?;
            }
        }
        Ok(())
    })
}

/// Used by sharing.rs: does this blob decrypt under the key?
pub fn decrypts(key: &[u8], blob: &[u8], aad: &str) -> bool {
    decrypt(key, blob, aad).is_ok()
}
