//! The HTTP server: the same routes, guards and JSON as web/server (app.ts, routes.ts,
//! security.ts, extension.ts), so the React UI and the Chrome extension work unchanged.
//!
//! State lives in one mutex. Handlers never hold it across an await: slow work (Argon2,
//! zxcvbn, the network) happens with the lock released, and the state is checked again after,
//! as the Node server re-checks after each `await`.

use crate::auto_unlock::AutoUnlock;
use crate::crypto::{self, derive_key, new_kdf_params, random_id, random_token, safe_equal, sha256_b64, KdfKind, KdfParams, Key};
use crate::error::{HttpError, Result};
use crate::pin::{QuickUnlock, MAX_PIN_ATTEMPTS, WRAP_AAD};
use crate::sharing::{self, Presence};
use crate::storage::{self, Storage};
use crate::types::*;
use crate::util::{js_len, now_ms};
use crate::validate::*;
use crate::vault::{self, MIN_MASTER_LENGTH};
use crate::{audit, backups, favicon, import_export};
use axum::body::{Body, Bytes};
use axum::http::{HeaderMap, HeaderValue, Method, Request, StatusCode, Uri};
use axum::response::{IntoResponse, Response};
use hmac::{Hmac, Mac};
use parking_lot::Mutex;
use serde_json::{json, Map, Value};
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

pub const APP_VERSION: &str = env!("CARGO_PKG_VERSION");
const SESSION_HEADER: &str = "x-keys-session";
const API_HEADER: &str = "x-keys-request";
const EXTENSION_HEADER: &str = "x-keys-extension";
const EXTENSION_AUTH_HEADER: &str = "x-keys-extension-auth";
const EXTENSION_PROOF_HEADER: &str = "x-keys-proof";
const SKEW_MS: i64 = 2 * 60_000;
const PAIR_TTL_MS: i64 = 3 * 60_000;
const MAX_PENDING: usize = 5;
const CODE_ALPHABET: &[u8] = b"ABCDEFGHJKMNPQRSTUVWXYZ23456789";
const MAX_BACKUP_CHARS: usize = 250_000_000;
const MB: usize = 1024 * 1024;

/// Static files of the built UI (web/dist): path without the leading slash → bytes.
pub type Assets = Arc<dyn Fn(&str) -> Option<std::borrow::Cow<'static, [u8]>> + Send + Sync>;

/// The desktop app's updater, reached through `/api/app/update*`. The web server has none (404).
pub trait Updates: Send + Sync {
    /// `{ state, version, notes, ... }` for the UI's update toast.
    fn status(&self) -> Value;
    /// Install the downloaded update now and restart Keys.
    fn install(&self) -> std::result::Result<(), String>;
    /// Never offer this version again.
    fn skip(&self);
    /// Hide the offer; the update still installs when Keys quits.
    fn later(&self);
    /// "Check for updates" in Settings: looks now, and offers a skipped version again.
    fn check(&self) -> std::pin::Pin<Box<dyn std::future::Future<Output = Value> + Send>>;
}

pub struct Options {
    /// None: the default file (or location.json's). Some(":memory:"): tests.
    pub db_file: Option<String>,
    pub port: u16,
    pub assets: Option<Assets>,
    /// Leave "open on this computer" markers beside a database in a shared folder.
    pub presence: bool,
    pub updates: Option<Arc<dyn Updates>>,
}

struct Pending {
    code: String,
    origin: String,
    name: String,
    created_at: i64,
    approved: bool,
    token: Option<String>,
}

pub struct Core {
    pub storage: Storage,
    pub sessions: crate::session::Sessions,
    pub quick: QuickUnlock,
    pub auto: AutoUnlock,
    presence: Option<Presence>,
    vault_id: Option<String>,
    unlocking: bool,
    memory: bool,
    pending: Vec<(String, Pending)>,
    used_nonces: HashMap<String, i64>,
    mem_pairings: Map<String, Value>,
    icon_fetches: usize,
    breach_running: bool,
    importing: bool,
}

pub struct App {
    pub core: Mutex<Core>,
    origin: String,
    app_url: String,
    assets: Option<Assets>,
    updates: Option<Arc<dyn Updates>>,
}

impl Core {
    fn fingerprint(&mut self) -> Option<String> {
        if !self.storage.available() {
            return None;
        }
        let s = self.storage.store().ok()?;
        let c = s.get_meta("created_at").ok()?;
        let w = s.get_meta("wrapped_key").ok()?;
        Some(format!("{}|{}", c.unwrap_or_else(|| "null".into()), w.unwrap_or_else(|| "null".into())))
    }

    /// Another computer may have replaced the vault (or changed its key) in a shared folder: lock.
    fn after_reload(&mut self) {
        self.storage.after_request();
        if !self.storage.changed {
            return;
        }
        self.storage.changed = false;
        let now = self.fingerprint();
        if self.vault_id.is_some() && now != self.vault_id {
            self.sessions.lock();
            self.quick.disarm();
        }
        self.vault_id = now;
    }

    fn idle_ms(&mut self) -> i64 {
        match self.storage.store().and_then(vault::get_settings) {
            Ok(s) => s.auto_lock_minutes * 60_000,
            Err(_) => 0,
        }
    }

    fn lock(&mut self) {
        self.sessions.lock();
        self.vault_id = self.fingerprint();
    }

    fn open_session(&mut self, key: Key) -> String {
        let token = self.sessions.open(key);
        self.vault_id = self.fingerprint();
        token
    }

    fn key_for(&mut self, token: Option<&str>, touch: bool) -> Result<Key> {
        let idle = self.idle_ms();
        let was = self.sessions.is_open();
        let key = self.sessions.authorize(token, touch, idle);
        if was && !self.sessions.is_open() {
            self.vault_id = self.fingerprint();
        }
        key.ok_or_else(HttpError::locked)
    }

    fn expires_at(&mut self) -> Option<i64> {
        let idle = self.idle_ms();
        self.sessions.expires_at(idle)
    }

    fn store(&mut self) -> Result<&mut crate::db::Store> {
        self.storage.store()
    }

    fn credential(&mut self) -> Result<Credential> {
        vault::credential(self.store()?)
    }

    fn auto_id(&mut self) -> Option<String> {
        if !self.storage.available() {
            return None;
        }
        let path = self.storage.path().to_string();
        let s = self.storage.store().ok()?;
        let c = s.get_meta("created_at").ok()?;
        let w = s.get_meta("wrapped_key").ok()?;
        AutoUnlock::id(&path, c.as_deref(), w.as_deref())
    }

    fn pin_status(&mut self) -> Result<Value> {
        let length = if vault::is_initialized(self.store()?)? { vault::pin_length(self.store()?)? } else { None };
        Ok(match length {
            Some(l) if l != 0 => json!({ "length": l, "available": self.quick.armed(), "attemptsLeft": self.quick.attempts_left }),
            _ => Value::Null,
        })
    }

    fn status(&mut self, token: Option<&str>) -> Result<Value> {
        if !self.storage.available() {
            return Ok(json!({
                "storage": self.storage.info(), "initialized": false, "unlocked": false, "lockoutUntil": null,
                "expiresAt": null, "settings": null, "appearance": "system", "pin": null,
                "credential": { "type": "password" }, "autoUnlock": false, "recoveryKit": false,
            }));
        }
        let initialized = vault::is_initialized(self.store()?)?;
        let credential = if initialized { self.credential()? } else { Credential::Password };
        let unlocked = self.key_for(token, false).is_ok();
        let settings = vault::get_settings(self.store()?)?;
        let auto = initialized && credential != Credential::None && {
            let id = self.auto_id();
            self.auto.has(id.as_deref())
        };
        Ok(json!({
            "storage": self.storage.info(),
            "initialized": initialized,
            "unlocked": unlocked,
            "lockoutUntil": vault::lockout_until(self.store()?)?,
            "expiresAt": if unlocked { json!(self.expires_at()) } else { Value::Null },
            "settings": if unlocked { json!(settings) } else { Value::Null },
            "appearance": if initialized { settings.appearance.clone() } else { "system".into() },
            "pin": self.pin_status()?,
            "credential": credential.to_json(),
            "autoUnlock": auto,
            "recoveryKit": initialized && vault::has_recovery_kit(self.store()?)?,
        }))
    }

    fn opened(&mut self, token: Option<&str>, key: Key) -> Result<Value> {
        self.tidy_on_unlock(&key)?;
        let session = self.open_session(key);
        let mut out = self.status(token)?;
        out["sessionToken"] = json!(session);
        out["unlocked"] = json!(true);
        out["expiresAt"] = json!(self.expires_at());
        out["settings"] = json!(vault::get_settings(self.store()?)?);
        Ok(out)
    }

    // ------------------------------------------------------- automatic backups

    /// The automatic backup, and bringing an unreleased build's database up to date.
    fn tidy_on_unlock(&mut self, key: &Key) -> Result<()> {
        let unsettled = self.store()?.unsettled()?;
        self.back_up(unsettled);
        if unsettled {
            if let Err(e) = vault::settle_format(self.store()?, key) {
                eprintln!("Couldn’t update the database: {}", e.message);
            }
        }
        Ok(())
    }

    fn back_up(&mut self, force: bool) -> bool {
        self.storage.store().is_ok_and(|s| backups::back_up(s, force, &backups::dir()))
    }

    fn backup_list(&mut self) -> Result<Value> {
        let id = if self.storage.available() { self.store()?.get_meta("created_at")? } else { None };
        Ok(backups::list(id.as_deref(), &backups::dir()).iter().map(|b| b.to_json()).collect())
    }

    /// Older backups would still open with the old password: start again from here.
    fn restart_backups(&mut self) {
        if let Ok(id) = self.vault_key() {
            backups::forget(Some(&id), &backups::dir());
        }
        self.back_up(true);
    }

    // ------------------------------------------------------- browser pairings

    fn pairings_file() -> PathBuf {
        crate::db::config_dir().join("browsers.json")
    }

    fn vault_key(&mut self) -> Result<String> {
        Ok(self.store()?.get_meta("created_at")?.unwrap_or_default())
    }

    fn read_all_pairings(&self) -> Map<String, Value> {
        if self.memory {
            return self.mem_pairings.clone();
        }
        std::fs::read_to_string(Self::pairings_file())
            .ok()
            .and_then(|t| serde_json::from_str::<Value>(&t).ok())
            .and_then(|v| if let Value::Object(m) = v { Some(m) } else { None })
            .unwrap_or_default()
    }

    fn read_pairings(&mut self) -> Result<Vec<Value>> {
        let id = self.vault_key()?;
        Ok(self.read_all_pairings().get(&id).and_then(|l| l.as_array()).cloned().unwrap_or_default())
    }

    fn write_pairings(&mut self, list: Vec<Value>) -> Result<()> {
        let id = self.vault_key()?;
        let mut all = self.read_all_pairings();
        all.insert(id, Value::Array(list));
        if self.memory {
            self.mem_pairings = all;
            return Ok(());
        }
        let file = Self::pairings_file();
        let fail = || HttpError::new(500, "Keys couldn’t save the browser connection");
        if let Some(dir) = file.parent() {
            crate::db::create_private_dir(dir);
        }
        let tmp = file.with_extension("json.tmp");
        storage::write_private(&tmp, Value::Object(all).to_string().as_bytes()).map_err(|_| fail())?;
        std::fs::rename(&tmp, &file).map_err(|_| fail())
    }

    fn sweep(&mut self) {
        let now = now_ms();
        self.pending.retain(|(_, p)| now - p.created_at <= PAIR_TTL_MS);
    }
}

