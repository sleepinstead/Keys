//! Input checks, as web/server/validate.ts does them.

use crate::crypto::random_id;
use crate::error::{HttpError, Result};
use crate::types::*;
use crate::util::js_len;
use regex::Regex;
use serde_json::Value;
use std::sync::LazyLock;

const TITLE: usize = 200;
const USERNAME: usize = 512;
const PASSWORD: usize = 4096;
const URL: usize = 2048;
const NOTES: usize = 100_000;
const CODES: usize = 20_000;
const FIELD_LABEL: usize = 100;
const FIELD_VALUE: usize = 10_000;
const FIELDS: usize = 50;
const ICON: usize = 200_000;

static ICON_RE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"^data:image/(png|jpeg|webp);base64,[A-Za-z0-9+/]+=*$").unwrap());

pub fn str_field(value: Option<&Value>, max: usize, name: &str) -> Result<String> {
    match value {
        None | Some(Value::Null) => Ok(String::new()),
        Some(Value::String(s)) => {
            if js_len(s) > max {
                Err(HttpError::new(400, format!("{name} is too long (max {max} characters)")))
            } else {
                Ok(s.clone())
            }
        }
        Some(_) => Err(HttpError::new(400, format!("{name} must be a string"))),
    }
}

fn icon(value: Option<&Value>) -> Result<String> {
    let s = str_field(value, ICON, "Icon")?;
    if s == "none" {
        return Ok(s);
    }
    if let Some(tint) = s.strip_prefix("tint:") {
        if !CATEGORY_COLORS.contains(&tint) {
            return Err(HttpError::new(400, "Unknown icon colour"));
        }
        return Ok(s);
    }
    if !s.is_empty() && !ICON_RE.is_match(&s) {
        return Err(HttpError::new(400, "Icon must be a PNG, JPEG or WebP image"));
    }
    Ok(s)
}

/// JavaScript truthiness.
pub fn truthy(v: Option<&Value>) -> bool {
    match v {
        None | Some(Value::Null) => false,
        Some(Value::Bool(b)) => *b,
        Some(Value::Number(n)) => n.as_f64().map(|f| f != 0.0 && !f.is_nan()).unwrap_or(false),
        Some(Value::String(s)) => !s.is_empty(),
        Some(_) => true,
    }
}

fn custom_fields(value: Option<&Value>) -> Result<Vec<CustomField>> {
    let list = match value {
        None | Some(Value::Null) => return Ok(vec![]),
        Some(Value::Array(a)) => a,
        Some(_) => return Err(HttpError::new(400, "customFields must be an array")),
    };
    if list.len() > FIELDS {
        return Err(HttpError::new(400, format!("Too many custom fields (max {FIELDS})")));
    }
    list.iter()
        .map(|f| {
            let o = f.as_object();
            let get = |k: &str| o.and_then(|o| o.get(k));
            let id = match get("id") {
                Some(Value::String(s)) if !s.is_empty() && js_len(s) <= 64 => s.clone(),
                _ => random_id(),
            };
            Ok(CustomField {
                id,
                label: str_field(get("label"), FIELD_LABEL, "Field label")?.trim().to_string(),
                value: str_field(get("value"), FIELD_VALUE, "Field value")?,
                hidden: truthy(get("hidden")),
            })
        })
        .collect()
}

fn websites(value: Option<&Value>) -> Result<Vec<String>> {
    let list = match value {
        None | Some(Value::Null) => return Ok(vec![]),
        Some(Value::Array(a)) => a,
        Some(_) => return Err(HttpError::new(400, "Websites must be a list")),
    };
    let list = list.iter().map(|u| Ok(str_field(Some(u), URL, "Website")?.trim().to_string())).collect::<Result<Vec<_>>>()?;
    let list: Vec<String> = list.into_iter().filter(|u| !u.is_empty()).collect();
    if list.len() > MAX_WEBSITES {
        return Err(HttpError::new(400, format!("Too many websites (max {MAX_WEBSITES})")));
    }
    Ok(list)
}

