//! Backups and imports (web/server/importExport.ts): Keys encrypted/plain JSON, CSV, Bitwarden JSON.

use crate::crypto::{decrypt_json, encrypt_json, KdfParams, Key};
use crate::db::{purged_ids, Store, Table};
use crate::error::{HttpError, Result};
use crate::types::*;
use crate::validate::sanitize_entry_input;
use crate::{importers, vault};
use base64::engine::general_purpose::STANDARD;
use base64::Engine;
use regex::Regex;
use serde_json::{json, Map, Value};
use std::collections::HashMap;
use std::sync::LazyLock;

/// Bound into every encrypted export: never change.
pub const EXPORT_AAD: &str = "vaultx:export:v1";
const BACKUP_VERSION: i64 = 2;
const MAX_CSV_ROWS: usize = 100_001;
const MAX_CSV_FIELDS: usize = 200;
const KEYS_CSV_HEADER: [&str; 12] = ["type", "title", "username", "password", "url", "notes", "codes", "category", "favorite", "totp", "websites", "details"];
const OLD_CSV_COLUMNS: usize = 9;
static FORMULA_START: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"^[=+\-@\t\r]").unwrap());
static UUID_RE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?i)^[a-f\d]{8}(?:-[a-f\d]{4}){3}-[a-f\d]{12}$").unwrap());

fn snapshot(store: &mut Store, key: &[u8], types: &[&str], with_files: bool) -> Result<Map<String, Value>> {
    let categories = vault::list_categories(store, key)?;
    let names: HashMap<&str, &str> = categories.iter().map(|c| (c.id.as_str(), c.name.as_str())).collect();
    let mut colors = Map::new();
    for c in &categories {
        colors.insert(c.name.clone(), json!(c.color));
    }
    let entries: Vec<Value> = vault::list_entries(store, key)?
        .into_iter()
        .filter(|e| types.contains(&e.data.kind.as_str()))
        .map(|e| {
            let mut files = vec![];
            for a in e.data.attachments.iter().filter(|_| with_files) {
                if store.get_file(&a.id)?.is_none() {
                    continue; // still syncing from another computer
                }
                let (name, data) = vault::read_file(store, key, &e.id, &a.id)?;
                files.push(json!({ "name": name, "data": STANDARD.encode(&data) }));
            }
            let d = e.data;
            Ok(json!({
                "id": e.id, "type": d.kind, "title": d.title, "username": d.username, "password": d.password,
                "url": d.url, "notes": d.notes, "codes": d.codes,
                "category": d.category_id.as_deref().and_then(|id| names.get(id).copied()),
                "favorite": d.favorite, "icon": d.icon, "customFields": d.custom_fields,
                "totp": d.totp, "urls": d.urls, "details": d.details, "passkeys": d.passkeys, "files": files,
                "createdAt": e.created_at, "passwordUpdatedAt": d.password_updated_at, "history": d.history,
            }))
        })
        .collect::<Result<_>>()?;
    let mut out = Map::new();
    out.insert("categories".into(), json!(categories.iter().map(|c| &c.name).collect::<Vec<_>>()));
    out.insert("categoryColors".into(), Value::Object(colors));
    out.insert("entries".into(), Value::Array(entries));
    Ok(out)
}

/// Each distinct icon once; entries point at it with `iconRef`.
fn share_icons(mut data: Map<String, Value>) -> Map<String, Value> {
    let mut icons: Vec<String> = vec![];
    let mut index: HashMap<String, usize> = HashMap::new();
    let entries: Vec<Value> = match data.remove("entries") {
        Some(Value::Array(a)) => a,
        _ => vec![],
    };
    let entries = entries
        .into_iter()
        .map(|mut e| {
            let o = e.as_object_mut().unwrap();
            let icon = o.remove("icon").and_then(|i| i.as_str().map(String::from)).unwrap_or_default();
            if !icon.is_empty() {
                let r = *index.entry(icon.clone()).or_insert_with(|| {
                    icons.push(icon);
                    icons.len() - 1
                });
                o.insert("iconRef".into(), json!(r));
            }
            e
        })
        .collect::<Vec<_>>();
    data.insert("icons".into(), json!(icons));
    data.insert("entries".into(), Value::Array(entries));
    data
}

