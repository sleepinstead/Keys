//! One database used from several computers through a synced folder (web/server/sharing.ts):
//! presence markers beside the file, and merging the conflict copies sync apps leave.

use crate::db::{config_dir, entry_revision, meta_of, purged_ids, Store, Table, APP_ID, MEMORY};
use crate::error::{HttpError, Result};
use crate::util::now_ms;
use crate::vault::{category_aad, decrypts, entry_aad};
use rusqlite::{Connection, OpenFlags};
use serde_json::{json, Value};
use std::collections::HashSet;
use std::path::{Path, PathBuf};

const STALE_MS: i64 = 4 * 60_000;

fn device_id() -> String {
    let file = config_dir().join("device.json");
    if let Some(id) = std::fs::read_to_string(&file)
        .ok()
        .and_then(|t| serde_json::from_str::<Value>(&t).ok())
        .and_then(|v| v.get("id").and_then(|i| i.as_str()).map(String::from))
    {
        if id.len() == 16 && id.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)) {
            return id;
        }
    }
    let id: String = crate::crypto::random_bytes(8).iter().map(|b| format!("{b:02x}")).collect();
    if let Some(dir) = file.parent() {
        crate::db::create_private_dir(dir);
    }
    let _ = crate::storage::write_private(&file, json!({ "id": id }).to_string().as_bytes());
    id
}

fn platform() -> &'static str {
    if cfg!(target_os = "macos") {
        "Mac"
    } else if cfg!(windows) {
        "Windows"
    } else {
        "Linux"
    }
}

fn device_name() -> String {
    let host = hostname::get().map(|h| h.to_string_lossy().into_owned()).unwrap_or_default();
    let host = regex::Regex::new(r"(?i)\.local$").unwrap().replace(&host, "").into_owned();
    let host = regex::Regex::new(r"[-_]+").unwrap().replace_all(&host, " ").trim().to_string();
    let name = if host.is_empty() { platform().to_string() } else { host };
    crate::util::js_slice(&name, 60)
}

fn marker_prefix(db_file: &str) -> String {
    format!(".{}.open-", Path::new(db_file).file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default())
}

pub struct Presence {
    id: String,
    name: String,
    marked: Option<PathBuf>,
}

impl Default for Presence {
    fn default() -> Self {
        Presence { id: device_id(), name: device_name(), marked: None }
    }
}

impl Presence {
    fn marker_for(&self, db_file: &str) -> PathBuf {
        Path::new(db_file).parent().unwrap_or(Path::new("/")).join(format!("{}{}.json", marker_prefix(db_file), self.id))
    }

    pub fn clear(&mut self) {
        if let Some(m) = self.marked.take() {
            let _ = std::fs::remove_file(m);
        }
    }

    /// Writes (or moves, after a file switch) this computer's marker. `db_file` is None for the
    /// built-in location.
    pub fn beat(&mut self, db_file: Option<&str>) {
        let target = db_file.map(|f| self.marker_for(f));
        if self.marked.is_some() && self.marked != target {
            self.clear();
        }
        let Some(target) = target else { return };
        let marker = json!({ "device": self.id, "name": self.name, "platform": platform(), "at": now_ms() });
        let tmp = PathBuf::from(format!("{}.{}.tmp", target.to_string_lossy(), std::process::id()));
        let ok = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&tmp)
            .and_then(|mut f| std::io::Write::write_all(&mut f, marker.to_string().as_bytes()))
            .and_then(|_| std::fs::rename(&tmp, &target));
        if ok.is_ok() {
            self.marked = Some(target);
        } else {
            let _ = std::fs::remove_file(&tmp);
        }
    }

    pub fn others(&self, db_file: Option<&str>) -> Vec<Value> {
        let Some(db_file) = db_file else { return vec![] };
        let dir = Path::new(db_file).parent().unwrap_or(Path::new("/"));
        let prefix = marker_prefix(db_file);
        let Ok(read) = std::fs::read_dir(dir) else { return vec![] };
        let now = now_ms();
        let mut out: Vec<(i64, Value)> = vec![];
        for e in read.flatten() {
            let n = e.file_name().to_string_lossy().into_owned();
            if !n.starts_with(&prefix) || !n.ends_with(".json") {
                continue;
            }
            let Some(m) = std::fs::read_to_string(e.path()).ok().and_then(|t| serde_json::from_str::<Value>(&t).ok()) else { continue };
            let (Some(at), Some(name)) = (m.get("at").and_then(|a| a.as_f64()), m.get("name").and_then(|n| n.as_str())) else { continue };
            if m.get("device").and_then(|d| d.as_str()) == Some(&self.id) || now - at as i64 > STALE_MS {
                continue;
            }
            let platform = m.get("platform").map(|p| p.as_str().map(String::from).unwrap_or_else(|| p.to_string())).unwrap_or_default();
            out.push((
                at as i64,
                json!({ "name": crate::util::js_slice(name, 60), "platform": crate::util::js_slice(&platform, 20), "lastSeenAt": at as i64 }),
            ));
        }
        out.sort_by_key(|o| std::cmp::Reverse(o.0));
        out.into_iter().map(|o| o.1).collect()
    }
}

