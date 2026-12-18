//! Which SQLite file Keys uses (web/server/storage.ts). The chosen path is remembered in
//! `location.json` in the config folder, in the same format the Node server writes.

use crate::db::{config_dir, create_private_dir, default_db_file, home_dir, inspect_database, Store, MEMORY};
use crate::error::{HttpError, Result};
use crate::types::StorageInfo;
use std::path::{Component, Path, PathBuf};

const NO_DB: &str = "NO_DATABASE";

pub fn pointer_file() -> PathBuf {
    config_dir().join("location.json")
}

/// `path.normalize` for absolute POSIX paths.
fn normalize(p: &Path) -> PathBuf {
    let mut out = PathBuf::from("/");
    for c in p.components() {
        match c {
            Component::ParentDir => {
                out.pop();
            }
            Component::Normal(s) => out.push(s),
            _ => {}
        }
    }
    let trailing = p.to_string_lossy().ends_with('/') && out != Path::new("/");
    if trailing {
        let mut s = out.into_os_string();
        s.push("/");
        return PathBuf::from(s);
    }
    out
}

/// Accepts ~/…, quoted paths and file:// URLs pasted from Finder.
pub fn normalize_path(raw: Option<&serde_json::Value>) -> Result<String> {
    let raw = match raw.and_then(|v| v.as_str()) {
        Some(s) if !s.trim().is_empty() => s,
        _ => return Err(HttpError::new(400, "Enter the database file’s location")),
    };
    let mut p = raw.trim().to_string();
    for q in ['\'', '"'] {
        if p.len() >= 2 && p.starts_with(q) && p.ends_with(q) {
            p = p[1..p.len() - 1].to_string();
            break;
        }
    }
    if p.starts_with("file://") {
        let url = url::Url::parse(&p).map_err(|_| HttpError::new(400, "That location isn’t valid"))?;
        if url.host_str().is_some_and(|h| !h.is_empty() && h != "localhost") {
            return Err(HttpError::new(400, "That location isn’t valid"));
        }
        p = url.to_file_path().map_err(|_| HttpError::new(400, "That location isn’t valid"))?.to_string_lossy().into_owned();
    }
    if p == "~" || p.starts_with("~/") {
        p = format!("{}{}", home_dir().to_string_lossy().trim_end_matches('/'), &p[1..]);
    }
    if !p.starts_with('/') {
        return Err(HttpError::new(400, "Use the full path to the database file"));
    }
    if crate::util::js_len(&p) > 4096 || p.contains('\0') {
        return Err(HttpError::new(400, "That location isn’t valid"));
    }
    Ok(normalize(Path::new(&p)).to_string_lossy().into_owned())
}

pub struct Storage {
    current: Option<Store>,
    file: String,
    error: Option<String>,
    pointer: Option<PathBuf>,
    default_file: String,
    /// Set when the open file changed under us (re-read, vanished); the app drains it.
    pub changed: bool,
}

impl Storage {
    pub fn memory() -> Storage {
        Storage {
            current: Some(Store::open(MEMORY).expect("in-memory database")),
            file: MEMORY.into(),
            error: None,
            pointer: None,
            default_file: MEMORY.into(),
            changed: false,
        }
    }

    pub fn new(default_file: Option<String>, pointer: Option<PathBuf>) -> Storage {
        let default_file = default_file.unwrap_or_else(|| default_db_file().to_string_lossy().into_owned());
        let mut s = Storage { current: None, file: default_file.clone(), error: None, pointer, default_file, changed: false };
        s.file = s.read_pointer().unwrap_or_else(|| s.default_file.clone());
        s.open(true);
        s
    }

    pub fn path(&self) -> &str {
        &self.file
    }

    pub fn revision(&self) -> String {
        format!("{}#{}", self.file, self.current.as_ref().map(|s| s.revision).unwrap_or(0))
    }

    pub fn check_for_changes(&mut self) -> bool {
        let changed = self.current.as_mut().map(|s| s.refresh()).unwrap_or(false);
        self.drain();
        changed
    }

    fn drain(&mut self) {
        if let Some(s) = self.current.as_mut() {
            if s.reloaded {
                s.reloaded = false;
                self.changed = true;
            }
        }
    }