fn two_factor_key(value: Option<&Value>) -> Result<String> {
    let key = str_field(value, 2048, "Two-factor key")?.trim().to_string();
    if !key.is_empty() && crate::totp::parse(&key).is_none() {
        return Err(HttpError::coded(400, "That two-factor key isn’t valid. Paste the setup key or the otpauth:// link the website shows", "BAD_TOTP"));
    }
    Ok(key)
}

fn details(kind: &str, value: Option<&Value>) -> Result<serde_json::Map<String, Value>> {
    let mut out = serde_json::Map::new();
    for (key, label) in crate::details::fields(kind) {
        let v = str_field(value.and_then(|v| v.get(key)), 500, label)?.trim().to_string();
        if !v.is_empty() {
            out.insert(key.to_string(), v.into());
        }
    }
    Ok(out)
}

/// A file's own name: no folders, no control characters.
pub fn clean_file_name(raw: Option<&Value>) -> String {
    let name: String = raw.and_then(|v| v.as_str()).unwrap_or("").chars().filter(|c| *c as u32 > 0x1f && *c as u32 != 0x7f).collect();
    let name = crate::util::js_slice(name.rsplit(['/', '\\']).next().unwrap_or("").trim(), 200);
    if matches!(name.as_str(), "" | "." | "..") { "file".into() } else { name }
}

pub fn sanitize_entry_input(raw: &Value) -> Result<EntryInput> {
    let o = raw.as_object().ok_or_else(|| HttpError::new(400, "Invalid entry"))?;
    let kind = o.get("type").and_then(|v| v.as_str()).unwrap_or("");
    if !ENTRY_TYPES.contains(&kind) {
        return Err(HttpError::new(400, "Invalid entry type"));
    }
    let title = str_field(o.get("title"), TITLE, "Title")?.trim().to_string();
    if title.is_empty() {
        return Err(HttpError::new(400, "Title is required"));
    }
    let category_id = match o.get("categoryId") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) if s.is_empty() => None,
        Some(Value::String(s)) if js_len(s) <= 64 => Some(s.clone()),
        Some(_) => return Err(HttpError::new(400, "Invalid category")),
    };
    Ok(EntryInput {
        kind: kind.to_string(),
        title,
        username: str_field(o.get("username"), USERNAME, "Username")?.trim().to_string(),
        password: str_field(o.get("password"), PASSWORD, "Password")?,
        url: str_field(o.get("url"), URL, "URL")?.trim().to_string(),
        notes: str_field(o.get("notes"), NOTES, "Notes")?,
        codes: str_field(o.get("codes"), CODES, "Recovery codes")?,
        category_id,
        favorite: truthy(o.get("favorite")),
        icon: icon(o.get("icon"))?,
        custom_fields: custom_fields(o.get("customFields"))?,
        totp: if kind == "login" { two_factor_key(o.get("totp"))? } else { String::new() },
        urls: if kind == "login" { websites(o.get("urls"))? } else { vec![] },
        details: details(kind, o.get("details"))?,
    })
}

pub fn sanitize_icon(raw: Option<&Value>) -> Result<String> {
    icon(raw)
}

pub fn sanitize_category_name(raw: Option<&Value>) -> Result<String> {
    let name = str_field(raw, 60, "Category name")?.trim().to_string();
    if name.is_empty() {
        return Err(HttpError::new(400, "Category name is required"));
    }
    Ok(name)
}

/// `Number(value)` in JavaScript.
pub fn js_number(v: &Value) -> f64 {
    match v {
        Value::Number(n) => n.as_f64().unwrap_or(f64::NAN),
        Value::Bool(b) => f64::from(u8::from(*b)),
        Value::Null => 0.0,
        Value::String(s) => {
            let t = s.trim();
            if t.is_empty() {
                0.0
            } else {
                t.parse::<f64>().unwrap_or(f64::NAN)
            }
        }
        Value::Array(a) if a.is_empty() => 0.0,
        Value::Array(a) if a.len() == 1 => match &a[0] {
            Value::String(_) | Value::Number(_) => js_number(&a[0]),
            _ => f64::NAN,
        },
        _ => f64::NAN,
    }
}