fn public_pairing(p: &Value) -> Value {
    json!({ "id": p.get("id"), "name": p.get("name"), "createdAt": p.get("createdAt"), "lastUsedAt": p.get("lastUsedAt") })
}

// ===================================================================== setup

impl App {
    pub fn new(opts: Options) -> Arc<App> {
        let memory = opts.db_file.as_deref() == Some(crate::db::MEMORY);
        let storage = if memory { Storage::memory() } else { Storage::new(opts.db_file.clone(), Some(storage::pointer_file())) };
        let mut core = Core {
            storage,
            sessions: Default::default(),
            quick: Default::default(),
            auto: AutoUnlock::new(memory),
            presence: (opts.presence && !memory).then(Presence::new),
            vault_id: None,
            unlocking: false,
            memory,
            pending: vec![],
            used_nonces: HashMap::new(),
            mem_pairings: Map::new(),
            icon_fetches: 0,
            breach_running: false,
            importing: false,
        };
        core.vault_id = core.fingerprint();
        let origin = format!("http://127.0.0.1:{}", opts.port);
        Arc::new(App { core: Mutex::new(core), app_url: origin.clone(), origin, assets: opts.assets, updates: opts.updates })
    }

    /// Idle auto-lock and presence markers, as the Node server's timers do.
    pub fn spawn_timers(self: &Arc<Self>) {
        let app = self.clone();
        tokio::spawn(async move {
            let mut tick = tokio::time::interval(Duration::from_secs(1));
            let mut seconds = 0u64;
            loop {
                tick.tick().await;
                let mut c = app.core.lock();
                let idle = c.idle_ms();
                let was = c.sessions.is_open();
                c.sessions.tick(now_ms(), idle);
                if was && !c.sessions.is_open() {
                    c.vault_id = c.fingerprint();
                }
                if seconds % 60 == 0 {
                    let target = if c.storage.available() && !c.storage.is_default() { Some(c.storage.path().to_string()) } else { None };
                    if let Some(p) = c.presence.as_mut() {
                        p.beat(target.as_deref());
                    }
                }
                seconds += 1;
            }
        });
    }

    /// Wipes the key and removes this computer's presence marker.
    pub fn shutdown(&self) {
        let mut c = self.core.lock();
        c.sessions.lock();
        c.quick.disarm();
        if let Some(p) = c.presence.as_mut() {
            p.clear();
        }
        c.storage.close();
    }

    pub fn router(self: &Arc<Self>) -> axum::Router {
        let app = self.clone();
        axum::Router::new()
            .fallback(move |req: Request<Body>| {
                // On its own task: a browser that hangs up mid-request would otherwise drop the
                // handler half-way, leaving "an unlock is already in progress" set for good.
                let work = tokio::spawn(app.clone().handle(req));
                async move { work.await.unwrap_or_else(|_| HttpError::internal().into_response()) }
            })
            .layer(axum::extract::DefaultBodyLimit::disable())
    }

    /// Runs `f` with the state locked, picking up other devices' changes before and after.
    fn with<T>(&self, f: impl FnOnce(&mut Core) -> Result<T>) -> Result<T> {
        let mut c = self.core.lock();
        c.storage.check_for_changes();
        c.after_reload();
        let out = f(&mut c);
        c.after_reload();
        out
    }
}

// ===================================================================== requests

struct Req {
    method: Method,
    path: String,
    original_url: String,
    headers: HeaderMap,
    body: Bytes,
    query: Vec<(String, String)>,
}

impl Req {
    fn header(&self, name: &str) -> Option<&str> {
        self.headers.get(name).and_then(|v| v.to_str().ok())
    }
    fn token(&self) -> Option<String> {
        self.header(SESSION_HEADER).map(String::from)
    }
    fn limit(&self, max: usize) -> Result<()> {
        if self.body.len() > max {
            return Err(HttpError::new(413, "Request is too large"));
        }
        Ok(())
    }
    /// express.json(): parsed when the request says it's JSON, else nothing.
    fn json(&self, max: usize) -> Result<Value> {
        self.limit(max)?;
        let is_json = self.header("content-type").is_some_and(|c| c.to_lowercase().contains("json"));
        if !is_json || self.body.is_empty() {
            return Ok(Value::Null);
        }
        let v: Value = serde_json::from_slice(&self.body).map_err(|_| HttpError::new(400, "Malformed JSON"))?;
        if !v.is_object() && !v.is_array() {
            return Err(HttpError::new(400, "Malformed JSON"));
        }
        Ok(v)
    }
}

fn json_response(status: u16, v: Value) -> Response {
    let mut res = (StatusCode::from_u16(status).unwrap(), axum::Json(v)).into_response();
    res.headers_mut().insert("cache-control", HeaderValue::from_static("no-store"));
    res
}

fn ok(v: Value) -> Result<Response> {
    Ok(json_response(200, v))
}

fn security_headers(h: &mut HeaderMap) {
    let csp = "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; font-src 'self'; connect-src 'self'; object-src 'none'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'";
    h.insert("content-security-policy", HeaderValue::from_static(csp));
    h.insert("x-content-type-options", HeaderValue::from_static("nosniff"));
    h.insert("x-frame-options", HeaderValue::from_static("DENY"));
    h.insert("referrer-policy", HeaderValue::from_static("no-referrer"));
    h.insert("cross-origin-opener-policy", HeaderValue::from_static("same-origin"));
    h.insert("cross-origin-resource-policy", HeaderValue::from_static("same-origin"));
    h.insert("permissions-policy", HeaderValue::from_static("camera=(), microphone=(), geolocation=(), payment=(), usb=()"));
}

fn hostname_of(host: &str) -> Option<String> {
    url::Url::parse(&format!("http://{host}")).ok().and_then(|u| u.host_str().map(|h| h.to_lowercase()))
}

fn decode(s: &str) -> String {
    percent_encoding::percent_decode_str(s).decode_utf8_lossy().into_owned()
}

async fn derive(password: String, kdf: KdfParams) -> Result<Key> {
    tokio::task::spawn_blocking(move || derive_key(&password, &kdf)).await.map_err(|_| HttpError::internal())?
}

impl App {
    async fn handle(self: Arc<Self>, req: Request<Body>) -> Response {
        let (parts, body) = req.into_parts();
        let host = parts.headers.get("host").and_then(|h| h.to_str().ok()).unwrap_or("").to_string();
        let mut res = match hostname_of(&host) {
            Some(h) if ["localhost", "127.0.0.1", "[::1]", "::1"].contains(&h.as_str()) => {
                // Bodies up to the import limit; each route checks its own.
                match axum::body::to_bytes(body, 270 * MB).await {
                    Ok(bytes) => {
                        let uri: Uri = parts.uri.clone();
                        let query = uri.query().map(|q| url::form_urlencoded::parse(q.as_bytes()).into_owned().collect()).unwrap_or_default();
                        let r = Req {
                            method: parts.method.clone(),
                            path: uri.path().to_string(),
                            original_url: uri.path_and_query().map(|p| p.as_str().to_string()).unwrap_or_else(|| uri.path().to_string()),
                            headers: parts.headers.clone(),
                            body: bytes,
                            query,
                        };
                        self.dispatch(r, &host).await
                    }
                    Err(_) => HttpError::new(413, "Request is too large").into_response(),
                }
            }
            _ => (StatusCode::MISDIRECTED_REQUEST, [("content-type", "text/plain; charset=utf-8")], "Keys only answers on localhost").into_response(),
        };
        security_headers(res.headers_mut());
        res
    }

    async fn dispatch(self: &Arc<Self>, r: Req, host: &str) -> Response {
        let path = r.path.clone();
        if path == "/api/extension" || path.starts_with("/api/extension/") {
            let mut res = match self.extension(&r).await {
                Ok(res) => res,
                Err(e) => e.into_response(),
            };
            res.headers_mut().insert("cache-control", HeaderValue::from_static("no-store"));
            return res;
        }
        if path == "/api" || path.starts_with("/api/") {
            let origin = r.header("origin");
            let site = r.header("sec-fetch-site");
            if r.method == Method::OPTIONS
                || r.header(API_HEADER) != Some("1")
                || origin.is_some_and(|o| o != self.origin)
                || site.is_some_and(|s| s != "same-origin")
            {
                return HttpError::coded(403, "Request blocked", "FORBIDDEN").into_response();
            }
            return match self.api(&r).await {
                Ok(res) => res,
                Err(e) => e.into_response(),
            };
        }
        self.static_file(&r, host)
    }

    fn static_file(&self, r: &Req, host: &str) -> Response {
        let Some(assets) = &self.assets else { return StatusCode::NOT_FOUND.into_response() };
        if r.method != Method::GET && r.method != Method::HEAD {
            return StatusCode::NOT_FOUND.into_response();
        }
        if host.to_lowercase().starts_with("localhost") {
            let rest = &host["localhost".len()..];
            if rest.is_empty() || (rest.starts_with(':') && rest[1..].bytes().all(|b| b.is_ascii_digit())) {
                let loc = format!("http://127.0.0.1{rest}{}", r.original_url);
                return (StatusCode::FOUND, [("location", loc)]).into_response();
            }
        }
        let rel = decode(r.path.trim_start_matches('/'));
        let safe = !rel.split('/').any(|seg| seg == ".." || seg.starts_with('.')) && !rel.is_empty();
        if safe {
            if let Some(bytes) = assets(&rel) {
                let mime = mime_guess::from_path(&rel).first_or_octet_stream();
                let cache = if rel.starts_with("assets/") { "public, max-age=31536000, immutable" } else { "public, max-age=3600" };
                return ([("content-type", mime.essence_str().to_string()), ("cache-control", cache.to_string())], bytes.into_owned()).into_response();
            }
        }
        match assets("index.html") {
            Some(index) => ([("content-type", "text/html; charset=utf-8"), ("cache-control", "no-cache")], index.into_owned()).into_response(),
            None => StatusCode::NOT_FOUND.into_response(),
        }
    }
}

// ===================================================================== password checks

impl App {
    /// One guess at a time with exponential backoff (vault.ts oneGuessAtATime + unwrap).
    /// `then` runs with the state locked and gets the vault key, or None for a wrong password.
    async fn guess<T>(&self, password: String, then: impl FnOnce(&mut Core, Option<Key>) -> Result<T>) -> Result<T> {
        let (kdf, wrapped, path) = self.with(|c| {
            if vault::lockout_until(c.store()?)?.is_some() {
                return Err(HttpError::coded(429, "Too many failed attempts. Try again later.", "LOCKED_OUT"));
            }
            if c.unlocking {
                return Err(HttpError::new(429, "An unlock is already in progress"));
            }
            let (kdf, wrapped) = vault::read_kdf(c.store()?)?;
            c.unlocking = true;
            Ok((kdf, wrapped, c.storage.path().to_string()))
        })?;
        let kek = derive(password, kdf).await;
        self.with(|c| {
            c.unlocking = false;
            let kek = kek?;
            let same = c.storage.available() && c.storage.path() == path && c.store()?.get_meta("wrapped_key")?.as_deref() == Some(wrapped.as_str());
            if !same {
                return Err(HttpError::new(409, "The database changed meanwhile. Try again."));
            }
            let dek = vault::unwrap_dek(&kek, &wrapped);
            then(c, dek)
        })
    }

    async fn verify_password(&self, password: String) -> Result<bool> {
        self.guess(password, |c, dek| {
            let s = c.store()?;
            match dek {
                None => {
                    vault::record_failure(s)?;
                    Ok(false)
                }
                Some(_) => {
                    vault::clear_failures(s)?;
                    Ok(true)
                }
            }
        })
        .await
    }