    /// The open database, or a clear 503.
    pub fn store(&mut self) -> Result<&mut Store> {
        if !self.available() {
            return Err(HttpError::coded(503, self.error.clone().unwrap_or_else(|| "The database isn’t available".into()), NO_DB));
        }
        self.drain_later();
        Ok(self.current.as_mut().unwrap())
    }

    /// Reload notifications are collected after each request (see App::after).
    fn drain_later(&mut self) {}

    pub fn after_request(&mut self) {
        self.drain();
    }

    pub fn available(&mut self) -> bool {
        if self.current.as_ref().is_some_and(|s| s.vanished()) {
            self.current = None;
            self.error = Some("The database file is missing. It may have been moved, deleted, or still be syncing".into());
            self.changed = true;
        }
        self.current.is_some()
    }

    pub fn info(&mut self) -> StorageInfo {
        let size = if self.file != MEMORY { std::fs::metadata(&self.file).ok().map(|m| m.len()) } else { None };
        let available = self.available();
        StorageInfo {
            path: self.file.clone(),
            is_default: self.file == self.default_file || self.file == MEMORY,
            available,
            error: self.error.clone(),
            size,
            can_browse: cfg!(any(target_os = "macos", windows)),
        }
    }

    pub fn is_default(&self) -> bool {
        self.file == self.default_file || self.file == MEMORY
    }

    pub fn retry(&mut self) -> Result<StorageInfo> {
        if !self.available() {
            self.open(false);
        }
        if self.current.is_none() {
            return Err(HttpError::coded(503, self.error.clone().unwrap_or_default(), NO_DB));
        }
        Ok(self.info())
    }

    pub fn connect(&mut self, raw: Option<&serde_json::Value>) -> Result<StorageInfo> {
        let file = normalize_path(raw)?;
        if file == self.file && self.current.is_some() {
            return Ok(self.info());
        }
        inspect_database(Path::new(&file)).map_err(|e| HttpError::new(400, e))?;
        self.switch_to(&file)?;
        Ok(self.info())
    }

    pub fn create(&mut self, raw: Option<&serde_json::Value>) -> Result<StorageInfo> {
        let file = self.new_file_path(raw)?;
        Store::open(&file).map_err(|_| HttpError::new(400, "Keys couldn’t create a file there. Check the folder’s permissions"))?;
        self.switch_to(&file)?;
        Ok(self.info())
    }

    pub fn move_to(&mut self, raw: Option<&serde_json::Value>) -> Result<StorageInfo> {
        let file = self.new_file_path(raw)?;
        let copied = (|| -> Result<()> {
            self.store()?.copy_to(&file)?;
            inspect_database(Path::new(&file)).map_err(|e| HttpError::new(400, e))?;
            Ok(())
        })();
        if let Err(err) = copied {
            let _ = std::fs::remove_file(&file);
            if err.status == 503 {
                return Err(err);
            }
            return Err(HttpError::new(400, "Keys couldn’t write the copy there. Check the folder and free space"));
        }
        self.switch_to(&file)?;
        Ok(self.info())
    }

    pub fn use_default(&mut self) -> Result<StorageInfo> {
        if self.default_file != MEMORY && Path::new(&self.default_file).exists() {
            inspect_database(Path::new(&self.default_file)).map_err(|e| HttpError::new(400, e))?;
        }
        let file = self.default_file.clone();
        self.switch_to(&file)?;
        Ok(self.info())
    }

    /// A brand-new, empty Keys database as bytes.
    pub fn template() -> Result<Vec<u8>> {
        let dir = std::env::temp_dir().join(format!("keys-{}", crate::crypto::random_id()));
        std::fs::create_dir_all(&dir).map_err(|_| HttpError::internal())?;
        let file = dir.join("keys.sqlite");
        let result = (|| {
            drop(Store::open(&file.to_string_lossy())?);
            std::fs::read(&file).map_err(|_| HttpError::internal())
        })();
        let _ = std::fs::remove_dir_all(&dir);
        result
    }

    pub fn close(&mut self) {
        self.current = None;
    }