fn int_in(value: &Value, min: i64, max: i64, fallback: i64) -> i64 {
    let n = js_number(value);
    if !n.is_finite() {
        return fallback;
    }
    ((n + 0.5).floor() as i64).clamp(min, max)
}

const SEPARATORS: [&str; 6] = ["-", ".", "_", " ", ",", ""];

fn generator_options(raw: &Value, current: &GeneratorOptions) -> GeneratorOptions {
    let empty = serde_json::Map::new();
    let o = raw.as_object().unwrap_or(&empty);
    let base = current.clone();
    let flag = |k: &str, cur: bool| o.get(k).map(|v| truthy(Some(v))).unwrap_or(cur);
    let num = |k: &str, min: i64, max: i64, cur: i64| o.get(k).map(|v| int_in(v, min, max, cur)).unwrap_or(cur);
    let mode = match o.get("mode").and_then(|v| v.as_str()) {
        Some(m @ ("random" | "passphrase" | "pin")) => m.to_string(),
        _ => base.mode.clone(),
    };
    let separator = match o.get("separator").and_then(|v| v.as_str()) {
        Some(s) if SEPARATORS.contains(&s) => s.to_string(),
        _ => base.separator.clone(),
    };
    let mut next = GeneratorOptions {
        mode,
        length: num("length", 8, 128, base.length),
        lowercase: flag("lowercase", base.lowercase),
        uppercase: flag("uppercase", base.uppercase),
        digits: flag("digits", base.digits),
        symbols: flag("symbols", base.symbols),
        exclude_ambiguous: flag("excludeAmbiguous", base.exclude_ambiguous),
        words: num("words", 3, 12, base.words),
        separator,
        capitalize: flag("capitalize", base.capitalize),
        include_number: flag("includeNumber", base.include_number),
        pin_length: num("pinLength", 4, 12, base.pin_length),
    };
    if !(next.lowercase || next.uppercase || next.digits || next.symbols) {
        next.lowercase = base.lowercase;
        next.uppercase = base.uppercase;
        next.digits = base.digits;
        next.symbols = base.symbols;
    }
    next
}

fn hide_icons(o: &serde_json::Map<String, Value>, current: &HideIcons) -> HideIcons {
    let mut next = current.clone();
    if let Some(Value::Bool(b)) = o.get("hideLoginIcons") {
        next.login = *b;
    }
    if let Some(Value::Object(raw)) = o.get("hideIcons") {
        if let Some(Value::Bool(b)) = raw.get("login") {
            next.login = *b;
        }
        if let Some(Value::Bool(b)) = raw.get("note") {
            next.note = *b;
        }
        if let Some(Value::Bool(b)) = raw.get("apiKey") {
            next.api_key = *b;
        }
        if let Some(Value::Bool(b)) = raw.get("recovery") {
            next.recovery = *b;
        }
        if let Some(Value::Bool(b)) = raw.get("card") {
            next.card = *b;
        }
        if let Some(Value::Bool(b)) = raw.get("identity") {
            next.identity = *b;
        }
    }
    next
}