    async fn unlock_vault(&self, password: String) -> Result<Key> {
        self.guess(password, |c, dek| match dek {
            None => {
                let cred = c.credential()?;
                if cred == Credential::None {
                    return Err(HttpError::new(400, "This database could not be opened"));
                }
                vault::record_failure(c.store()?)?;
                Err(HttpError::coded(401, format!("Incorrect {}", cred.label()), "BAD_PASSWORD"))
            }
            Some(dek) => {
                vault::clear_failures(c.store()?)?;
                Ok(dek)
            }
        })
        .await
    }

    /// Wraps a copy of the vault key under the PIN, in memory only.
    async fn arm_pin(&self, dek: &[u8], pin: String) -> Result<()> {
        let dek: Key = zeroize::Zeroizing::new(dek.to_vec());
        let kdf = QuickUnlock::fresh_kdf();
        let generation = {
            let mut c = self.core.lock();
            c.quick.generation += 1;
            c.quick.generation
        };
        let key = derive(pin.clone(), kdf.clone()).await?;
        let mut c = self.core.lock();
        if generation != c.quick.generation {
            return Ok(());
        }
        c.quick.disarm();
        c.quick.wrapped = Some(crypto::encrypt(&key, &dek, WRAP_AAD)?);
        c.quick.kdf = Some(kdf);
        c.quick.length = pin.len();
        c.quick.attempts_left = MAX_PIN_ATTEMPTS;
        Ok(())
    }

    async fn rearm_pin(&self, key: &Key) -> Result<()> {
        let pin = self.with(|c| vault::read_pin(c.store()?, key))?;
        if let Some(pin) = pin {
            self.arm_pin(key, pin).await?;
        }
        Ok(())
    }

    async fn quick_unlock(&self, pin: String) -> Result<Option<Key>> {
        let (kdf, wrapped) = {
            let mut c = self.core.lock();
            let (Some(kdf), Some(wrapped)) = (c.quick.kdf.clone(), c.quick.wrapped.clone()) else {
                return Err(HttpError::coded(409, "PIN unlock isn’t available right now. Use your master password.", "PIN_UNAVAILABLE"));
            };
            if c.quick.busy {
                return Err(HttpError::new(429, "An unlock is already in progress"));
            }
            c.quick.busy = true;
            (kdf, wrapped)
        };
        let key = derive(pin, kdf).await;
        let mut c = self.core.lock();
        c.quick.busy = false;
        let key = key?;
        if c.quick.wrapped.as_ref() != Some(&wrapped) {
            return Ok(None);
        }
        match crypto::decrypt(&key, &wrapped, WRAP_AAD) {
            Ok(dek) => {
                c.quick.attempts_left = MAX_PIN_ATTEMPTS;
                Ok(Some(dek))
            }
            Err(_) => {
                c.quick.attempts_left -= 1;
                if c.quick.attempts_left <= 0 {
                    c.quick.disarm();
                }
                Ok(None)
            }
        }
    }

    /// Changing which file Keys uses needs the current credential (routes.ts requireCurrent).
    async fn require_current(&self, r: &Req, body: &Value) -> Result<()> {
        let token = r.token();
        let need = self.with(|c| {
            if !c.storage.available() || !vault::is_initialized(c.store()?)? {
                return Ok(None);
            }
            let cred = c.credential()?;
            if cred == Credential::None {
                c.key_for(token.as_deref(), true)?;
                return Ok(None);
            }
            Ok(Some(cred.label()))
        })?;
        let Some(name) = need else { return Ok(()) };
        let current = opt_string(body.get("current"), 1024);
        if current.is_empty() {
            return Err(HttpError::new(400, format!("Enter your {name} to change the database")));
        }
        if !self.verify_password(current).await? {
            return Err(HttpError::coded(401, format!("Incorrect {name}"), "BAD_PASSWORD"));
        }
        Ok(())
    }

    /// For actions that need the credential once more (purge, export, auto-unlock...).
    // ------------------------------------------------- the Mac app, in this process only (never over HTTP)

    /// Which vault a Touch ID key belongs to. It changes with the password, so an old key stops matching.
    pub fn device_id(&self) -> Option<String> {
        self.with(|c| Ok(if c.credential()? == Credential::None { None } else { c.auto_id() })).ok().flatten()
    }

    /// The vault key, for the Mac app to seal in the Secure Enclave. Asks for the password or PIN first.
    pub async fn device_key(&self, token: Option<&str>, body: &Value) -> Result<(String, Key)> {
        self.with(|c| c.key_for(token, true).map(|_| ()))?;
        if self.confirm(body, "current", |name| format!("Enter your {name}")).await? == Credential::None {
            return Err(HttpError::new(409, "This vault already opens without a password or PIN"));
        }
        self.with(|c| Ok((c.auto_id().ok_or_else(|| HttpError::new(409, "The database isn’t available"))?, c.key_for(token, false)?)))
    }

    /// Opens the vault `id` with the key Touch ID released.
    pub fn unlock_with_key(&self, token: Option<&str>, id: &str, key: Key) -> Result<Value> {
        self.with(|c| {
            if key.len() != 32 || c.auto_id().as_deref() != Some(id) {
                return Err(HttpError::coded(401, "Touch ID needs to be set up again in Settings", "TOUCH_ID_STALE"));
            }
            c.opened(token, key)
        })
    }

    /// The Mac is going to sleep or its screen locked: true if that locked Keys.
    pub fn sleep_lock(&self) -> bool {
        self.with(|c| {
            let on = c.sessions.is_open() && vault::get_settings(c.store()?)?.lock_on_sleep;
            if on {
                c.lock();
            }
            Ok(on)
        })
        .unwrap_or(false)
    }

    async fn confirm(&self, body: &Value, field: &str, missing: impl FnOnce(&str) -> String) -> Result<Credential> {
        let cred = self.with(|c| c.credential())?;
        if cred != Credential::None {
            let current = opt_string(body.get(field), 1024);
            if current.is_empty() {
                return Err(HttpError::new(400, missing(cred.label())));
            }
            if !self.verify_password(current).await? {
                return Err(HttpError::coded(401, format!("Incorrect {}", cred.label()), "BAD_PASSWORD"));
            }
        }
        Ok(cred)
    }
}

fn check_credential(value: &str, kind: Option<&Value>) -> Result<Credential> {
    if kind.and_then(|k| k.as_str()) == Some("pin") {
        let pin = validate_pin(Some(&json!(value)), &[4, 6])?;
        return Ok(Credential::Pin(pin.len() as u8));
    }
    if js_len(value) < MIN_MASTER_LENGTH {
        return Err(HttpError::new(400, format!("Master password must be at least {MIN_MASTER_LENGTH} characters")));
    }
    if crate::strength::check_strength(value, &[]).score < 3 {
        return Err(HttpError::new(400, "Master password is too easy to guess. Use a longer passphrase."));
    }
    Ok(Credential::Password)
}

fn item_ids(raw: Option<&Value>) -> Result<Vec<String>> {
    let fail = || HttpError::new(400, "Choose some items first");
    let list = raw.and_then(|v| v.as_array()).ok_or_else(fail)?;
    if list.is_empty() || list.len() > 10_000 {
        return Err(fail());
    }
    list.iter().map(|v| v.as_str().filter(|s| js_len(s) <= 64).map(String::from).ok_or_else(fail)).collect()
}

// ===================================================================== /api