// ---------------------------------------------------------------- conflict copies

struct ChangeRow {
    table: Table,
    id: String,
    created_at: i64,
    updated_at: i64,
    deleted_at: Option<i64>,
    revision: Option<i64>,
}

fn change_rows(db: &Connection, table: Table) -> rusqlite::Result<Vec<ChangeRow>> {
    let sql = match table {
        Table::Categories => "SELECT id, created_at, updated_at, NULL, NULL FROM categories".to_string(),
        Table::Entries => {
            let mut st = db.prepare("PRAGMA table_info(entries)")?;
            let cols: HashSet<String> = st.query_map([], |r| r.get::<_, String>(1))?.filter_map(|r| r.ok()).collect();
            let deleted = if cols.contains("deleted_at") { "deleted_at" } else { "NULL" };
            let revision = if cols.contains("revision") { "revision" } else { "NULL" };
            format!("SELECT id, created_at, updated_at, {deleted}, {revision} FROM entries")
        }
    };
    let mut st = db.prepare(&sql)?;
    let rows = st
        .query_map([], |r| {
            Ok(ChangeRow { table, id: r.get(0)?, created_at: r.get(1)?, updated_at: r.get(2)?, deleted_at: r.get(3)?, revision: r.get(4)? })
        })?
        .collect();
    rows
}

fn rev(r: &ChangeRow) -> i64 {
    entry_revision(r.revision, r.updated_at, r.deleted_at)
}

fn diff(store: &Store, other: &Connection) -> rusqlite::Result<(Vec<ChangeRow>, Vec<String>)> {
    let ours_db = store.conn();
    let purged = purged_ids(ours_db);
    let wrapped = meta_of(ours_db, "wrapped_key");
    let incoming = if wrapped.is_some() && meta_of(other, "wrapped_key") == wrapped { purged_ids(other) } else { HashSet::new() };
    let deletions: Vec<String> = incoming.iter().filter(|id| !purged.contains(*id)).cloned().collect();
    let latest = now_ms() + 10 * 60_000;
    let mut rows = vec![];
    for table in [Table::Categories, Table::Entries] {
        let mine: std::collections::HashMap<String, ChangeRow> = change_rows(ours_db, table)?.into_iter().map(|r| (r.id.clone(), r)).collect();
        for row in change_rows(other, table)? {
            if purged.contains(&row.id) || incoming.contains(&row.id) {
                continue;
            }
            if rev(&row) <= latest && mine.get(&row.id).is_none_or(|m| rev(&row) > rev(m)) {
                rows.push(row);
            }
        }
    }
    Ok((rows, deletions))
}

fn open_ro(file: &Path) -> rusqlite::Result<Connection> {
    Connection::open_with_flags(file, OpenFlags::SQLITE_OPEN_READ_ONLY)
}

pub fn find_conflicts(store: &Store) -> Vec<Value> {
    if store.file == MEMORY {
        return vec![];
    }
    let path = Path::new(&store.file);
    let dir = path.parent().unwrap_or(Path::new("/"));
    let base = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let ext = path.extension().map(|e| format!(".{}", e.to_string_lossy())).unwrap_or_default();
    let stem = &base[..base.len() - ext.len()];
    let Some(ours) = meta_of(store.conn(), "created_at") else { return vec![] };
    let Ok(read) = std::fs::read_dir(dir) else { return vec![] };
    let mut out: Vec<(f64, Value)> = vec![];
    for e in read.flatten() {
        let name = e.file_name().to_string_lossy().into_owned();
        let name_ext = Path::new(&name).extension().map(|x| format!(".{}", x.to_string_lossy())).unwrap_or_default();
        if name == base || !name.starts_with(stem) || name_ext.to_lowercase() != ext.to_lowercase() || name.starts_with('.') {
            continue;
        }
        let file = dir.join(&name);
        let Ok(st) = std::fs::metadata(&file) else { continue };
        if !st.is_file() || st.len() == 0 {
            continue;
        }
        let Ok(db) = open_ro(&file) else { continue };
        let app_id: i64 = db.query_row("PRAGMA application_id", [], |r| r.get(0)).unwrap_or(0);
        if app_id != APP_ID || meta_of(&db, "created_at").as_deref() != Some(ours.as_str()) {
            continue;
        }
        let Ok((rows, deletions)) = diff(store, &db) else { continue };
        let changes = rows.len() + deletions.len();
        if changes == 0 {
            continue;
        }
        let modified = st.modified().ok().and_then(|m| m.duration_since(std::time::UNIX_EPOCH).ok()).map(|d| d.as_secs_f64() * 1000.0).unwrap_or(0.0);
        out.push((modified, json!({ "path": file.to_string_lossy(), "name": name, "modifiedAt": modified, "changes": changes })));
    }
    out.sort_by(|a, b| b.0.partial_cmp(&a.0).unwrap());
    out.into_iter().map(|o| o.1).collect()
}