// ------------------------------------------------------------------ CSV

pub fn parse_csv(text: &str) -> Result<Vec<Vec<String>>> {
    let src: Vec<char> = text.strip_prefix('\u{feff}').unwrap_or(text).chars().collect();
    let mut rows: Vec<Vec<String>> = vec![];
    let mut row: Vec<String> = vec![];
    let mut field = String::new();
    let mut quoted = false;
    let mut i = 0;
    let too_many_rows = || HttpError::new(400, "This CSV has too many rows");
    while i < src.len() {
        let c = src[i];
        if quoted {
            if c == '"' {
                if src.get(i + 1) == Some(&'"') {
                    field.push('"');
                    i += 1;
                } else {
                    quoted = false;
                }
            } else {
                field.push(c);
            }
        } else if c == '"' && field.is_empty() {
            quoted = true;
        } else if c == ',' {
            row.push(std::mem::take(&mut field));
            if row.len() >= MAX_CSV_FIELDS {
                return Err(HttpError::new(400, "This CSV has too many columns"));
            }
        } else if c == '\n' || c == '\r' {
            if c == '\r' && src.get(i + 1) == Some(&'\n') {
                i += 1;
            }
            row.push(std::mem::take(&mut field));
            rows.push(std::mem::take(&mut row));
            if rows.len() > MAX_CSV_ROWS {
                return Err(too_many_rows());
            }
        } else {
            field.push(c);
        }
        i += 1;
    }
    if quoted {
        return Err(HttpError::new(400, "Malformed CSV: unterminated quote"));
    }
    if !field.is_empty() || !row.is_empty() {
        row.push(field);
        rows.push(row);
        if rows.len() > MAX_CSV_ROWS {
            return Err(too_many_rows());
        }
    }
    Ok(rows.into_iter().filter(|r| r.iter().any(|v| !v.trim().is_empty())).collect())
}

fn csv_cell(value: &str) -> String {
    let safe = if FORMULA_START.is_match(value) || value.starts_with('\'') { format!("'{value}") } else { value.to_string() };
    if safe.contains(['"', ',', '\r', '\n']) {
        format!("\"{}\"", safe.replace('"', "\"\""))
    } else {
        safe
    }
}

pub fn to_csv(rows: &[Vec<String>]) -> String {
    rows.iter().map(|r| r.iter().map(|c| csv_cell(c)).collect::<Vec<_>>().join(",")).collect::<Vec<_>>().join("\r\n") + "\r\n"
}

const ALIASES: [(&str, &[&str]); 12] = [
    ("type", &["type"]),
    ("title", &["title", "name", "account", "site name", "item name"]),
    ("url", &["url", "login_uri", "website", "uri", "web site", "login url", "site"]),
    ("username", &["username", "login_username", "user", "user name", "login", "login name", "email", "e-mail"]),
    ("password", &["password", "login_password", "pass"]),
    ("notes", &["notes", "note", "extra", "comments", "comment"]),
    ("codes", &["codes", "recovery codes"]),
    ("category", &["category", "folder", "grouping", "group"]),
    ("favorite", &["favorite", "fav", "favourite"]),
    ("totp", &["totp", "login_totp", "otpauth", "otp", "one-time password", "two-factor key"]),
    ("urls", &["websites"]),
    ("details", &["details"]),
];