impl App {
    async fn api(self: &Arc<Self>, r: &Req) -> Result<Response> {
        let segs: Vec<String> = r.path.trim_start_matches("/api").split('/').filter(|s| !s.is_empty()).map(decode).collect();
        let segs: Vec<&str> = segs.iter().map(|s| s.as_str()).collect();
        let m = r.method.clone();
        let token = r.token();
        let tok = token.as_deref();
        let get = m == Method::GET;
        let post = m == Method::POST;
        let put = m == Method::PUT;
        let del = m == Method::DELETE;

        match segs.as_slice() {
            ["status"] if get => ok(self.with(|c| c.status(tok))?),

            // ------------------------------------------------------- storage
            ["storage", op @ ("connect" | "create" | "default")] if post => {
                let body = r.json(MB)?;
                self.require_current(r, &body).await?;
                self.with(|c| {
                    match *op {
                        "connect" => c.storage.connect(body.get("path"))?,
                        "create" => c.storage.create(body.get("path"))?,
                        _ => c.storage.use_default()?,
                    };
                    c.lock();
                    c.quick.disarm();
                    ok(c.status(tok)?)
                })
            }
            ["storage", "retry"] if post => self.with(|c| {
                c.storage.retry()?;
                ok(c.status(tok)?)
            }),
            ["storage", "move"] if post => {
                let body = r.json(MB)?;
                self.with(|c| c.key_for(tok, true))?;
                self.require_current(r, &body).await?;
                self.with(|c| {
                    c.key_for(tok, false)?;
                    let before = c.auto_id();
                    let had = c.auto.has(before.as_deref());
                    c.storage.move_to(body.get("path"))?;
                    let moved = if had { c.auto_id() } else { None };
                    if let (Some(id), Ok(key)) = (moved, c.key_for(tok, false)) {
                        if c.auto.save(&id, &key).is_err() {
                            eprintln!("Could not carry automatic unlock to the moved database");
                        }
                    }
                    ok(c.status(tok)?)
                })
            }
            ["storage", "wipe"] if post => {
                let body = r.json(MB)?;
                self.with(|c| c.key_for(tok, true))?;
                self.require_current(r, &body).await?;
                self.with(|c| {
                    let id = c.auto_id();
                    let _ = c.auto.remove(id.as_deref());
                    let vault_id = c.store()?.get_meta("created_at")?;
                    c.store()?.wipe()?;
                    backups::forget(vault_id.as_deref(), &backups::dir());
                    c.lock();
                    c.quick.disarm();
                    ok(c.status(tok)?)
                })
            }
            // Not secret (names, dates and sizes), and needed when the database itself can't be opened.
            ["backups"] if get => self.with(|c| {
                if c.storage.available() && vault::is_initialized(c.store()?)? {
                    c.key_for(tok, false)?;
                }
                ok(c.backup_list()?)
            }),
            ["backups"] if post => self.with(|c| {
                c.key_for(tok, true)?;
                if !c.back_up(true) {
                    return Err(HttpError::new(500, "Keys couldn’t save a backup. Check the free space on this computer"));
                }
                ok(c.backup_list()?)
            }),
            // Goes back to a backup. Keys locks: the vault opens with the password it had then.
            ["backups", "restore"] if post => {
                let body = r.json(MB)?;
                let available = self.with(|c| {
                    let available = c.storage.available();
                    if available && vault::is_initialized(c.store()?)? {
                        c.key_for(tok, true)?;
                    }
                    Ok(available)
                })?;
                if available {
                    self.require_current(r, &body).await?;
                }
                self.with(|c| {
                    let name = body.get("name");
                    if available {
                        backups::restore_into(c.store()?, name, &backups::dir())?;
                    } else {
                        backups::restore_file(&c.storage.path().to_string(), name, &backups::dir())?;
                        c.storage.retry()?;
                    }
                    c.lock();
                    c.quick.disarm();
                    ok(c.status(tok)?)
                })
            }
            ["storage", "template"] if get => {
                use base64::Engine;
                let data = Storage::template()?;
                ok(json!({ "filename": "Keys.sqlite", "data": base64::engine::general_purpose::STANDARD.encode(data) }))
            }
            ["storage", "browse"] if post => {
                let body = r.json(MB)?;
                let mode = if body.get("mode").and_then(|m| m.as_str()) == Some("save") { "save" } else { "open" };
                ok(json!({ "path": storage::browse(mode).await? }))
            }

            // ------------------------------------------------------- setup / unlock
            ["setup"] if post => {
                let body = r.json(MB)?;
                let kind = body.get("type");
                let none = kind.and_then(|k| k.as_str()) == Some("none");
                let password = if none { String::new() } else { require_string(body.get("password"), "Master password", 1024)? };
                let cred = if none { Credential::None } else { check_credential(&password, kind)? };
                let (path, initialized) = self.with(|c| Ok((c.storage.path().to_string(), vault::is_initialized(c.store()?)?)))?;
                if initialized {
                    return Err(HttpError::new(409, "Setup is already done"));
                }
                let kdf = new_kdf_params(if cred.is_short() { KdfKind::Pin } else { KdfKind::Password });
                let kek = derive(password, kdf.clone()).await?;
                self.with(|c| {
                    if c.storage.path() != path {
                        return Err(HttpError::new(409, "The database changed during setup. Start again."));
                    }
                    let key = vault::setup_commit(c.store()?, &kdf, &kek, cred)?;
                    ok(c.opened(tok, key)?)
                })
            }
            ["unlock"] if post => {
                let body = r.json(MB)?;
                let none = self.with(|c| {
                    if !vault::is_initialized(c.store()?)? {
                        return Err(HttpError::new(409, "Setup isn’t finished yet"));
                    }
                    Ok(c.credential()? == Credential::None)
                })?;
                let password = if none { String::new() } else { require_string(body.get("password"), "Master password", 1024)? };
                let key = self.unlock_vault(password).await?;
                self.rearm_pin(&key).await?;
                ok(self.with(|c| c.opened(tok, key))?)
            }
            ["unlock", "pin"] if post => {
                let body = r.json(MB)?;
                self.with(|c| {
                    if !vault::is_initialized(c.store()?)? {
                        return Err(HttpError::new(409, "Setup isn’t finished yet"));
                    }
                    Ok(())
                })?;
                let pin = opt_string(body.get("pin"), 16);
                match self.quick_unlock(pin).await? {
                    Some(key) => ok(self.with(|c| c.opened(tok, key))?),
                    None => {
                        let (armed, left) = {
                            let c = self.core.lock();
                            (c.quick.armed(), c.quick.attempts_left)
                        };
                        if !armed {
                            return Err(HttpError::coded(401, "Too many wrong PINs. Use your master password to unlock.", "PIN_EXHAUSTED"));
                        }
                        let tries = if left == 1 { "try" } else { "tries" };
                        Err(HttpError::coded(401, format!("Wrong PIN. {left} {tries} left before the master password is needed."), "BAD_PIN"))
                    }
                }
            }
            // Forgot the password: the emergency kit's key, and what the vault should open with from now on.
            ["unlock", "recovery"] if post => {
                let body = r.json(MB)?;
                let recovery = require_string(body.get("recoveryKey"), "Recovery key", 200)?;
                let next = require_string(body.get("next"), "New password", 1024)?;
                let cred = check_credential(&next, body.get("type"))?;
                ok(self.recover(tok, recovery, next, cred).await?)
            }
            // A new emergency kit. The key is in this answer only; any earlier kit stops working.
            ["recovery-kit"] if post => {
                let body = r.json(MB)?;
                let cred = self.with(|c| {
                    c.key_for(tok, true)?;
                    c.credential()
                })?;
                if cred == Credential::None {
                    return Err(HttpError::new(409, "This vault opens without a password, so it needs no emergency kit"));
                }
                self.confirm(&body, "current", |name| format!("Enter your {name}")).await?;
                let before = self.with(|c| {
                    c.key_for(tok, true)?;
                    c.store()?.get_meta("wrapped_key")
                })?;
                let recovery = vault::new_recovery_key();
                let kdf = new_kdf_params(KdfKind::Password);
                let kek = derive(vault::clean_recovery_key(&recovery), kdf.clone()).await?;
                self.with(|c| {
                    let key = c.key_for(tok, false)?; // the vault may have locked meanwhile
                    if c.store()?.get_meta("wrapped_key")? != before {
                        return Err(HttpError::new(409, "The database changed meanwhile. Try again."));
                    }
                    vault::save_recovery(c.store()?, &key, &kdf, &kek)?;
                    ok(json!({ "recoveryKey": recovery, "path": c.storage.path(), "createdAt": now_ms() }))
                })
            }
            ["recovery-kit"] if del => self.with(|c| {
                c.key_for(tok, true)?;
                c.store()?.delete_meta("recovery")?;
                ok(c.status(tok)?)
            }),
            ["unlock", "auto"] if post => self.with(|c| {
                if !vault::is_initialized(c.store()?)? {
                    return Err(HttpError::new(409, "Setup isn’t finished yet"));
                }
                if c.credential()? == Credential::None {
                    return Err(HttpError::coded(401, "Use Unlock to open this vault", "NO_AUTO_UNLOCK"));
                }
                let id = c.auto_id();
                let key = c.auto.get(id.as_deref()).ok_or_else(|| HttpError::coded(401, "This computer doesn’t open Keys on its own", "NO_AUTO_UNLOCK"))?;
                ok(c.opened(tok, key)?)
            }),
            ["auto-unlock"] if post => {
                let body = r.json(MB)?;
                let cred = self.with(|c| {
                    c.key_for(tok, true)?;
                    c.credential()
                })?;
                if cred == Credential::None {
                    return Err(HttpError::new(409, "This vault already opens without a password or PIN"));
                }
                self.confirm(&body, "current", |name| format!("Enter your {name}")).await?;
                self.with(|c| {
                    let id = c.auto_id().ok_or_else(|| HttpError::new(409, "The database isn’t available"))?;
                    let key = c.key_for(tok, false)?;
                    c.auto.save(&id, &key).map_err(|_| HttpError::internal())?;
                    ok(c.status(tok)?)
                })
            }
            ["auto-unlock"] if del => self.with(|c| {
                c.key_for(tok, true)?;
                let id = c.auto_id();
                let _ = c.auto.remove(id.as_deref());
                ok(c.status(tok)?)
            }),

            // ------------------------------------------------------- PIN
            ["pin"] if post => {
                let body = r.json(MB)?;
                let cred = self.with(|c| {
                    c.key_for(tok, true)?;
                    c.credential()
                })?;
                match cred {
                    Credential::Pin(_) => return Err(HttpError::coded(409, "You already unlock with a PIN.", "PIN_VAULT")),
                    Credential::None => return Err(HttpError::new(409, "Set a master password before enabling quick unlock")),
                    _ => {}
                }
                let pin = validate_pin(body.get("pin"), &[4, 6])?;
                let master = require_string(body.get("masterPassword"), "Master password", 1024)?;
                if !self.verify_password(master).await? {
                    return Err(HttpError::coded(401, "Incorrect master password", "BAD_PASSWORD"));
                }
                let key = self.with(|c| {
                    let key = c.key_for(tok, true)?;
                    vault::save_pin(c.store()?, &key, &pin)?;
                    Ok(key)
                })?;
                self.arm_pin(&key, pin).await?;
                ok(json!({ "pin": self.with(|c| c.pin_status())? }))
            }
            ["pin"] if del => self.with(|c| {
                c.key_for(tok, true)?;
                c.store()?.delete_meta("pin")?;
                c.quick.disarm();
                ok(json!({ "pin": null }))
            }),
            ["lock"] if post => self.with(|c| {
                if c.key_for(tok, false).is_ok() {
                    c.lock();
                }
                ok(json!({ "ok": true }))
            }),
            ["session", "ping"] if post => self.with(|c| {
                c.key_for(tok, true)?;
                ok(json!({ "expiresAt": c.expires_at() }))
            }),

            // ------------------------------------------------------- sharing
            ["app"] if get => self.with(|c| {
                c.key_for(tok, false)?;
                ok(json!({ "version": APP_VERSION }))
            }),
            // Not secret, and the toast shows on the lock screen too: no session needed.
            ["app", "update", rest @ ..] if self.updates.is_some() => {
                let updates = self.updates.as_ref().unwrap();
                match rest {
                    [] if get => ok(updates.status()),
                    ["install"] if post => {
                        updates.install().map_err(|e| HttpError::coded(500, format!("The update couldn’t be installed: {e}"), "UPDATE_FAILED"))?;
                        ok(updates.status())
                    }
                    ["skip"] if post => {
                        updates.skip();
                        ok(updates.status())
                    }
                    ["later"] if post => {
                        updates.later();
                        ok(updates.status())
                    }
                    ["check"] if post => ok(updates.check().await),
                    _ => Err(HttpError::new(404, "Not found")),
                }
            }
            ["sync"] if get => self.with(|c| {
                c.key_for(tok, false)?;
                c.storage.check_for_changes();
                let file = if c.storage.available() && !c.storage.is_default() { Some(c.storage.path().to_string()) } else { None };
                let devices = c.presence.as_ref().map(|p| p.others(file.as_deref())).unwrap_or_default();
                let revision = c.storage.revision();
                let conflicts = sharing::find_conflicts(c.store()?);
                ok(json!({ "revision": revision, "devices": devices, "conflicts": conflicts }))
            }),
            ["sync", "merge"] if post => {
                let body = r.json(MB)?;
                self.with(|c| {
                    let key = c.key_for(tok, true)?;
                    let file = require_string(body.get("path"), "Copy", 4096)?;
                    ok(sharing::merge_conflict(c.store()?, &file, &key)?)
                })
            }

            // ------------------------------------------------------- tools
            ["tools", "strength"] if post => {
                let body = r.json(MB)?;
                let password = opt_string(body.get("password"), 1024);
                let inputs: Vec<String> = body
                    .get("userInputs")
                    .and_then(|u| u.as_array())
                    .map(|a| a.iter().filter_map(|s| s.as_str()).map(|s| crate::util::js_slice(s, 200)).collect())
                    .unwrap_or_default();
                let result = tokio::task::spawn_blocking(move || crate::strength::check_strength(&password, &inputs)).await.map_err(|_| HttpError::internal())?;
                ok(json!(result))
            }
            ["tools", "site-icon"] if post => {
                let body = r.json(MB)?;
                self.with(|c| {
                    c.key_for(tok, true)?;
                    if c.icon_fetches >= 4 {
                        return Err(HttpError::new(503, "Busy fetching other icons. Try again in a moment"));
                    }
                    c.icon_fetches += 1;
                    Ok(())
                })?;
                let url = opt_string(body.get("url"), 2048);
                let app = self.clone();
                let work = tokio::spawn(async move {
                    let out = favicon::fetch_site_icon(&url).await;
                    app.core.lock().icon_fetches -= 1;
                    out
                });
                match tokio::time::timeout(Duration::from_secs(15), work).await {
                    Ok(Ok(icon)) => ok(json!({ "icon": icon? })),
                    Ok(Err(_)) => Err(HttpError::internal()),
                    Err(_) => Err(HttpError::new(504, "The website took too long")),
                }
            }

            // ------------------------------------------------------- entries
            ["entries"] if get => self.with(|c| {
                let key = c.key_for(tok, false)?;
                ok(json!(vault::list_summaries(c.store()?, &key)?))
            }),
            ["entries"] if post => {
                let body = r.json(MB)?;
                self.with(|c| {
                    let key = c.key_for(tok, true)?;
                    let input = sanitize_entry_input(&body)?;
                    Ok(json_response(201, vault::create_entry(c.store()?, &key, input, Default::default())?.public()))
                })
            }
            ["entries", "delete"] if post => {
                let body = r.json(MB)?;
                self.with(|c| {
                    c.key_for(tok, true)?;
                    let ids = item_ids(body.get("ids"))?;
                    c.store()?.transaction(|s| ids.iter().try_for_each(|id| vault::delete_entry(s, id)))?;
                    ok(json!({ "deleted": ids.len() }))
                })
            }
            ["entries", "update"] if post => {
                let body = r.json(MB)?;
                self.with(|c| {
                    let key = c.key_for(tok, true)?;
                    let ids = item_ids(body.get("ids"))?;
                    let favorite = body.get("favorite");
                    let moving = body.as_object().is_some_and(|o| o.contains_key("categoryId"));
                    let category = body.get("categoryId").cloned().unwrap_or(Value::Null);
                    if favorite.is_some_and(|f| !f.is_boolean()) {
                        return Err(HttpError::new(400, "Invalid favourite value"));
                    }
                    if moving && !category.is_null() && category.as_str().is_none_or(|s| js_len(s) > 64) {
                        return Err(HttpError::new(400, "Invalid category"));
                    }
                    if favorite.is_none() && !moving {
                        return Err(HttpError::new(400, "Nothing to change"));
                    }
                    c.store()?.transaction(|s| {
                        for id in &ids {
                            let entry = vault::get_entry(s, &key, id)?;
                            let mut input = sanitize_entry_input(&json!(entry))?;
                            if let Some(f) = favorite.and_then(|f| f.as_bool()) {
                                input.favorite = f;
                            }
                            if moving {
                                input.category_id = category.as_str().map(String::from);
                            }
                            vault::update_entry(s, &key, id, input)?;
                        }
                        Ok(())
                    })?;
                    ok(json!({ "updated": ids.len() }))
                })
            }
            ["entries", id] if get => self.with(|c| {
                let key = c.key_for(tok, true)?;
                ok(vault::get_entry(c.store()?, &key, id)?.public())
            }),
            ["entries", id] if put => {
                let body = r.json(MB)?;
                self.with(|c| {
                    let key = c.key_for(tok, true)?;
                    let input = sanitize_entry_input(&body)?;
                    let entry = c.store()?.transaction(|s| {
                        let current = vault::get_entry(s, &key, id)?;
                        let changed = match (body.get("baseRevision"), body.get("baseUpdatedAt")) {
                            (Some(Value::Number(rev)), _) => rev.as_f64() != Some(current.revision as f64),
                            (_, Some(Value::Number(base))) => base.as_f64() != Some(current.updated_at as f64),
                            _ => false,
                        };
                        if changed {
                            return Err(HttpError::coded(
                                409,
                                "This item changed elsewhere after you opened it. Close it and open it again to see the latest, then make your change.",
                                "CHANGED",
                            ));
                        }
                        vault::update_entry(s, &key, id, input)
                    })?;
                    ok(entry.public())
                })
            }
            ["entries", id] if del => self.with(|c| {
                c.key_for(tok, true)?;
                vault::delete_entry(c.store()?, id)?;
                ok(json!({ "ok": true }))
            }),
            ["entries", id, "icon"] if put => {
                let body = r.json(MB)?;
                self.with(|c| {
                    let key = c.key_for(tok, true)?;
                    let icon = sanitize_icon(body.get("icon"))?;
                    let s = c.store()?;
                    vault::get_entry(s, &key, id)?;
                    let automatic = body.get("onlyIfEmpty") == Some(&Value::Bool(true));
                    let expected = body.get("expectedUrl").cloned();
                    let only_if = move |d: &EntryData| d.icon.is_empty() && expected.as_ref().is_none_or(|u| u.as_str() == Some(d.url.as_str()));
                    vault::patch_entry(s, &key, id, |d| d.icon = icon, if automatic { Some(&only_if) } else { None }, !automatic)?;
                    ok(vault::get_entry(s, &key, id)?.public())
                })
            }
            ["entries", id, "history"] if del => self.with(|c| {
                let key = c.key_for(tok, true)?;
                ok(vault::clear_history(c.store()?, &key, id)?.public())
            }),
            // ------------------------------------------------------- files, passkeys
            ["entries", id, "files"] if post => {
                let body = r.json(15 * MB)?;
                self.with(|c| {
                    let key = c.key_for(tok, true)?;
                    let data = body.get("data").and_then(|d| d.as_str()).ok_or_else(|| HttpError::new(400, "Choose a file"))?;
                    let entry = vault::add_file(c.store()?, &key, id, &clean_file_name(body.get("name")), &crypto::b64_lenient(data))?;
                    Ok(json_response(201, entry.public()))
                })
            }
            ["entries", id, "files", file] if get => self.with(|c| {
                use base64::Engine;
                let key = c.key_for(tok, true)?;
                let (name, data) = vault::read_file(c.store()?, &key, id, file)?;
                ok(json!({ "name": name, "data": base64::engine::general_purpose::STANDARD.encode(&data) }))
            }),
            ["entries", id, "files", file] if del => self.with(|c| {
                let key = c.key_for(tok, true)?;
                ok(vault::remove_file(c.store()?, &key, id, file)?.public())
            }),
            ["entries", id, "passkeys", credential] if del => self.with(|c| {
                let key = c.key_for(tok, true)?;
                let s = c.store()?;
                vault::patch_entry(s, &key, id, |d| d.passkeys.retain(|p| p.credential_id != *credential), None, true)?;
                ok(vault::get_entry(s, &key, id)?.public())
            }),


            // ------------------------------------------------------- trash
            ["trash"] if get => self.with(|c| {
                let key = c.key_for(tok, false)?;
                ok(json!(vault::list_trash(c.store()?, &key)?))
            }),
            ["trash", "restore"] if post => {
                let body = r.json(MB)?;
                self.with(|c| {
                    let key = c.key_for(tok, true)?;
                    let ids = item_ids(body.get("ids"))?;
                    vault::restore_entries(c.store()?, &key, &ids)?;
                    ok(json!({ "restored": ids.len() }))
                })
            }
            ["trash", "purge"] if post => {
                let body = r.json(MB)?;
                self.with(|c| c.key_for(tok, true))?;
                let all = body.get("all") == Some(&Value::Bool(true));
                let ids = if all { None } else { Some(item_ids(body.get("ids"))?) };
                self.confirm(&body, "current", |name| format!("Enter your {name} to delete permanently")).await?;
                self.with(|c| {
                    let key = c.key_for(tok, false)?;
                    let targets = match ids {
                        Some(ids) => ids,
                        None => vault::list_trash(c.store()?, &key)?.into_iter().map(|e| e.id).collect(),
                    };
                    if !targets.is_empty() {
                        vault::purge_entries(c.store()?, &targets)?;
                    }
                    ok(json!({ "purged": targets.len() }))
                })
            }

            // ------------------------------------------------------- categories
            ["categories"] if get => self.with(|c| {
                let key = c.key_for(tok, false)?;
                ok(json!(vault::list_categories(c.store()?, &key)?))
            }),
            ["categories"] if post => {
                let body = r.json(MB)?;
                self.with(|c| {
                    let key = c.key_for(tok, true)?;
                    let name = sanitize_category_name(body.get("name"))?;
                    Ok(json_response(201, json!(vault::create_category(c.store()?, &key, &name)?)))
                })
            }
            ["categories", id] if put => {
                let body = r.json(MB)?;
                self.with(|c| {
                    let key = c.key_for(tok, true)?;
                    let color = match body.get("color") {
                        None => None,
                        Some(Value::Null) => Some(None),
                        Some(Value::String(s)) if CATEGORY_COLORS.contains(&s.as_str()) => Some(Some(s.clone())),
                        Some(_) => return Err(HttpError::new(400, "Unknown folder colour")),
                    };
                    let name = match body.get("name") {
                        None => None,
                        n => Some(sanitize_category_name(n)?),
                    };
                    ok(json!(vault::update_category(c.store()?, &key, id, name, color)?))
                })
            }
            ["categories", id] if del => self.with(|c| {
                let key = c.key_for(tok, true)?;
                vault::delete_category(c.store()?, &key, id)?;
                ok(json!({ "ok": true }))
            }),

            // ------------------------------------------------------- settings
            ["settings"] if get => self.with(|c| {
                c.key_for(tok, true)?;
                ok(json!(vault::get_settings(c.store()?)?))
            }),
            ["settings"] if put => {
                let body = r.json(MB)?;
                self.with(|c| {
                    c.key_for(tok, true)?;
                    let settings = vault::update_settings(c.store()?, &body)?;
                    ok(json!({ "settings": settings, "expiresAt": c.expires_at() }))
                })
            }
            ["account", "change-password"] if post => self.change_password(r, tok).await,

            // ------------------------------------------------------- audit
            ["audit"] if get => ok(self.audit_report(tok).await?),
            ["audit", "breaches"] if post => self.breaches(r, tok).await,

            // ------------------------------------------------------- import/export
            ["export"] if post => self.export(r, tok).await,
            ["import"] if post => self.import(r, tok).await,

            // ------------------------------------------------------- browsers (app side)
            ["browsers"] if get => self.with(|c| {
                c.key_for(tok, true)?;
                ok(json!(c.read_pairings()?.iter().map(public_pairing).collect::<Vec<_>>()))
            }),
            ["browsers", "approve"] if post => {
                let body = r.json(64 * 1024)?;
                self.with(|c| {
                    c.key_for(tok, true)?;
                    c.sweep();
                    let code: String = body.get("code").and_then(|v| v.as_str()).unwrap_or("").to_uppercase().chars().filter(|ch| ch.is_ascii_alphanumeric()).collect();
                    let idx = c.pending.iter().position(|(_, p)| !p.approved && code.len() == 6 && safe_equal(&p.code, &code));
                    let Some(idx) = idx else {
                        return Err(HttpError::coded(404, "That code doesn’t match. Check the code in the extension, or start again there", "BAD_CODE"));
                    };
                    let token = random_token();
                    let p = &c.pending[idx].1;
                    let pairing = json!({
                        "id": random_id(), "name": p.name, "createdAt": now_ms(), "lastUsedAt": null,
                        "hash": sha256_b64(token.as_bytes()), "origin": p.origin,
                    });
                    let mut list = c.read_pairings()?;
                    list.push(pairing.clone());
                    c.write_pairings(list)?;
                    let p = &mut c.pending[idx].1;
                    p.approved = true;
                    p.token = Some(token);
                    ok(public_pairing(&pairing))
                })
            }
            ["browsers", id] if del => self.with(|c| {
                c.key_for(tok, true)?;
                let list = c.read_pairings()?;
                if !list.iter().any(|p| p.get("id").and_then(|i| i.as_str()) == Some(id)) {
                    return Err(HttpError::new(404, "That browser isn’t connected"));
                }
                c.write_pairings(list.into_iter().filter(|p| p.get("id").and_then(|i| i.as_str()) != Some(id)).collect())?;
                ok(json!({ "ok": true }))
            }),

            _ => Err(HttpError::new(404, "Not found")),
        }
    }