/// Reads stored settings with defaults filled in: tolerant of anything older or partial.
pub fn sanitize_settings(raw: &Value, current: &Settings) -> Settings {
    let empty = serde_json::Map::new();
    let o = raw.as_object().unwrap_or(&empty);
    let int = |k: &str, min: i64, max: i64, cur: i64| o.get(k).map(|v| int_in(v, min, max, cur)).unwrap_or(cur);
    let flag = |k: &str, cur: bool| o.get(k).map(|v| truthy(Some(v))).unwrap_or(cur);
    Settings {
        auto_lock_minutes: int("autoLockMinutes", 1, 240, current.auto_lock_minutes),
        clipboard_clear_seconds: int("clipboardClearSeconds", 0, 600, current.clipboard_clear_seconds),
        outdated_days: int("outdatedDays", 30, 3650, current.outdated_days),
        breach_check_enabled: flag("breachCheckEnabled", current.breach_check_enabled),
        lock_on_hidden_seconds: int("lockOnHiddenSeconds", 0, 3600, current.lock_on_hidden_seconds),
        lock_on_sleep: flag("lockOnSleep", current.lock_on_sleep),
        generator: o.get("generator").map(|g| generator_options(g, &current.generator)).unwrap_or_else(|| current.generator.clone()),
        appearance: match o.get("appearance").and_then(|v| v.as_str()) {
            Some(a @ ("system" | "light" | "dark")) => a.to_string(),
            _ => current.appearance.clone(),
        },
        hide_icons: hide_icons(o, &current.hide_icons),
        categories_enabled: flag("categoriesEnabled", current.categories_enabled),
    }
}

pub fn require_string(value: Option<&Value>, name: &str, max: usize) -> Result<String> {
    match value {
        Some(Value::String(s)) if !s.is_empty() => {
            if js_len(s) > max {
                Err(HttpError::new(400, format!("{name} is too long")))
            } else {
                Ok(s.clone())
            }
        }
        _ => Err(HttpError::new(400, format!("{name} is required"))),
    }
}

/// `typeof v === 'string' ? v.slice(0, max) : ''`
pub fn opt_string(value: Option<&Value>, max: usize) -> String {
    match value {
        Some(Value::String(s)) => crate::util::js_slice(s, max),
        _ => String::new(),
    }
}

// ------------------------------------------------------------------- PINs (shared/generator.ts)

fn is_obvious_pin(pin: &str) -> bool {
    let d: Vec<i32> = pin.bytes().map(|b| (b - b'0') as i32).collect();
    if d.len() >= 2 && d.iter().all(|x| *x == d[0]) {
        return true;
    }
    if d.len() >= 2 {
        let step = d[1] - d[0];
        if (step == 1 || step == -1) && d.windows(2).all(|w| w[1] - w[0] == step) {
            return true;
        }
    }
    if pin.len() % 2 == 0 && pin.len() >= 2 && pin == pin[..2].repeat(pin.len() / 2) {
        return true;
    }
    false
}

const COMMON_PINS: [&str; 16] =
    ["1004", "2000", "2001", "6969", "1122", "1313", "2580", "0852", "1357", "2468", "5683", "0007", "112233", "123321", "696969", "159753"];

pub fn is_weak_pin(pin: &str) -> bool {
    let half = &pin[..pin.len() / 2];
    let year = pin.len() == 4 && (pin.starts_with("19") || pin.starts_with("20"));
    is_obvious_pin(pin) || COMMON_PINS.contains(&pin) || year || (pin.len() % 2 == 0 && format!("{half}{half}") == pin)
}

pub fn validate_pin(pin: Option<&Value>, lengths: &[usize]) -> Result<String> {
    let pin = match pin {
        Some(Value::String(s)) if !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()) => s.clone(),
        _ => return Err(HttpError::new(400, "A PIN can only contain digits")),
    };
    if !lengths.contains(&pin.len()) {
        let (last, rest) = lengths.split_last().unwrap();
        let rest: Vec<String> = rest.iter().map(|n| n.to_string()).collect();
        let joined = if rest.is_empty() { last.to_string() } else { format!("{} or {last}", rest.join(", ")) };
        return Err(HttpError::new(400, format!("A PIN must be {joined} digits")));
    }
    if is_weak_pin(&pin) {
        return Err(HttpError::coded(400, "That PIN is one of the first an attacker would try. Pick a less predictable one.", "WEAK_PIN"));
    }
    Ok(pin)
}