fn from_csv(text: &str) -> Result<Vec<Value>> {
    let rows = parse_csv(text)?;
    if rows.len() < 2 {
        return Err(HttpError::new(400, "CSV has no data rows"));
    }
    let header: Vec<String> = rows[0].iter().map(|h| h.trim().to_lowercase()).collect();
    let ours = [&KEYS_CSV_HEADER[..], &KEYS_CSV_HEADER[..OLD_CSV_COLUMNS]].iter().any(|h| *h == header);
    let idx: HashMap<&str, Option<usize>> =
        ALIASES.iter().map(|(f, names)| (*f, header.iter().position(|h| names.contains(&h.as_str())))).collect();
    if idx["password"].is_none() && idx["notes"].is_none() {
        return Err(HttpError::new(400, "Unrecognised CSV: expected at least a \"password\" or \"notes\" column"));
    }
    Ok(rows[1..]
        .iter()
        .map(|r| {
            let get = |f: &str| -> String {
                let v = idx[f].and_then(|i| r.get(i)).cloned().unwrap_or_default();
                if ours && v.starts_with('\'') && (FORMULA_START.is_match(&v[1..]) || v.starts_with("''")) {
                    v[1..].to_string()
                } else {
                    v
                }
            };
            let raw_type = get("type").trim().to_string();
            let kind = if ENTRY_TYPES.contains(&raw_type.as_str()) {
                raw_type
            } else if get("password").is_empty() && get("username").is_empty() && !get("notes").is_empty() {
                "note".into()
            } else {
                "login".into()
            };
            let url = get("url");
            if url == "http://sn" {
                let folder = Some(get("category").trim().to_string()).filter(|c| !c.is_empty());
                return json!(importers::from_lastpass_note(&get("title"), &get("notes"), folder, get("favorite") == "1"));
            }
            let details = if ours { serde_json::from_str::<Value>(&get("details")).unwrap_or(json!({})) } else { json!({}) };
            let title = {
                let t = get("title").trim().to_string();
                if !t.is_empty() {
                    t
                } else {
                    let h = crate::util::host_of(&url);
                    if h.is_empty() { "Imported item".into() } else { h }
                }
            };
            let category = get("category").trim().to_string();
            let favorite = ["1", "true", "yes", "y"].contains(&get("favorite").trim().to_lowercase().as_str());
            json!({
                "type": kind, "title": title, "username": get("username"), "password": get("password"), "url": url,
                "notes": get("notes"), "codes": get("codes"),
                "category": if category.is_empty() { Value::Null } else { json!(category) },
                "favorite": favorite,
                "customFields": [],
                "totp": get("totp"),
                "urls": if ours { get("urls").split('\n').filter(|u| !u.is_empty()).map(String::from).collect() } else { vec![] },
                "details": details,
            })
        })
        .collect())
}

// --------------------------------------------------------------- export

pub struct ExportPlan {
    pub data: Map<String, Value>,
    pub stamp: String,
    pub created_at: String,
}

/// The vault's contents for an export (fast; the encryption key is derived afterwards).
pub fn plan_export(store: &mut Store, key: &[u8], types: &[&str], with_files: bool) -> Result<ExportPlan> {
    let data = snapshot(store, key, types, with_files)?;
    if data["entries"].as_array().is_none_or(|a| a.is_empty()) {
        return Err(HttpError::new(400, "There are no items of those kinds to export"));
    }
    let now = crate::util::iso_now();
    let mut stamp = now[..10].to_string();
    if types.len() < ENTRY_TYPES.len() {
        stamp = format!("{stamp}-{}", types.join("-"));
    }
    Ok(ExportPlan { data, stamp, created_at: now })
}

pub fn finish_export(plan: ExportPlan, format: &str, enc: Option<(&KdfParams, &[u8])>) -> Result<Value> {
    let ExportPlan { data, stamp, created_at } = plan;
    match format {
        "encrypted" => {
            let (kdf, key) = enc.ok_or_else(|| HttpError::new(400, "An export password is required"))?;
            let packed = Value::Object(share_icons(data));
            let blob = encrypt_json(key, &packed, EXPORT_AAD)?;
            let file = json!({ "format": "keys-export", "version": BACKUP_VERSION, "createdAt": created_at, "kdf": kdf, "data": STANDARD.encode(blob) });
            Ok(json!({ "filename": format!("keys-{stamp}.keys.json"), "mime": "application/json", "content": serde_json::to_string_pretty(&file).unwrap() }))
        }
        "json" => {
            let mut file = Map::new();
            file.insert("format".into(), json!("keys-plain"));
            file.insert("version".into(), json!(BACKUP_VERSION));
            file.insert("createdAt".into(), json!(created_at));
            file.extend(share_icons(data));
            Ok(json!({ "filename": format!("keys-{stamp}-UNENCRYPTED.json"), "mime": "application/json", "content": serde_json::to_string_pretty(&Value::Object(file)).unwrap() }))
        }
        "csv" => {
            let mut rows = vec![KEYS_CSV_HEADER.iter().map(|s| s.to_string()).collect::<Vec<_>>()];
            for e in data["entries"].as_array().unwrap() {
                let s = |k: &str| e.get(k).and_then(|v| v.as_str()).unwrap_or("").to_string();
                rows.push(vec![
                    s("type"), s("title"), s("username"), s("password"), s("url"), s("notes"), s("codes"), s("category"),
                    if e.get("favorite").and_then(|f| f.as_bool()) == Some(true) { "1".into() } else { "0".into() },
                    s("totp"),
                    e["urls"].as_array().into_iter().flatten().filter_map(|u| u.as_str()).collect::<Vec<_>>().join("\n"),
                    e["details"].as_object().filter(|d| !d.is_empty()).map(|d| json!(d).to_string()).unwrap_or_default(),
                ]);
            }
            Ok(json!({ "filename": format!("keys-{stamp}-UNENCRYPTED.csv"), "mime": "text/csv", "content": to_csv(&rows) }))
        }
        _ => Err(HttpError::new(400, "Unknown export format")),
    }
}