    async fn change_password(&self, r: &Req, tok: Option<&str>) -> Result<Response> {
        let body = r.json(MB)?;
        let current_type = self.with(|c| {
            c.key_for(tok, true)?;
            c.credential()
        })?;
        let kind = body.get("type");
        let current = if current_type == Credential::None { String::new() } else { require_string(body.get("current"), "Current password", 1024)? };
        let none = kind.and_then(|k| k.as_str()) == Some("none");
        let next = if none { String::new() } else { require_string(body.get("next"), "New password", 1024)? };
        let cred = if none { Credential::None } else { check_credential(&next, kind)? };
        if current == next {
            return Err(HttpError::new(400, "The new one must be different"));
        }
        let (before, had_auto, previous) = self.with(|c| {
            let before = c.auto_id();
            let had = c.auto.has(before.as_deref());
            let prev = c.store()?.get_meta("wrapped_key")?.unwrap_or_default();
            Ok((before, had, prev))
        })?;
        // Check the current credential (one guess, with backoff), then derive the new key.
        let old_dek = self
            .guess(current, |c, dek| match dek {
                None => {
                    let t = c.credential()?;
                    if t == Credential::None {
                        return Err(HttpError::new(400, "This database could not be opened"));
                    }
                    vault::record_failure(c.store()?)?;
                    let what = if matches!(t, Credential::Pin(_)) { "PIN" } else { "master password" };
                    Err(HttpError::coded(401, format!("Current {what} is incorrect"), "BAD_PASSWORD"))
                }
                Some(d) => Ok(d),
            })
            .await?;
        let kdf = new_kdf_params(if cred.is_short() { KdfKind::Pin } else { KdfKind::Password });
        let kek = derive(next, kdf.clone()).await?;
        let (key, pin) = self.with(|c| {
            let key = vault::change_password_commit(c.store()?, &old_dek, &previous, &kdf, &kek, cred)?;
            c.quick.disarm();
            c.restart_backups();
            let pin = vault::read_pin(c.store()?, &key)?;
            if had_auto {
                let _ = c.auto.remove(before.as_deref());
                let after = c.auto_id();
                if let (Some(after), true) = (after, current_type != Credential::None && cred != Credential::None) {
                    if c.auto.save(&after, &key).is_err() {
                        eprintln!("Could not update automatic unlock after changing the credential");
                    }
                }
            }
            if c.key_for(tok, false).is_ok() {
                c.sessions.rekey(key.clone());
                c.vault_id = c.fingerprint();
                Ok((Some(key), pin))
            } else {
                c.lock();
                Ok((None, None))
            }
        })?;
        if let (Some(key), Some(pin)) = (key, pin) {
            self.arm_pin(&key, pin).await?;
        }
        ok(self.with(|c| Ok(json!({ "ok": true, "credential": c.credential()?.to_json(), "pin": c.pin_status()? })))?)
    }

