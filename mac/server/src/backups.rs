//! Automatic backups (web/server/backups.ts): whole copies of the database file, still encrypted
//! with the vault's own password, in this computer's settings folder. One a day when something
//! changed, the last KEEP per vault. Both servers read and write the same folder.

use crate::db::{config_dir, create_private_dir, inspect_database, Store, MEMORY};
use crate::error::{HttpError, Result};
use crate::util::now_ms;
use regex::Regex;
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::sync::LazyLock;

pub const KEEP: usize = 7;
const DAY_MS: i64 = 20 * 60 * 60 * 1000;
static NAME: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"^Keys-(\d{1,16})-(\d{13})\.sqlite$").unwrap());

pub fn dir() -> PathBuf {
    config_dir().join("Backups")
}

#[derive(Clone, Debug)]
pub struct Backup {
    pub name: String,
    pub created_at: i64,
    pub size: u64,
}

impl Backup {
    pub fn to_json(&self) -> Value {
        json!({ "name": self.name, "createdAt": self.created_at, "size": self.size })
    }
}

/// Newest first; every vault's when `vault_id` is None.
pub fn list(vault_id: Option<&str>, dir: &Path) -> Vec<Backup> {
    let Ok(read) = std::fs::read_dir(dir) else { return vec![] };
    let mut out: Vec<Backup> = read
        .flatten()
        .filter_map(|e| {
            let name = e.file_name().to_string_lossy().into_owned();
            let m = NAME.captures(&name)?;
            if vault_id.is_some_and(|id| id != &m[1]) {
                return None;
            }
            let created_at = m[2].parse().ok()?;
            Some(Backup { created_at, size: e.metadata().ok()?.len(), name })
        })
        .collect();
    out.sort_by_key(|b| std::cmp::Reverse(b.created_at));
    out
}

/// Makes a copy if the newest one is a day old and the database changed since (or `force`).
pub fn back_up(store: &mut Store, force: bool, dir: &Path) -> bool {
    if store.file == MEMORY {
        return false;
    }
    let Ok(Some(id)) = store.get_meta("created_at") else { return false };
    if !(1..=16).contains(&id.len()) || !id.bytes().all(|b| b.is_ascii_digit()) {
        return false;
    }
    let now = now_ms();
    if let (Some(newest), false) = (list(Some(&id), dir).first(), force) {
        let changed = std::fs::metadata(&store.file).and_then(|m| m.modified()).ok().and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok());
        if now - newest.created_at < DAY_MS || changed.is_none_or(|t| t.as_millis() as i64 <= newest.created_at) {
            return false;
        }
    }
    create_private_dir(dir);
    let file = dir.join(format!("Keys-{id}-{now}.sqlite"));
    let tmp = dir.join(format!("Keys-{id}-{now}.sqlite.tmp"));
    let _ = std::fs::remove_file(&tmp);
    let made = store.copy_to(&tmp.to_string_lossy()).is_ok() && private(&tmp).is_ok() && std::fs::rename(&tmp, &file).is_ok();
    if !made {
        eprintln!("Automatic backup failed");
        let _ = std::fs::remove_file(&tmp);
        return false;
    }
    for old in list(Some(&id), dir).into_iter().skip(KEEP) {
        let _ = std::fs::remove_file(dir.join(old.name));
    }
    true
}

fn private(file: &Path) -> std::io::Result<()> {
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(file, std::fs::Permissions::from_mode(0o600))
}

/// After an erase or a new password: older copies would still open with the old one.
pub fn forget(vault_id: Option<&str>, dir: &Path) {
    let Some(id) = vault_id else { return };
    for b in list(Some(id), dir) {
        let _ = std::fs::remove_file(dir.join(b.name));
    }
}

fn backup_file(name: Option<&Value>, dir: &Path) -> Result<PathBuf> {
    let name = name.and_then(|n| n.as_str()).filter(|n| NAME.is_match(n)).ok_or_else(|| HttpError::new(400, "Choose a backup"))?;
    let file = dir.join(name);
    match inspect_database(&file) {
        Ok(false) => Ok(file),
        Ok(true) => Err(HttpError::new(409, "That backup is empty")),
        Err(e) => Err(HttpError::new(409, e)),
    }
}

/// Puts a backup's contents back into the open database, replacing everything in it.
pub fn restore_into(store: &mut Store, name: Option<&Value>, dir: &Path) -> Result<()> {
    let file = backup_file(name, dir)?;
    let copy = PathBuf::from(format!("{}.restore", file.to_string_lossy()));
    // First: making room for a new backup may drop this one.
    std::fs::copy(&file, &copy).map_err(|_| HttpError::new(507, "Keys couldn’t read that backup. Check the free space on this computer"))?;
    back_up(store, true, dir);
    let result = (|| {
        drop(Store::open(&copy.to_string_lossy())?); // brings an older backup up to date
        store.replace_with(&copy)
    })();
    let _ = std::fs::remove_file(&copy);
    result
}

/// The database file is missing or damaged: put a backup in its place (a damaged file is kept beside it).
pub fn restore_file(target: &str, name: Option<&Value>, dir: &Path) -> Result<()> {
    let file = backup_file(name, dir)?;
    let target = Path::new(target);
    let run = || -> std::io::Result<()> {
        if target.exists() {
            std::fs::rename(target, format!("{}.{}.damaged", target.to_string_lossy(), now_ms()))?;
        }
        if let Some(parent) = target.parent() {
            create_private_dir(parent);
        }
        std::fs::copy(&file, target)?;
        private(target)
    };
    run().map_err(|_| HttpError::new(500, "Keys couldn’t write the database there. Check the folder and free space"))
}