    fn new_file_path(&self, raw: Option<&serde_json::Value>) -> Result<String> {
        let mut file = normalize_path(raw)?;
        let lower = file.to_lowercase();
        if !(lower.ends_with(".sqlite") || lower.ends_with(".sqlite3") || lower.ends_with(".db")) {
            file.push_str(".sqlite");
        }
        if Path::new(&file).exists() {
            return Err(HttpError::new(409, "A file with that name already exists there. Pick another name, or connect it instead"));
        }
        let dir_ok = Path::new(&file).parent().and_then(|d| std::fs::metadata(d).ok()).is_some_and(|m| m.is_dir());
        if !dir_ok {
            return Err(HttpError::new(400, "That folder doesn’t exist"));
        }
        Ok(file)
    }

    fn open(&mut self, create_default: bool) {
        self.current = None;
        self.error = None;
        let result = (|| -> std::result::Result<Store, String> {
            if !create_default || self.file != self.default_file || Path::new(&self.file).exists() {
                inspect_database(Path::new(&self.file))?;
            }
            Store::open(&self.file).map_err(|e| e.message)
        })();
        match result {
            Ok(s) => self.current = Some(s),
            Err(msg) => {
                let hint = if self.file == self.default_file {
                    ""
                } else {
                    ". If it’s in iCloud Drive or Google Drive, check it’s downloaded to this device."
                };
                self.error = Some(format!("{msg}{hint}"));
            }
        }
    }

    fn switch_to(&mut self, file: &str) -> Result<()> {
        let next = Store::open(file)?;
        let remembered = if file == self.default_file { None } else { Some(file) };
        if self.write_pointer(remembered).is_err() {
            return Err(HttpError::new(500, "Keys couldn’t remember the new location: its settings folder isn’t writable"));
        }
        self.current = Some(next);
        self.file = file.to_string();
        self.error = None;
        Ok(())
    }

    fn read_pointer(&self) -> Option<String> {
        let pointer = self.pointer.as_ref()?;
        let text = std::fs::read_to_string(pointer).ok()?;
        let v: serde_json::Value = serde_json::from_str(&text).ok()?;
        let p = v.get("path")?.as_str()?;
        p.starts_with('/').then(|| p.to_string())
    }

    fn write_pointer(&self, file: Option<&str>) -> std::io::Result<()> {
        let Some(pointer) = self.pointer.as_ref() else { return Ok(()) };
        match file {
            None => match std::fs::remove_file(pointer) {
                Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(e),
                _ => Ok(()),
            },
            Some(f) => {
                if let Some(dir) = pointer.parent() {
                    create_private_dir(dir);
                }
                let tmp = pointer.with_extension("json.tmp");
                let body = serde_json::to_string_pretty(&serde_json::json!({ "path": f })).unwrap();
                write_private(&tmp, body.as_bytes())?;
                std::fs::rename(&tmp, pointer)
            }
        }
    }
}

/// Writes a file readable only by this user.
pub fn write_private(path: &Path, data: &[u8]) -> std::io::Result<()> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    let mut f = std::fs::OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(path)?;
    f.write_all(data)
}

/// Native macOS file dialog through AppleScript (as the Node server does). None if cancelled.
pub async fn browse(mode: &str) -> Result<Option<String>> {
    if !cfg!(target_os = "macos") {
        return Err(HttpError::new(501, "Browsing isn’t available here. Paste the file’s location instead"));
    }
    let script = if mode == "save" {
        "POSIX path of (choose file name with prompt \"Save the Keys database as\" default name \"Keys.sqlite\")"
    } else {
        "POSIX path of (choose file with prompt \"Choose your Keys database\")"
    };
    let child = tokio::process::Command::new("osascript")
        .args(["-e", "tell application \"System Events\" to activate", "-e", script])
        .output();
    let out = tokio::time::timeout(std::time::Duration::from_secs(600), child)
        .await
        .map_err(|_| HttpError::new(500, "The file dialog couldn’t be opened"))?
        .map_err(|_| HttpError::new(500, "The file dialog couldn’t be opened"))?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr);
        if err.contains("-128") || err.to_lowercase().contains("user canceled") {
            return Ok(None);
        }
        return Err(HttpError::new(500, "The file dialog couldn’t be opened"));
    }
    let path = String::from_utf8_lossy(&out.stdout).trim().to_string();
    Ok((!path.is_empty()).then_some(path))
}