    async fn recover(&self, tok: Option<&str>, recovery: String, next: String, cred: Credential) -> Result<Value> {
        let start = self.with(|c| {
            if !vault::is_initialized(c.store()?)? {
                return Err(HttpError::new(409, "Setup isn’t finished yet"));
            }
            let (kdf, wrapped) = vault::read_recovery(c.store()?)?;
            if vault::lockout_until(c.store()?)?.is_some() {
                return Err(HttpError::coded(429, "Too many failed attempts. Try again later.", "LOCKED_OUT"));
            }
            if c.unlocking {
                return Err(HttpError::new(429, "An unlock is already in progress"));
            }
            let previous = c.store()?.get_meta("wrapped_key")?.unwrap_or_default();
            c.unlocking = true;
            Ok((kdf, wrapped, previous, c.auto_id()))
        });
        let (kdf, wrapped, previous, before) = start?;
        let kek = derive(vault::clean_recovery_key(&recovery), kdf).await;
        let old = self.with(|c| {
            c.unlocking = false;
            let old = vault::unwrap_recovery(&kek?, &wrapped);
            if old.is_none() {
                vault::record_failure(c.store()?)?;
            }
            old.ok_or_else(|| HttpError::coded(401, "That recovery key is incorrect", "BAD_PASSWORD"))
        })?;
        let kdf = new_kdf_params(if cred.is_short() { KdfKind::Pin } else { KdfKind::Password });
        let kek = derive(next, kdf.clone()).await?;
        self.with(|c| {
            let key = vault::change_password_commit(c.store()?, &old, &previous, &kdf, &kek, cred)?;
            c.quick.disarm();
            let _ = c.auto.remove(before.as_deref());
            c.restart_backups();
            c.opened(tok, key)
        })
    }

    async fn audit_report(&self, tok: Option<&str>) -> Result<Value> {
        let mut entries = self.with(|c| {
            let key = c.key_for(tok, false)?;
            vault::list_entries(c.store()?, &key)
        })?;
        let passwords: HashMap<String, String> = entries.iter().map(|e| (e.id.clone(), e.data.password.clone())).collect();
        let (entries, fresh) = tokio::task::spawn_blocking(move || {
            let fresh = audit::rate_logins(&mut entries);
            (entries, fresh)
        })
        .await
        .map_err(|_| HttpError::internal())?;
        self.with(|c| {
            let key = c.key_for(tok, false)?;
            if !fresh.is_empty() {
                c.store()?.transaction(|s| {
                    for (id, strength) in &fresh {
                        if s.get(crate::db::Table::Entries, id)?.is_some() {
                            let want = passwords.get(id).cloned();
                            let check = move |d: &EntryData| Some(&d.password) == want.as_ref();
                            let st = strength.clone();
                            vault::patch_entry(s, &key, id, |d| d.strength = Some(st), Some(&check), false)?;
                        }
                    }
                    Ok(())
                })?;
            }
            Ok(audit::build_report(&entries, &vault::get_settings(c.store()?)?))
        })
    }

    async fn breaches(&self, r: &Req, tok: Option<&str>) -> Result<Response> {
        let body = r.json(MB)?;
        let targets = self.with(|c| {
            let key = c.key_for(tok, true)?;
            if !vault::get_settings(c.store()?)?.breach_check_enabled {
                return Err(HttpError::coded(400, "Breach checking is turned off. Enable it in Settings first.", "DISABLED"));
            }
            if c.breach_running {
                return Err(HttpError::new(429, "A breach check is already running"));
            }
            let only: Option<Vec<String>> = body.get("ids").and_then(|i| i.as_array()).map(|a| a.iter().filter_map(|v| v.as_str().map(String::from)).collect());
            let targets: Vec<(String, String)> = vault::list_entries(c.store()?, &key)?
                .into_iter()
                .filter(|e| e.data.kind == "login" && !e.data.password.is_empty() && only.as_ref().is_none_or(|o| o.contains(&e.id)))
                .map(|e| (e.id, e.data.password))
                .collect();
            c.breach_running = true;
            Ok(targets)
        })?;
        let results = audit::check_breaches(&targets).await;
        self.core.lock().breach_running = false;
        let results = results.map_err(|e| HttpError::coded(502, format!("Breach check failed: {e}"), "NETWORK"))?;
        self.with(|c| {
            let key = c.key_for(tok, false)?;
            let checked_at = now_ms();
            c.store()?.transaction(|s| {
                for (id, password) in &targets {
                    if !s.get(crate::db::Table::Entries, id)?.is_some_and(|r| r.deleted_at.is_none_or(|d| d == 0)) {
                        continue;
                    }
                    let current = vault::get_entry(s, &key, id)?;
                    if &current.data.password == password {
                        if let Some(count) = results.get(id) {
                            let b = Breach { count: *count, checked_at };
                            vault::patch_entry(s, &key, id, |d| d.breach = Some(b), None, false)?;
                        }
                    }
                }
                Ok(())
            })
        })?;
        ok(self.audit_report(tok).await?)
    }

    async fn export(&self, r: &Req, tok: Option<&str>) -> Result<Response> {
        let body = r.json(MB)?;
        let cred = self.with(|c| {
            c.key_for(tok, true)?;
            c.credential()
        })?;
        let format = body.get("format").and_then(|f| f.as_str()).unwrap_or("").to_string();
        if !["encrypted", "json", "csv"].contains(&format.as_str()) {
            return Err(HttpError::new(400, "Unknown export format"));
        }
        let master = if cred == Credential::None { String::new() } else { require_string(body.get("masterPassword"), "Master password", 1024)? };
        if cred != Credential::None && !self.verify_password(master.clone()).await? {
            return Err(HttpError::coded(401, "Incorrect master password", "BAD_PASSWORD"));
        }
        let given = opt_string(body.get("exportPassword"), 1024);
        if format == "encrypted" && given.is_empty() && cred != Credential::Password {
            return Err(HttpError::coded(400, "Choose a file password for the backup (at least 10 characters).", "NEEDS_EXPORT_PASSWORD"));
        }
        let export_password = (format == "encrypted").then(|| if given.is_empty() { master.clone() } else { given });
        if let Some(p) = &export_password {
            if (*p != master || cred != Credential::Password) && (js_len(p) < MIN_MASTER_LENGTH || *p == master) {
                return Err(HttpError::new(400, format!("Export password must be at least {MIN_MASTER_LENGTH} characters")));
            }
        }
        let types: Vec<&str> = match body.get("types") {
            None => ENTRY_TYPES.to_vec(),
            Some(Value::Array(a)) => ENTRY_TYPES.iter().copied().filter(|t| a.iter().any(|v| v.as_str() == Some(t))).collect(),
            Some(_) => vec![],
        };
        if types.is_empty() {
            return Err(HttpError::new(400, "Choose at least one kind of item to export"));
        }
        let plan = self.with(|c| {
            let key = c.key_for(tok, true)?;
            import_export::plan_export(c.store()?, &key, &types, format != "csv")
        })?;
        let file = match export_password {
            Some(p) => {
                let kdf = new_kdf_params(KdfKind::Password);
                let key = derive(p, kdf.clone()).await?;
                import_export::finish_export(plan, &format, Some((&kdf, &key)))?
            }
            None => import_export::finish_export(plan, &format, None)?,
        };
        if file["content"].as_str().map(js_len).unwrap_or(0) > MAX_BACKUP_CHARS {
            return Err(HttpError::new(413, "This vault is too large to back up in one file. Turn off website icons in Settings, then export again."));
        }
        ok(file)
    }

    async fn import(&self, r: &Req, tok: Option<&str>) -> Result<Response> {
        let body = r.json(260 * MB)?;
        self.with(|c| c.key_for(tok, true))?;
        // `data` (base64) for other apps' binary files, `content` for text ones.
        let binary = body.get("data").and_then(|d| d.as_str()).map(crypto::b64_lenient);
        let content = if binary.is_some() { String::new() } else { require_string(body.get("content"), "File content", MAX_BACKUP_CHARS)? };
        let password = match body.get("password") {
            Some(Value::String(s)) if !s.is_empty() => Some(require_string(body.get("password"), "File password", 1024)?),
            _ => None,
        };
        {
            let mut c = self.core.lock();
            if c.importing {
                return Err(HttpError::new(429, "Another import is still running"));
            }
            c.importing = true;
        }
        let result = async {
            if let Some(data) = binary {
                let parsed = tokio::task::spawn_blocking(move || import_export::read_binary(&data, password.as_deref())).await.map_err(|_| HttpError::internal())??;
                return self.with(|c| {
                    let key = c.key_for(tok, false)?;
                    c.back_up(true);
                    import_export::import_parsed(c.store()?, &key, parsed)
                });
            }
            let parsed = match import_export::inspect_import(&content, password.is_some())? {
                import_export::ImportFile::Ready(p) => p,
                import_export::ImportFile::Encrypted { kdf, data } => {
                    let key = derive(password.clone().unwrap_or_default(), kdf).await?;
                    import_export::open_encrypted(&key, &data)?
                }
            };
            self.with(|c| {
                let key = c.key_for(tok, false)?;
                c.back_up(true);
                import_export::import_parsed(c.store()?, &key, parsed)
            })
        }
        .await;
        self.core.lock().importing = false;
        ok(result?)
    }
}