// --------------------------------------------------------------- import

pub struct Parsed {
    pub source: &'static str,
    pub data: Value,
    pub native: bool,
    pub unsupported: usize,
}

/// What an import file needs before it can be read: nothing, or a key derived from its password.
pub enum ImportFile {
    Ready(Parsed),
    Encrypted { kdf: KdfParams, data: String },
}

/// Other apps' binary files: a KeePass database or a 1Password export. Slow for KeePass.
pub fn read_binary(data: &[u8], password: Option<&str>) -> Result<Parsed> {
    if importers::is_kdbx(data) {
        let password = password.ok_or_else(|| HttpError::coded(400, "This KeePass file is encrypted; enter its password", "NEEDS_PASSWORD"))?;
        let entries = importers::from_kdbx(data, password)?;
        return Ok(Parsed { source: "KeePass", data: json!({ "categories": [], "entries": entries }), native: false, unsupported: 0 });
    }
    if data.starts_with(b"PK\x03\x04") {
        let (entries, unsupported) = importers::from_1pux(data)?;
        return Ok(Parsed { source: "1Password", data: json!({ "categories": [], "entries": entries }), native: false, unsupported });
    }
    Err(HttpError::new(400, "Keys can’t read this kind of file"))
}

pub fn inspect_import(content: &str, has_password: bool) -> Result<ImportFile> {
    let trimmed = crate::util::js_trim(content);
    if trimmed.is_empty() {
        return Err(HttpError::new(400, "File is empty"));
    }
    if !trimmed.starts_with('{') {
        let entries = from_csv(content)?;
        return Ok(ImportFile::Ready(Parsed { source: "CSV", data: json!({ "categories": [], "entries": entries }), native: false, unsupported: 0 }));
    }
    let v: Value = serde_json::from_str(trimmed).map_err(|_| HttpError::new(400, "File is not valid JSON or CSV"))?;
    let format = v.get("format").and_then(|f| f.as_str());
    if matches!(format, Some("keys-export" | "vaultx-export")) {
        if !has_password {
            return Err(HttpError::coded(400, "This export is encrypted; enter its password", "NEEDS_PASSWORD"));
        }
        let kdf = v.get("kdf").and_then(crate::crypto::kdf_from_value).ok_or_else(|| HttpError::new(400, "Export file has invalid key-derivation parameters"))?;
        let data = match v.get("data") {
            Some(Value::String(s)) => s.clone(),
            Some(other) => other.to_string(),
            None => "undefined".into(),
        };
        return Ok(ImportFile::Encrypted { kdf, data });
    }
    if matches!(format, Some("keys-plain" | "vaultx-plain")) {
        return Ok(ImportFile::Ready(Parsed { source: "Keys JSON", data: v, native: true, unsupported: 0 }));
    }
    if v.get("encrypted") == Some(&Value::Bool(true)) {
        return Err(HttpError::new(400, "Encrypted Bitwarden exports are not supported; export as unencrypted JSON"));
    }
    if let Some(items) = v.get("items").and_then(|i| i.as_array()) {
        let entries = importers::from_bitwarden(&v)?;
        let unsupported = items.len() - entries.len();
        return Ok(ImportFile::Ready(Parsed { source: "Bitwarden JSON", data: json!({ "categories": [], "entries": entries }), native: false, unsupported }));
    }
    Err(HttpError::new(400, "Unrecognised JSON format"))
}