/// Brings over the files of an item taken from the other copy, and drops ones it no longer has.
fn copy_files(s: &mut Store, other: &Connection, key: &[u8], entry_id: &str) -> Result<()> {
    let Some(row) = s.get(Table::Entries, entry_id)? else { return Ok(()) };
    let wanted: HashSet<String> = crate::vault::read_entry(key, &row)?.data.attachments.into_iter().map(|a| a.id).collect();
    let have: HashSet<String> = s.file_ids(entry_id)?.into_iter().collect();
    for id in have.difference(&wanted) {
        s.delete_file(id)?;
    }
    let known = other.query_row("SELECT count(*) FROM sqlite_master WHERE name = 'files'", [], |r| r.get::<_, i64>(0))? > 0;
    if !known {
        return Ok(());
    }
    let mut st = other.prepare("SELECT id, entry_id, blob, created_at FROM files WHERE entry_id = ?")?;
    let rows = st.query_map([entry_id], crate::db::file_of)?.collect::<rusqlite::Result<Vec<_>>>()?;
    for row in rows {
        if wanted.contains(&row.id) && !have.contains(&row.id) {
            s.put_file(&row)?;
        }
    }
    Ok(())
}

/// Merges a conflict copy (newest version of each row wins), then archives and removes it.
pub fn merge_conflict(store: &mut Store, file: &str, key: &[u8]) -> Result<Value> {
    let fail = |m: &str| HttpError::new(409, m);
    let known = find_conflicts(store).iter().any(|c| c.get("path").and_then(|p| p.as_str()) == Some(file));
    if !known {
        return Err(fail("That copy is no longer there, or has nothing new"));
    }
    use std::os::unix::fs::MetadataExt;
    let snap = |p: &str| std::fs::metadata(p).ok().map(|m| (m.dev(), m.ino(), m.size(), m.mtime(), m.mtime_nsec()));
    let original = snap(file);
    let db = open_ro(Path::new(file)).map_err(|_| fail("Couldn’t merge that copy"))?;
    db.execute_batch("BEGIN").map_err(|_| fail("Couldn’t merge that copy"))?;
    let mut merged = 0usize;
    let mut skipped = 0usize;
    let result = store.transaction(|s| {
        if key.iter().all(|b| *b == 0) {
            return Err(HttpError::locked());
        }
        let app_id: i64 = db.query_row("PRAGMA application_id", [], |r| r.get(0))?;
        if app_id != APP_ID || meta_of(&db, "created_at") != meta_of(s.conn(), "created_at") {
            return Err(fail("That copy no longer belongs to this vault"));
        }
        let (rows, deletions) = diff(s, &db)?;
        for row in rows {
            let blob: Vec<u8> = db.query_row(&format!("SELECT blob FROM {} WHERE id = ?", row.table.name()), [&row.id], |r| r.get(0))?;
            let aad = if row.table == Table::Entries { entry_aad(&row.id) } else { category_aad(&row.id) };
            if !decrypts(key, &blob, &aad) {
                skipped += 1;
                continue;
            }
            let id = row.id.clone();
            s.put_raw(row.table, &crate::db::Row {
                id: row.id,
                blob,
                created_at: row.created_at,
                updated_at: row.updated_at,
                deleted_at: row.deleted_at,
                revision: row.revision,
            })?;
            if row.table == Table::Entries {
                copy_files(s, &db, key, &id)?;
            }
            merged += 1;
        }
        if !deletions.is_empty() {
            let mut folders: HashSet<String> = HashSet::new();
            for id in &deletions {
                s.delete(Table::Entries, id)?;
                for file in s.file_ids(id)? {
                    s.delete_file(&file)?;
                }
                if s.delete(Table::Categories, id)? {
                    folders.insert(id.clone());
                }
            }
            if !folders.is_empty() {
                for entry in crate::vault::list_entries(s, key)? {
                    if entry.data.category_id.as_ref().is_some_and(|c| folders.contains(c)) {
                        crate::vault::patch_entry(s, key, &entry.id, |d| d.category_id = None, None, true)?;
                    }
                }
            }
            s.remember_purged(&deletions)?;
            merged += deletions.len();
        }
        crate::vault::seal_files(s, key)?;
        Ok(())
    });
    drop(db);
    result.map_err(|e| if e.status == 401 { e } else { HttpError::new(409, e.message) })?;
    if snap(file) == original {
        let suffix = if skipped > 0 { "needs-review" } else { "merged" };
        let archive = format!("{file}.{}.{suffix}", crate::crypto::random_id());
        let copied = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&archive)
            .and_then(|mut out| std::io::copy(&mut std::fs::File::open(file)?, &mut out));
        if copied.is_ok() && snap(file) == original {
            let _ = std::fs::remove_file(file);
        }
    }
    Ok(json!({ "merged": merged, "skipped": skipped }))
}