// ===================================================================== /api/extension

type HmacSha256 = Hmac<Sha256>;
use sha2::Sha256;

fn hmac_b64(key: &str, text: &str) -> String {
    use base64::Engine;
    let mut mac = HmacSha256::new_from_slice(key.as_bytes()).expect("hmac key");
    mac.update(text.as_bytes());
    base64::engine::general_purpose::STANDARD.encode(mac.finalize().into_bytes())
}

/// The browser extension, or Keys in macOS AutoFill (mac/autofill). A web page can't send either.
fn is_extension_origin(o: &str) -> bool {
    o == "keys-autofill://macos" || o.strip_prefix("chrome-extension://").is_some_and(|id| id.len() == 32 && id.bytes().all(|b| (b'a'..=b'p').contains(&b)))
}

fn clean_name(raw: Option<&Value>) -> String {
    let name: String = raw.and_then(|v| v.as_str()).unwrap_or("").chars().filter(|c| !(*c as u32 <= 0x1f || *c as u32 == 0x7f)).collect();
    let name = crate::util::js_slice(name.trim(), 40);
    if name.is_empty() { "Browser".into() } else { name }
}

fn site_of(raw: &str, assume_scheme: bool) -> Option<url::Url> {
    let text = raw.trim();
    if text.is_empty() {
        return None;
    }
    let has_scheme = regex::Regex::new(r"(?i)^[a-z][a-z0-9+.-]*://").unwrap().is_match(text);
    let full = if assume_scheme && !has_scheme { format!("https://{text}") } else { text.to_string() };
    let url = url::Url::parse(&full).ok()?;
    (url.scheme() == "https" || url.scheme() == "http").then_some(url)
}

fn bare_host(u: &url::Url) -> String {
    let h = u.host_str().unwrap_or("").to_lowercase();
    h.strip_prefix("www.").map(String::from).unwrap_or(h)
}

/// `url.port` in JavaScript: '' for the scheme's default.
fn port_of(u: &url::Url) -> String {
    u.port().map(|p| p.to_string()).unwrap_or_default()
}

/// Same host (ignoring "www."), or a subdomain of the saved host.
pub fn matches_site(entry_url: &str, page_url: &str) -> bool {
    let (Some(page), Some(saved)) = (site_of(page_url, false), site_of(entry_url, true)) else { return false };
    if page.scheme() == "http" && !entry_url.trim().to_lowercase().starts_with("http://") {
        return false;
    }
    if !port_of(&saved).is_empty() && port_of(&saved) != port_of(&page) {
        return false;
    }
    let want = bare_host(&saved);
    let host = bare_host(&page);
    // Subdomains too, unless the saved host is one many people share (github.io, co.uk).
    host == want || (want.contains('.') && host.ends_with(&format!(".{want}")) && !crate::passkeys::is_public_suffix(&want))
}

/// Any of a login's websites.
pub fn matches_entry(d: &EntryData, page_url: &str) -> bool {
    std::iter::once(&d.url).chain(&d.urls).any(|u| matches_site(u, page_url))
}

impl App {
    /// The paired browser making this request, checked by its HMAC signature.
    fn pairing_of(&self, c: &mut Core, r: &Req, proof: &mut Option<String>) -> Result<Value> {
        let header = r.header(EXTENSION_AUTH_HEADER).unwrap_or("");
        let parts: Vec<&str> = header.split('.').collect();
        let now = now_ms();
        c.used_nonces.retain(|_, until| *until >= now);
        if let [ts, nonce, mac, ..] = parts.as_slice() {
            let nonce_ok = (16..=64).contains(&nonce.len()) && nonce.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-');
            let ts_ok = ts.parse::<f64>().is_ok_and(|t| (now as f64 - t).abs() < SKEW_MS as f64);
            if !ts.is_empty() && !mac.is_empty() && nonce_ok && ts_ok && !c.used_nonces.contains_key(*nonce) {
                let body = sha256_b64(&r.body);
                let message = format!("{}\n{}\n{}\n{}\n{}", r.method, r.original_url, ts, nonce, body);
                let mut list = c.read_pairings()?;
                let found = list.iter().position(|p| p.get("hash").and_then(|h| h.as_str()).is_some_and(|h| safe_equal(&hmac_b64(h, &message), mac)));
                let origin = r.header("origin");
                if let Some(i) = found {
                    let saved_origin = list[i].get("origin").and_then(|o| o.as_str()).map(String::from);
                    if !(saved_origin.is_some() && origin.is_some() && origin != saved_origin.as_deref()) {
                        c.used_nonces.insert(nonce.to_string(), now + 2 * SKEW_MS);
                        let hash = list[i]["hash"].as_str().unwrap_or("").to_string();
                        *proof = Some(hmac_b64(&hash, &format!("keys-server\n{nonce}")));
                        let last = list[i].get("lastUsedAt").and_then(|l| l.as_i64()).unwrap_or(0);
                        if last == 0 || now - last > 60_000 {
                            list[i]["lastUsedAt"] = json!(now);
                            let found = list[i].clone();
                            c.write_pairings(list)?;
                            return Ok(found);
                        }
                        return Ok(list[i].clone());
                    }
                }
            }
        }
        Err(HttpError::coded(401, "This browser isn’t connected to Keys", "NOT_PAIRED"))
    }

    async fn extension(self: &Arc<Self>, r: &Req) -> Result<Response> {
        let origin = r.header("origin").map(String::from);
        if r.method == Method::OPTIONS || r.header(EXTENSION_HEADER) != Some("1") || origin.as_deref().is_some_and(|o| !is_extension_origin(o)) {
            return Err(HttpError::coded(403, "Request blocked", "FORBIDDEN"));
        }
        if r.method == Method::POST && origin.is_none() {
            return Err(HttpError::coded(403, "Request blocked", "FORBIDDEN"));
        }
        let mut proof: Option<String> = None;
        let result = self.extension_route(r, origin.as_deref(), &mut proof).await;
        let mut res = match result {
            Ok(v) => json_response(200, v),
            Err(e) => e.into_response(),
        };
        if let Some(p) = proof {
            res.headers_mut().insert(EXTENSION_PROOF_HEADER, HeaderValue::from_str(&p).unwrap());
        }
        Ok(res)
    }