pub fn open_encrypted(key: &Key, data: &str) -> Result<Parsed> {
    let value: Value = decrypt_json(key, &crate::crypto::b64_lenient(data), EXPORT_AAD)
        .map_err(|_| HttpError::coded(400, "Wrong password for this export", "BAD_PASSWORD"))?;
    Ok(Parsed { source: "Keys encrypted export", data: value, native: true, unsupported: 0 })
}

fn fingerprint(e: &EntryInput, history: &[HistoryItem], native: bool) -> String {
    let fields: Vec<Value> = e.custom_fields.iter().map(|f| json!([f.label, f.value, f.hidden])).collect();
    let mut parts = vec![
        json!(e.kind), json!(e.title.trim()), json!(e.username.trim()), json!(e.password), json!(e.url.trim()),
        json!(e.notes), json!(e.codes), json!(fields), json!(e.totp), json!(e.urls), json!(e.details),
    ];
    if native {
        parts.push(json!(e.category_id));
        parts.push(json!(e.favorite));
        parts.push(json!(e.icon));
        parts.push(json!(history.iter().map(|h| json!([h.password, h.changed_at])).collect::<Vec<_>>()));
    }
    serde_json::to_string(&parts).unwrap()
}

fn passkeys_of(raw: Option<&Value>) -> Vec<Passkey> {
    raw.and_then(|p| p.as_array())
        .into_iter()
        .flatten()
        .take(20)
        .filter_map(|p| serde_json::from_value::<Passkey>(p.clone()).ok())
        .filter(|p| !p.credential_id.is_empty() && !p.rp_id.is_empty() && p.credential_id.len() <= 2048 && crate::passkeys::usable_key(&p.private_key))
        .collect()
}

fn files_of(raw: Option<&Value>) -> Vec<(String, Vec<u8>)> {
    raw.and_then(|p| p.as_array())
        .into_iter()
        .flatten()
        .take(MAX_FILES)
        .filter_map(|f| Some((crate::validate::clean_file_name(f.get("name")), crate::crypto::b64_lenient(f.get("data")?.as_str()?))))
        .filter(|(_, data)| data.len() <= MAX_FILE_BYTES)
        .collect()
}

fn finite(v: Option<&Value>) -> Option<i64> {
    v.and_then(|v| v.as_f64()).filter(|f| f.is_finite()).map(|f| f as i64)
}

