//! The JSON shapes of web/shared/types.ts. Field order follows the Node server, so blobs written
//! here look the same as ones written there.

use serde::{Deserialize, Deserializer, Serialize};
use serde_json::{Map, Value};

/// The types every version knows. The others are saved as a note with a `kind` (vault.rs, seal_entry):
/// apps up to 0.0.2 can't show a list with a type they don't know in it.
pub const FIRST_TYPES: [&str; 4] = ["login", "note", "apiKey", "recovery"];
pub const ENTRY_TYPES: [&str; 6] = ["login", "note", "apiKey", "recovery", "card", "identity"];

pub const CATEGORY_COLORS: [&str; 14] =
    ["gray", "red", "orange", "amber", "yellow", "lime", "green", "teal", "cyan", "blue", "indigo", "violet", "pink", "rose"];

/// Accepts any JSON number (JavaScript has only one kind) and keeps it as whole milliseconds.
pub fn lenient_i64<'de, D: Deserializer<'de>>(d: D) -> Result<i64, D::Error> {
    let v = Value::deserialize(d)?;
    Ok(v.as_i64().or_else(|| v.as_f64().map(|f| f as i64)).unwrap_or(0))
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct CustomField {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub label: String,
    #[serde(default)]
    pub value: String,
    #[serde(default)]
    pub hidden: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct HistoryItem {
    #[serde(default)]
    pub password: String,
    #[serde(deserialize_with = "lenient_i64", default)]
    pub changed_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Breach {
    #[serde(deserialize_with = "lenient_i64", default)]
    pub count: i64,
    #[serde(deserialize_with = "lenient_i64", default)]
    pub checked_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Strength {
    pub key: String,
    pub score: u8,
    pub crack_time: String,
}

/// A file kept with an item. Its contents are a separate encrypted row.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Attachment {
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(deserialize_with = "lenient_i64", default)]
    pub size: i64,
    #[serde(deserialize_with = "lenient_i64", default)]
    pub created_at: i64,
    /// Its own key (base64), so it stays readable when an older Keys, which doesn't know about files, changes the vault key.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub key: String,
}

pub const MAX_FILE_BYTES: usize = 10 * 1024 * 1024;
pub const MAX_FILES: usize = 10;
pub const MAX_WEBSITES: usize = 20;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Passkey {
    /// base64url
    pub credential_id: String,
    pub rp_id: String,
    /// base64url
    #[serde(default)]
    pub user_handle: String,
    #[serde(default)]
    pub user_name: String,
    #[serde(default)]
    pub user_display_name: String,
    /// PKCS#8, base64. Never sent to the app.
    pub private_key: String,
    #[serde(deserialize_with = "lenient_i64", default)]
    pub created_at: i64,
}

/// What the client sends for a new or edited item.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct EntryInput {
    #[serde(rename = "type")]
    pub kind: String,
    pub title: String,
    pub username: String,
    pub password: String,
    pub url: String,
    pub notes: String,
    pub codes: String,
    pub category_id: Option<String>,
    pub favorite: bool,
    pub icon: String,
    pub custom_fields: Vec<CustomField>,
    #[serde(default)]
    pub totp: String,
    #[serde(default)]
    pub urls: Vec<String>,
    #[serde(default)]
    pub details: Map<String, Value>,
}

impl EntryInput {
    /// A login with nothing but these.
    pub fn login(title: String, username: String, password: String, url: String) -> Self {
        EntryInput {
            kind: "login".into(),
            title,
            username,
            password,
            url,
            notes: String::new(),
            codes: String::new(),
            category_id: None,
            favorite: false,
            icon: String::new(),
            custom_fields: vec![],
            totp: String::new(),
            urls: vec![],
            details: Map::new(),
        }
    }
}

/// Everything inside an entry's ciphertext.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct EntryData {
    #[serde(rename = "type", default)]
    pub kind: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub username: String,
    #[serde(default)]
    pub password: String,
    #[serde(default)]
    pub url: String,
    #[serde(default)]
    pub notes: String,
    #[serde(default)]
    pub codes: String,
    #[serde(default)]
    pub category_id: Option<String>,
    #[serde(default)]
    pub favorite: bool,
    #[serde(default)]
    pub icon: String,
    #[serde(default)]
    pub custom_fields: Vec<CustomField>,
    /// Two-factor key: an otpauth:// link or the bare base32 secret.
    #[serde(default)]
    pub totp: String,
    /// Other websites this login also works on; `url` is the main one.
    #[serde(default)]
    pub urls: Vec<String>,
    /// A card's or identity's fields (details.rs).
    #[serde(default)]
    pub details: Map<String, Value>,
    /// Managed by their own requests, never by saving the item.
    #[serde(default)]
    pub attachments: Vec<Attachment>,
    #[serde(default)]
    pub passkeys: Vec<Passkey>,
    #[serde(deserialize_with = "lenient_i64", default)]
    pub password_updated_at: i64,
    #[serde(default)]
    pub history: Vec<HistoryItem>,
    #[serde(default)]
    pub breach: Option<Breach>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub strength: Option<Strength>,
    /// Anything a newer Keys added: carried through untouched.
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

impl EntryData {
    pub fn from_input(input: EntryInput) -> Self {
        EntryData {
            kind: input.kind,
            title: input.title,
            username: input.username,
            password: input.password,
            url: input.url,
            notes: input.notes,
            codes: input.codes,
            category_id: input.category_id,
            favorite: input.favorite,
            icon: input.icon,
            custom_fields: input.custom_fields,
            totp: input.totp,
            urls: input.urls,
            details: input.details,
            attachments: vec![],
            passkeys: vec![],
            password_updated_at: 0,
            history: vec![],
            breach: None,
            strength: None,
            extra: Map::new(),
        }
    }
    pub fn input(&self) -> EntryInput {
        EntryInput {
            kind: self.kind.clone(),
            title: self.title.clone(),
            username: self.username.clone(),
            password: self.password.clone(),
            url: self.url.clone(),
            notes: self.notes.clone(),
            codes: self.codes.clone(),
            category_id: self.category_id.clone(),
            favorite: self.favorite,
            icon: self.icon.clone(),
            custom_fields: self.custom_fields.clone(),
            totp: self.totp.clone(),
            urls: self.urls.clone(),
            details: self.details.clone(),
        }
    }
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Entry {
    #[serde(flatten)]
    pub data: EntryData,
    pub id: String,
    pub created_at: i64,
    pub updated_at: i64,
    pub revision: i64,
}

impl Entry {
    /// As the app gets it: a passkey's private key and a file's key stay here.
    pub fn public(&self) -> Value {
        let mut v = serde_json::json!(self);
        for p in v["passkeys"].as_array_mut().into_iter().flatten() {
            if let Some(o) = p.as_object_mut() {
                o.shift_remove("privateKey");
                o.shift_remove("userHandle");
            }
        }
        for a in v["attachments"].as_array_mut().into_iter().flatten().filter_map(Value::as_object_mut) {
            a.shift_remove("key");
        }
        v
    }
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct EntrySummary {
    pub id: String,
    #[serde(rename = "type")]
    pub kind: String,
    pub title: String,
    pub username: String,
    pub url: String,
    pub category_id: Option<String>,
    pub favorite: bool,
    pub icon: String,
    pub has_password: bool,
    pub has_totp: bool,
    pub created_at: i64,
    pub updated_at: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub deleted_at: Option<i64>,
}

impl EntrySummary {
    pub fn of(e: &Entry) -> Self {
        let subtitle = crate::details::subtitle(&e.data.kind, &e.data.details);
        EntrySummary {
            id: e.id.clone(),
            kind: e.data.kind.clone(),
            title: e.data.title.clone(),
            username: if subtitle.is_empty() { e.data.username.clone() } else { subtitle },
            url: e.data.url.clone(),
            category_id: e.data.category_id.clone(),
            favorite: e.data.favorite,
            icon: e.data.icon.clone(),
            has_password: !e.data.password.is_empty(),
            has_totp: !e.data.totp.is_empty(),
            created_at: e.created_at,
            updated_at: e.updated_at,
            deleted_at: None,
        }
    }
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Category {
    pub id: String,
    pub name: String,
    pub color: Option<String>,
    pub created_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CategoryData {
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub color: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct GeneratorOptions {
    pub mode: String,
    pub length: i64,
    pub lowercase: bool,
    pub uppercase: bool,
    pub digits: bool,
    pub symbols: bool,
    pub exclude_ambiguous: bool,
    pub words: i64,
    pub separator: String,
    pub capitalize: bool,
    pub include_number: bool,
    pub pin_length: i64,
}

impl Default for GeneratorOptions {
    fn default() -> Self {
        GeneratorOptions {
            mode: "random".into(),
            length: 20,
            lowercase: true,
            uppercase: true,
            digits: true,
            symbols: true,
            exclude_ambiguous: false,
            words: 5,
            separator: "-".into(),
            capitalize: true,
            include_number: true,
            pin_length: 6,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct HideIcons {
    pub login: bool,
    pub note: bool,
    #[serde(rename = "apiKey")]
    pub api_key: bool,
    pub recovery: bool,
    pub card: bool,
    pub identity: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Settings {
    pub auto_lock_minutes: i64,
    pub clipboard_clear_seconds: i64,
    pub outdated_days: i64,
    pub breach_check_enabled: bool,
    pub lock_on_hidden_seconds: i64,
    pub lock_on_sleep: bool,
    pub generator: GeneratorOptions,
    pub appearance: String,
    pub hide_icons: HideIcons,
    pub categories_enabled: bool,
}

impl Default for Settings {
    fn default() -> Self {
        Settings {
            auto_lock_minutes: 5,
            clipboard_clear_seconds: 30,
            outdated_days: 365,
            breach_check_enabled: false,
            lock_on_hidden_seconds: 0,
            lock_on_sleep: true,
            generator: GeneratorOptions::default(),
            appearance: "system".into(),
            hide_icons: HideIcons { login: false, note: true, api_key: true, recovery: true, card: true, identity: true },
            categories_enabled: true,
        }
    }
}

/// How the vault opens.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Credential {
    Password,
    Pin(u8),
    None,
}

impl Credential {
    pub fn kind(&self) -> &'static str {
        match self {
            Credential::Password => "password",
            Credential::Pin(_) => "pin",
            Credential::None => "none",
        }
    }
    pub fn to_json(&self) -> Value {
        match self {
            Credential::Password => serde_json::json!({ "type": "password" }),
            Credential::Pin(n) => serde_json::json!({ "type": "pin", "length": n }),
            Credential::None => serde_json::json!({ "type": "none" }),
        }
    }
    /// "master password" / "PIN", as the messages say it.
    pub fn label(&self) -> &'static str {
        match self {
            Credential::Pin(_) => "PIN",
            _ => "master password",
        }
    }
    pub fn is_short(&self) -> bool {
        matches!(self, Credential::Pin(_))
    }
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct StorageInfo {
    pub path: String,
    pub is_default: bool,
    pub available: bool,
    pub error: Option<String>,
    pub size: Option<u64>,
    pub can_browse: bool,
}