    async fn extension_route(&self, r: &Req, origin: Option<&str>, proof: &mut Option<String>) -> Result<Value> {
        let rest = r.path.trim_start_matches("/api/extension");
        let segs: Vec<String> = rest.split('/').filter(|s| !s.is_empty()).map(decode).collect();
        let segs: Vec<&str> = segs.iter().map(|s| s.as_str()).collect();
        let get = r.method == Method::GET;
        let post = r.method == Method::POST;
        let app_url = self.app_url.clone();

        match segs.as_slice() {
            ["pair"] if post => {
                let body = r.json(64 * 1024)?;
                self.with(|c| {
                    c.sweep();
                    if !c.storage.available() || !vault::is_initialized(c.store()?)? {
                        return Err(HttpError::coded(409, "Set up Keys first, then connect this browser", "NO_VAULT"));
                    }
                    let origin = origin.filter(|o| is_extension_origin(o)).ok_or_else(|| HttpError::coded(403, "Request blocked", "FORBIDDEN"))?;
                    c.pending.retain(|(_, p)| !(p.origin == origin && !p.approved));
                    if c.pending.len() >= MAX_PENDING {
                        return Err(HttpError::new(429, "Too many connection requests. Try again in a few minutes"));
                    }
                    let request_id = random_id();
                    let new_code = || {
                        (0..6).map(|_| CODE_ALPHABET[(rand::random::<u32>() % CODE_ALPHABET.len() as u32) as usize] as char).collect::<String>()
                    };
                    let mut code = new_code();
                    while c.pending.iter().any(|(_, p)| p.code == code) {
                        code = new_code();
                    }
                    let now = now_ms();
                    c.pending.push((
                        request_id.clone(),
                        Pending { code: code.clone(), origin: origin.to_string(), name: clean_name(body.get("name")), created_at: now, approved: false, token: None },
                    ));
                    Ok(json!({ "requestId": request_id, "code": code, "expiresAt": now + PAIR_TTL_MS, "appUrl": app_url }))
                })
            }
            ["pair", id] if get => self.with(|c| {
                c.sweep();
                let Some(i) = c.pending.iter().position(|(pid, _)| pid == id) else { return Ok(json!({ "status": "expired" })) };
                if origin.is_some_and(|o| o != c.pending[i].1.origin) {
                    return Ok(json!({ "status": "expired" }));
                }
                if c.pending[i].1.approved {
                    let (_, p) = c.pending.remove(i);
                    return Ok(json!({ "status": "approved", "token": p.token }));
                }
                Ok(json!({ "status": "pending" }))
            }),
            ["status"] if get => self.with(|c| {
                let pairing = self.pairing_of(c, r, proof)?;
                let idle = c.idle_ms();
                let unlocked = c.sessions.peek(false, idle).is_some();
                Ok(json!({
                    "unlocked": unlocked,
                    "credential": c.credential()?.to_json(),
                    "appUrl": app_url,
                    "browser": pairing.get("name"),
                    "clipboardClearSeconds": vault::get_settings(c.store()?)?.clipboard_clear_seconds,
                }))
            }),
            ["logins"] if get => self.with(|c| {
                self.pairing_of(c, r, proof)?;
                let key = ext_key(c, false)?;
                let q = |k: &str| {
                    let all: Vec<&String> = r.query.iter().filter(|(n, _)| n == k).map(|(_, v)| v).collect();
                    if all.len() == 1 { all[0].clone() } else { String::new() }
                };
                let url = q("url");
                let all = q("all") == "1";
                let mut logins: Vec<(bool, String, Value)> = vault::list_entries(c.store()?, &key)?
                    .into_iter()
                    .filter(|e| e.data.kind == "login" && (!e.data.username.is_empty() || !e.data.password.is_empty() || !e.data.totp.is_empty()))
                    .map(|e| {
                        let matches = !url.is_empty() && matches_entry(&e.data, &url);
                        let v = json!({ "id": e.id, "title": e.data.title, "username": e.data.username, "url": e.data.url, "icon": e.data.icon, "hasTotp": !e.data.totp.is_empty(), "matches": matches });
                        (matches, e.data.title, v)
                    })
                    .filter(|(m, _, _)| all || *m)
                    .collect();
                logins.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| crate::util::locale_cmp(&a.1, &b.1)));
                Ok(json!({ "logins": logins.into_iter().map(|l| l.2).collect::<Vec<_>>() }))
            }),
            ["fill"] if post => {
                let body = r.json(64 * 1024)?;
                self.with(|c| {
                    self.pairing_of(c, r, proof)?;
                    let key = ext_key(c, true)?;
                    let id = require_string(body.get("id"), "Item", 64)?;
                    let url = require_string(body.get("url"), "Page address", 4096)?;
                    let entry = vault::get_entry(c.store()?, &key, &id)?;
                    if entry.data.kind != "login" || !matches_entry(&entry.data, &url) {
                        return Err(HttpError::coded(403, "That login isn’t for this site", "WRONG_SITE"));
                    }
                    Ok(json!({ "username": entry.data.username, "password": entry.data.password, "code": crate::totp::code_for(&entry.data.totp, now_ms()) }))
                })
            }
            // Cards and people for checkout and address forms: names and last digits only.
            ["wallet"] if get => self.with(|c| {
                self.pairing_of(c, r, proof)?;
                let key = ext_key(c, false)?;
                let mut items: Vec<EntryData> = vec![];
                let mut ids = HashMap::new();
                for e in vault::list_entries(c.store()?, &key)?.into_iter().filter(|e| matches!(e.data.kind.as_str(), "card" | "identity")) {
                    ids.insert(items.len(), e.id);
                    items.push(e.data);
                }
                let mut out: Vec<(String, Value)> = items
                    .into_iter()
                    .enumerate()
                    .map(|(i, d)| {
                        let subtitle = crate::details::subtitle(&d.kind, &d.details);
                        (d.title.clone(), json!({ "id": ids[&i], "type": d.kind, "title": d.title, "subtitle": subtitle, "icon": d.icon }))
                    })
                    .collect();
                out.sort_by(|a, b| crate::util::locale_cmp(&a.0, &b.0));
                Ok(json!({ "items": out.into_iter().map(|o| o.1).collect::<Vec<_>>() }))
            }),
            // One card or identity, after the person picked it. Never a card's PIN, and never over plain http.
            ["wallet", "fill"] if post => {
                let body = r.json(64 * 1024)?;
                self.with(|c| {
                    self.pairing_of(c, r, proof)?;
                    let key = ext_key(c, true)?;
                    let page = site_of(&require_string(body.get("url"), "Page address", 4096)?, false);
                    if !page.is_some_and(|p| p.scheme() == "https" || matches!(p.host_str(), Some("localhost" | "127.0.0.1"))) {
                        return Err(HttpError::coded(403, "This page isn’t secure (no https), so Keys won’t fill cards or addresses here", "NOT_SECURE"));
                    }
                    let entry = vault::get_entry(c.store()?, &key, &require_string(body.get("id"), "Item", 64)?)?;
                    if !matches!(entry.data.kind.as_str(), "card" | "identity") {
                        return Err(HttpError::new(400, "Only cards and identities can be filled here"));
                    }
                    let mut details = entry.data.details;
                    details.shift_remove("pin");
                    Ok(json!({ "type": entry.data.kind, "details": details }))
                })
            }
            // Which saved passkeys a sign-in could use. Asking says nothing to the page (the extension shows them itself).
            ["passkeys"] if post => {
                let body = r.json(64 * 1024)?;
                self.with(|c| {
                    self.pairing_of(c, r, proof)?;
                    let ask = PasskeyAsk::read(&body)?;
                    let key = ext_key(c, false)?;
                    let found = ask.find(c, &key)?;
                    let list: Vec<Value> = found
                        .into_iter()
                        .map(|(e, p)| json!({ "credentialId": p.credential_id, "title": e.data.title, "username": if p.user_name.is_empty() { e.data.username } else { p.user_name }, "icon": e.data.icon }))
                        .collect();
                    Ok(json!({ "passkeys": list }))
                })
            }
            // Makes a passkey and saves it: in the login it belongs to (same site and username), or a new one.
            ["passkeys", "create"] if post => {
                let body = r.json(64 * 1024)?;
                self.with(|c| {
                    self.pairing_of(c, r, proof)?;
                    let key = ext_key(c, true)?;
                    let ask = PasskeyAsk::read(&body)?;
                    if !ask.ids.is_empty() && !ask.find(c, &key)?.is_empty() {
                        return Err(HttpError::coded(409, "Keys already has a passkey for this account", "HAS_PASSKEY"));
                    }
                    let word = |k: &str| opt_string(body.get(k), 512);
                    let user = word("userName");
                    let (passkey, response) = crate::passkeys::create(&ask.rp_id, word("userHandle"), user.clone(), word("userDisplayName"), &ask.challenge, &ask.origin)?;
                    let same = |e: &Entry| e.data.username.trim().to_lowercase() == user.trim().to_lowercase();
                    let home = vault::list_entries(c.store()?, &key)?.into_iter().find(|e| e.data.kind == "login" && matches_entry(&e.data, &ask.url) && same(e));
                    match home {
                        Some(e) => {
                            vault::patch_entry(c.store()?, &key, &e.id, |d| d.passkeys.push(passkey), None, true)?;
                        }
                        None => {
                            let input = EntryInput::login(crate::util::js_slice(&ask.rp_id, 200), user.trim().into(), String::new(), ask.rp_id.clone());
                            vault::create_entry(c.store()?, &key, input, vault::EntryExtras { passkeys: vec![passkey], ..Default::default() })?;
                        }
                    }
                    Ok(response)
                })
            }
            ["passkeys", "sign"] if post => {
                let body = r.json(64 * 1024)?;
                self.with(|c| {
                    self.pairing_of(c, r, proof)?;
                    let key = ext_key(c, true)?;
                    let ask = PasskeyAsk::read(&body)?;
                    let found = if ask.ids.len() == 1 { ask.find(c, &key)?.into_iter().next() } else { None };
                    let (_, passkey) = found.ok_or_else(|| HttpError::new(404, "That passkey isn’t in Keys any more"))?;
                    crate::passkeys::sign(&passkey, &ask.challenge, &ask.origin)
                })
            }
            ["save", "check"] if post => {
                let body = r.json(64 * 1024)?;
                self.with(|c| {
                    self.pairing_of(c, r, proof)?;
                    let key = ext_key(c, false)?;
                    let (url, _, username, password) = save_input(&body)?;
                    let existing = login_for(c, &key, &url, &username)?;
                    let status = match &existing {
                        None => "new",
                        Some(e) if e.data.password == password => "same",
                        Some(_) => "update",
                    };
                    Ok(json!({ "status": status, "title": existing.map(|e| e.data.title) }))
                })
            }
            ["save"] if post => {
                let body = r.json(64 * 1024)?;
                self.with(|c| {
                    self.pairing_of(c, r, proof)?;
                    let key = ext_key(c, true)?;
                    let (url, site, username, password) = save_input(&body)?;
                    if let Some(existing) = login_for(c, &key, &url, &username)? {
                        if existing.data.password == password {
                            return Ok(json!({ "status": "same", "id": existing.id }));
                        }
                        let mut input = existing.data.input();
                        input.password = password;
                        vault::update_entry(c.store()?, &key, &existing.id, input)?;
                        return Ok(json!({ "status": "updated", "id": existing.id }));
                    }
                    let host = site.host_str().unwrap_or("").strip_prefix("www.").unwrap_or(site.host_str().unwrap_or("")).to_string();
                    let saved_url = if site.scheme() == "https" {
                        let port = port_of(&site);
                        if port.is_empty() { host.clone() } else { format!("{host}:{port}") }
                    } else {
                        site.origin().ascii_serialization()
                    };
                    let created = vault::create_entry(
                        c.store()?,
                        &key,
                        EntryInput::login(crate::util::js_slice(&host, 200), username.trim().to_string(), password, saved_url),
                        Default::default(),
                    )?;
                    Ok(json!({ "status": "saved", "id": created.id }))
                })
            }
            ["secret"] if post => {
                let body = r.json(64 * 1024)?;
                self.with(|c| {
                    self.pairing_of(c, r, proof)?;
                    let key = ext_key(c, true)?;
                    let entry = vault::get_entry(c.store()?, &key, &require_string(body.get("id"), "Item", 64)?)?;
                    if entry.data.kind != "login" {
                        return Err(HttpError::new(400, "Only logins can be copied here"));
                    }
                    Ok(json!({ "username": entry.data.username, "password": entry.data.password, "code": crate::totp::code_for(&entry.data.totp, now_ms()) }))
                })
            }
            ["unlock"] if post => {
                let body = r.json(64 * 1024)?;
                let (already, none) = self.with(|c| {
                    self.pairing_of(c, r, proof)?;
                    let idle = c.idle_ms();
                    Ok((c.sessions.unlocked(idle), c.credential()? == Credential::None))
                })?;
                if already {
                    return Ok(json!({ "unlocked": true }));
                }
                let secret = if none { String::new() } else { require_string(body.get("secret"), "Password", 1024)? };
                let key = self.unlock_vault(secret).await?;
                let open = self.with(|c| {
                    let idle = c.idle_ms();
                    Ok(c.sessions.unlocked(idle))
                })?;
                if open {
                    return Ok(json!({ "unlocked": true }));
                }
                self.rearm_pin(&key).await?;
                self.with(|c| {
                    c.tidy_on_unlock(&key)?;
                    c.open_session(key);
                    Ok(json!({ "unlocked": true }))
                })
            }
            ["lock"] if post => self.with(|c| {
                self.pairing_of(c, r, proof)?;
                c.lock();
                Ok(json!({ "unlocked": false }))
            }),
            ["disconnect"] if post => self.with(|c| {
                let pairing = self.pairing_of(c, r, proof)?;
                let list: Vec<Value> = c.read_pairings()?.into_iter().filter(|p| p.get("id") != pairing.get("id")).collect();
                c.write_pairings(list)?;
                Ok(json!({ "ok": true }))
            }),
            _ => Err(HttpError::new(404, "Not found")),
        }
    }
}

fn ext_key(c: &mut Core, touch: bool) -> Result<Key> {
    let idle = c.idle_ms();
    c.sessions.peek(touch, idle).ok_or_else(|| HttpError::coded(401, "Keys is locked", "LOCKED"))
}

/// What the extension sends about a page's passkey request.
struct PasskeyAsk {
    url: String,
    rp_id: String,
    origin: String,
    challenge: String,
    ids: Vec<String>,
}

impl PasskeyAsk {
    fn read(body: &Value) -> Result<Self> {
        let url = require_string(body.get("url"), "Page address", 4096)?;
        let rp_id = require_string(body.get("rpId"), "Site", 253)?.to_lowercase();
        let origin = crate::passkeys::origin_for(&url, &rp_id)?;
        let ids = body.get("credentials").and_then(|c| c.as_array()).into_iter().flatten().filter_map(|c| c.as_str().map(String::from)).take(200).collect();
        Ok(PasskeyAsk { url, rp_id, origin, challenge: opt_string(body.get("challenge"), 4096), ids })
    }

    fn find(&self, c: &mut Core, key: &[u8]) -> Result<Vec<(Entry, Passkey)>> {
        let mut out = vec![];
        for e in vault::list_entries(c.store()?, key)? {
            for p in &e.data.passkeys {
                if p.rp_id == self.rp_id && (self.ids.is_empty() || self.ids.contains(&p.credential_id)) {
                    out.push((e.clone(), p.clone()));
                }
            }
        }
        Ok(out)
    }
}

fn save_input(body: &Value) -> Result<(String, url::Url, String, String)> {
    let url = require_string(body.get("url"), "Page address", 4096)?;
    let site = site_of(&url, false).ok_or_else(|| HttpError::new(400, "Only websites can be saved"))?;
    let password = require_string(body.get("password"), "Password", 4096)?;
    let username = opt_string(body.get("username"), 512);
    Ok((url, site, username, password))
}

/// The saved login a submitted one would update: same username, one of its websites is exactly this site.
fn login_for(c: &mut Core, key: &[u8], url: &str, username: &str) -> Result<Option<Entry>> {
    let page = site_of(url, false);
    let here = |address: &String| match (site_of(address, true), &page) {
        (Some(saved), Some(page)) => bare_host(&saved) == bare_host(page) && port_of(&saved) == port_of(page) && matches_site(address, url),
        _ => false,
    };
    Ok(vault::list_entries(c.store()?, key)?.into_iter().find(|e| {
        e.data.kind == "login"
            && std::iter::once(&e.data.url).chain(&e.data.urls).any(here)
            && e.data.username.trim().to_lowercase() == username.trim().to_lowercase()
    }))
}