pub fn import_parsed(store: &mut Store, key: &[u8], parsed: Parsed) -> Result<Value> {
    let Parsed { source, data, native, unsupported } = parsed;
    let entries = data.get("entries").and_then(|e| e.as_array()).ok_or_else(|| HttpError::new(400, "Import file has no entries"))?.clone();
    if entries.len() > 100_000 {
        return Err(HttpError::new(413, "That file has more than 100,000 items. Split it and import each part."));
    }
    let category_list = data.get("categories").and_then(|c| c.as_array()).cloned().unwrap_or_default();
    if category_list.len() > 1000 {
        return Err(HttpError::new(413, "That file has more than 1,000 categories"));
    }
    let icons = data.get("icons").cloned();
    if icons.as_ref().and_then(|i| i.as_array()).is_some_and(|i| i.len() > 100_000) {
        return Err(HttpError::new(413, "That file has more than 100,000 icons"));
    }
    let colors = data.get("categoryColors").cloned();

    let mut imported = 0usize;
    let mut skipped = 0usize;
    let mut rejected: Vec<String> = vec![];
    let mut categories_created = 0usize;
    store.transaction(|s| {
        let mut existing: HashMap<String, usize> = HashMap::new();
        for e in vault::list_entries(s, key)? {
            *existing.entry(fingerprint(&e.data.input(), &e.data.history, native)).or_default() += 1;
        }
        let purged = if native { purged_ids(s.conn()) } else { Default::default() };
        let mut category_ids: HashMap<String, String> =
            vault::list_categories(s, key)?.into_iter().map(|c| (c.name.to_lowercase(), c.id)).collect();
        let mut category_for = |s: &mut Store, name: Option<&Value>, created: &mut usize| -> Result<Option<String>> {
            let Some(name) = name.and_then(|n| n.as_str()).filter(|n| !n.trim().is_empty()) else { return Ok(None) };
            let norm = crate::util::js_slice(name.trim(), 60);
            if let Some(id) = category_ids.get(&norm.to_lowercase()) {
                return Ok(Some(id.clone()));
            }
            if *created >= 1000 {
                return Ok(None);
            }
            let color = colors
                .as_ref()
                .and_then(|c| c.get(name))
                .and_then(|c| c.as_str())
                .filter(|c| CATEGORY_COLORS.contains(c))
                .map(String::from);
            let cat = vault::insert_category(s, key, &norm, crate::util::now_ms(), color)?;
            *created += 1;
            category_ids.insert(norm.to_lowercase(), cat.id.clone());
            Ok(Some(cat.id))
        };
        for name in &category_list {
            category_for(s, Some(name), &mut categories_created)?;
        }
        for raw in &entries {
            let icon = match (raw.get("iconRef").and_then(|r| r.as_f64()).filter(|f| f.fract() == 0.0), icons.as_ref().and_then(|i| i.as_array())) {
                (Some(r), Some(list)) => json!(list.get(r as usize).and_then(|i| i.as_str()).unwrap_or("")),
                _ => raw.get("icon").cloned().unwrap_or(Value::Null),
            };
            // What to call an item that can't be imported, so it can be found in the other app.
            let name = || match raw.get("title").and_then(|t| t.as_str()).map(str::trim) {
                Some(t) if !t.is_empty() => crate::util::js_slice(t, 60),
                _ => "An unnamed item".to_string(),
            };
            let Some(obj) = raw.as_object() else {
                rejected.push(name());
                continue;
            };
            let mut with = obj.clone();
            with.insert("icon".into(), icon);
            with.insert("categoryId".into(), Value::Null);
            importers::place_totp(&mut with);
            let Ok(mut input) = sanitize_entry_input(&Value::Object(with)) else {
                rejected.push(name());
                continue;
            };
            let id = raw
                .get("id")
                .and_then(|i| i.as_str())
                .filter(|i| native && UUID_RE.is_match(i) && !purged.contains(*i))
                .map(String::from);
            if let Some(id) = &id {
                if s.get(Table::Entries, id)?.is_some() {
                    skipped += 1;
                    continue;
                }
            }
            if native {
                input.category_id = category_for(s, raw.get("category"), &mut categories_created)?;
            }
            let history: Vec<HistoryItem> = raw
                .get("history")
                .and_then(|h| h.as_array())
                .map(|list| {
                    list.iter()
                        .filter_map(|h| {
                            let p = h.get("password")?.as_str()?;
                            let at = finite(h.get("changedAt"))?;
                            Some(HistoryItem { password: crate::util::js_slice(p, 4096), changed_at: at })
                        })
                        .take(20)
                        .collect()
                })
                .unwrap_or_default();
            let signature = fingerprint(&input, &history, native);
            let matches = existing.get(&signature).copied().unwrap_or(0);
            if id.is_none() && matches > 0 {
                if native {
                    existing.insert(signature, matches - 1);
                }
                skipped += 1;
                continue;
            }
            if !native {
                input.category_id = category_for(s, raw.get("category"), &mut categories_created)?;
            }
            vault::create_entry(s, key, input, vault::EntryExtras {
                id,
                created_at: finite(raw.get("createdAt")),
                password_updated_at: finite(raw.get("passwordUpdatedAt")),
                history,
                passkeys: passkeys_of(raw.get("passkeys")),
                files: files_of(raw.get("files")),
            })?;
            if !native {
                existing.insert(signature, 1);
            }
            imported += 1;
        }
        Ok(())
    })?;
    let mut out = json!({ "imported": imported, "skipped": skipped, "categoriesCreated": categories_created, "source": source });
    if unsupported > 0 {
        out["unsupported"] = json!(unsupported);
    }
    if !rejected.is_empty() {
        out["rejected"] = json!(rejected);
    }
    Ok(out)
}
