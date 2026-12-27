//! The SQLite file, exactly as web/server/db.ts lays it out: tables `meta`, `entries`,
//! `categories`, `PRAGMA user_version` for migrations and `application_id` 'KEYS'.
//! Only ciphertext, ids, timestamps and non-secret settings reach this layer.

use crate::error::Result;
use crate::util::now_ms;
use rusqlite::{params, Connection, OpenFlags, OptionalExtension};
use std::collections::HashSet;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::time::Duration;

pub const APP_ID: i64 = 0x4b455953;
pub const MEMORY: &str = ":memory:";

/// Finished: apps up to 0.0.2 refuse a file with a higher `user_version`, so it stays at 3 for good.
/// Anything newer goes in `ADDITIONS`, which older apps don't notice.
const MIGRATIONS: [&str; 3] = [
    "CREATE TABLE meta (
       key   TEXT PRIMARY KEY,
       value TEXT NOT NULL
     );
     CREATE TABLE entries (
       id         TEXT PRIMARY KEY,
       blob       BLOB NOT NULL,
       created_at INTEGER NOT NULL,
       updated_at INTEGER NOT NULL
     );
     CREATE TABLE categories (
       id         TEXT PRIMARY KEY,
       blob       BLOB NOT NULL,
       created_at INTEGER NOT NULL,
       updated_at INTEGER NOT NULL
     );",
    "ALTER TABLE entries ADD COLUMN deleted_at INTEGER;",
    "ALTER TABLE entries ADD COLUMN revision INTEGER;",
];

/// Added to every database this version opens. Attached files are encrypted, and apart from items so lists
/// and audits don't read them. The triggers also work inside older apps, which don't know about files
/// (deleted with their item) or the emergency kit (it can't outlive the key it opens).
const ADDITIONS: &str = "CREATE TABLE IF NOT EXISTS files (
       id         TEXT PRIMARY KEY,
       entry_id   TEXT NOT NULL,
       blob       BLOB NOT NULL,
       created_at INTEGER NOT NULL
     );
     CREATE INDEX IF NOT EXISTS files_entry ON files (entry_id);
     CREATE TRIGGER IF NOT EXISTS files_follow_entry AFTER DELETE ON entries BEGIN
       DELETE FROM files WHERE entry_id = OLD.id;
     END;
     CREATE TRIGGER IF NOT EXISTS recovery_follows_key AFTER UPDATE OF value ON meta
     WHEN NEW.key = 'wrapped_key' AND NEW.value <> OLD.value BEGIN
       DELETE FROM meta WHERE key = 'recovery';
     END;";

/// What unreleased builds wrote, before the version number was settled. vault::settle_format brings it back to 3.
const UNSETTLED: i64 = 4;

/// Per-user config folder: `~/Library/Application Support/Keys` on a Mac (same as the Node server).
pub fn config_dir() -> PathBuf {
    let home = home_dir();
    if cfg!(target_os = "macos") {
        home.join("Library").join("Application Support").join("Keys")
    } else if cfg!(windows) {
        std::env::var_os("APPDATA").map(PathBuf::from).unwrap_or_else(|| home.join("AppData").join("Roaming")).join("Keys")
    } else {
        std::env::var_os("XDG_CONFIG_HOME").map(PathBuf::from).unwrap_or_else(|| home.join(".config")).join("keys")
    }
}

/// `os.homedir()`: $HOME first, so tests and experiments can point it at a scratch folder.
pub fn home_dir() -> PathBuf {
    std::env::var_os("HOME").filter(|h| !h.is_empty()).map(PathBuf::from).unwrap_or_else(|| PathBuf::from("/"))
}

pub fn default_db_file() -> PathBuf {
    config_dir().join("Keys.sqlite")
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Table {
    Entries,
    Categories,
}

impl Table {
    pub fn name(self) -> &'static str {
        match self {
            Table::Entries => "entries",
            Table::Categories => "categories",
        }
    }
    fn columns(self) -> &'static str {
        match self {
            Table::Entries => "id, blob, created_at, updated_at, deleted_at, revision",
            Table::Categories => "id, blob, created_at, updated_at, NULL, NULL",
        }
    }
}

#[derive(Clone, Debug)]
pub struct Row {
    pub id: String,
    pub blob: Vec<u8>,
    pub created_at: i64,
    pub updated_at: i64,
    pub deleted_at: Option<i64>,
    pub revision: Option<i64>,
}

#[derive(Clone, Debug)]
pub struct FileRow {
    pub id: String,
    pub entry_id: String,
    pub blob: Vec<u8>,
    pub created_at: i64,
}

pub fn file_of(r: &rusqlite::Row) -> rusqlite::Result<FileRow> {
    Ok(FileRow { id: r.get(0)?, entry_id: r.get(1)?, blob: r.get(2)?, created_at: r.get(3)? })
}

pub fn entry_revision(revision: Option<i64>, updated_at: i64, deleted_at: Option<i64>) -> i64 {
    revision.unwrap_or(0).max(updated_at).max(deleted_at.unwrap_or(0))
}

fn row_of(r: &rusqlite::Row) -> rusqlite::Result<Row> {
    Ok(Row {
        id: r.get(0)?,
        blob: r.get(1)?,
        created_at: r.get(2)?,
        updated_at: r.get(3)?,
        deleted_at: r.get(4)?,
        revision: r.get(5)?,
    })
}

pub fn purged_ids(conn: &Connection) -> HashSet<String> {
    let raw: Option<String> = conn.query_row("SELECT value FROM meta WHERE key = 'purged'", [], |r| r.get(0)).optional().ok().flatten();
    let value: serde_json::Value = serde_json::from_str(raw.as_deref().unwrap_or("[]")).unwrap_or(serde_json::Value::Null);
    match value {
        serde_json::Value::Array(a) => {
            a.into_iter().filter_map(|v| v.as_str().filter(|s| crate::util::js_len(s) <= 64).map(String::from)).collect()
        }
        _ => HashSet::new(),
    }
}

pub fn meta_of(conn: &Connection, key: &str) -> Option<String> {
    conn.query_row("SELECT value FROM meta WHERE key = ?", [key], |r| r.get(0)).optional().ok().flatten()
}

const SQLITE_HEADER: &[u8; 16] = b"SQLite format 3\0";

/// Checks that a file is safe to open as a Keys database without changing it. Returns whether it's empty.
pub fn inspect_database(file: &Path) -> std::result::Result<bool, String> {
    let meta = std::fs::metadata(file).map_err(|_| "That file doesn’t exist, or this app can’t see it".to_string())?;
    if !meta.is_file() {
        return Err("That’s a folder, not a database file".into());
    }
    if std::fs::OpenOptions::new().read(true).write(true).open(file).is_err() {
        return Err("Keys can’t read and write that file. Check its permissions".into());
    }
    if meta.len() == 0 {
        return Ok(true);
    }
    let mut head = [0u8; 16];
    {
        use std::io::Read;
        let mut f = std::fs::File::open(file).map_err(|_| "That file doesn’t exist, or this app can’t see it".to_string())?;
        let _ = f.read(&mut head);
    }
    if &head != SQLITE_HEADER {
        return Err("That isn’t a SQLite database. If it’s in iCloud or Google Drive, make sure it’s downloaded to this device".into());
    }
    let damaged = || "That database file is damaged or still syncing".to_string();
    let db = Connection::open_with_flags(file, OpenFlags::SQLITE_OPEN_READ_ONLY).map_err(|_| damaged())?;
    let tables: Vec<String> = {
        let mut st = db.prepare("SELECT name FROM sqlite_master WHERE type = 'table'").map_err(|_| damaged())?;
        let rows = st.query_map([], |r| r.get(0)).map_err(|_| damaged())?;
        rows.filter_map(|r| r.ok()).collect()
    };
    if tables.is_empty() {
        return Ok(true);
    }
    if !["meta", "entries", "categories"].iter().all(|t| tables.iter().any(|n| n == t)) {
        return Err("That SQLite file isn’t a Keys database".into());
    }
    let check: String = db.query_row("PRAGMA quick_check", [], |r| r.get(0)).map_err(|_| damaged())?;
    if check != "ok" {
        return Err("That database file is damaged".into());
    }
    Ok(false)
}

#[derive(Clone, Copy, PartialEq, Debug)]
struct Seen {
    ino: u64,
    dev: u64,
    size: u64,
    mtime_ns: i128,
}

pub struct Store {
    conn: Connection,
    pub file: String,
    /// Bumped every time the file is re-read because another device changed it.
    pub revision: u64,
    /// Set when the file was re-read; Storage drains it to notify listeners.
    pub reloaded: bool,
    seen: Option<Seen>,
}

impl Store {
    /// Opens (creating if needed) and migrates. Only the default location's folder is created.
    pub fn open(file: &str) -> Result<Store> {
        if file != MEMORY && Path::new(file) == default_db_file() {
            if let Some(dir) = Path::new(file).parent() {
                create_private_dir(dir);
            }
        }
        let conn = Self::connect(file)?;
        Self::migrate(&conn)?;
        let app_id: i64 = conn.query_row("PRAGMA application_id", [], |r| r.get(0))?;
        if app_id != APP_ID {
            conn.execute_batch(&format!("PRAGMA application_id = {APP_ID}"))?;
        }
        if file != MEMORY {
            if let Ok(m) = std::fs::symlink_metadata(file) {
                if !m.file_type().is_symlink() {
                    use std::os::unix::fs::PermissionsExt;
                    let _ = std::fs::set_permissions(file, std::fs::Permissions::from_mode(0o600));
                }
            }
        }
        let mut store = Store { conn, file: file.to_string(), revision: 0, reloaded: false, seen: None };
        store.remember();
        Ok(store)
    }

    fn connect(file: &str) -> Result<Connection> {
        let conn = if file == MEMORY { Connection::open_in_memory()? } else { Connection::open(file)? };
        conn.busy_timeout(Duration::from_millis(5000))?;
        // Rollback journal, not WAL: no -wal/-shm side files for sync services to mangle.
        conn.execute_batch(
            "PRAGMA journal_mode = DELETE;
             PRAGMA synchronous = FULL;
             PRAGMA fullfsync = ON;
             PRAGMA foreign_keys = ON;
             PRAGMA secure_delete = ON;",
        )?;
        Ok(conn)
    }

    fn migrate(conn: &Connection) -> Result<()> {
        let version: i64 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
        for (v, sql) in MIGRATIONS.iter().enumerate().skip(version as usize) {
            conn.execute_batch("BEGIN IMMEDIATE")?;
            let step = conn.execute_batch(sql).and_then(|_| conn.execute_batch(&format!("PRAGMA user_version = {}", v + 1)));
            match step {
                Ok(()) => conn.execute_batch("COMMIT")?,
                Err(e) => {
                    if !conn.is_autocommit() {
                        let _ = conn.execute_batch("ROLLBACK");
                    }
                    return Err(e.into());
                }
            }
        }
        conn.execute_batch(ADDITIONS)?;
        Ok(())
    }

    pub fn unsettled(&self) -> Result<bool> {
        Ok(self.conn.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0))? == UNSETTLED)
    }

    pub fn settle(&self) -> Result<()> {
        Ok(self.conn.execute_batch(&format!("PRAGMA user_version = {}", MIGRATIONS.len()))?)
    }

    pub fn conn(&self) -> &Connection {
        &self.conn
    }

    fn in_transaction(&self) -> bool {
        !self.conn.is_autocommit()
    }

    // ------------------------------------------------------------- shared files

    fn stat(&self) -> Option<Seen> {
        if self.file == MEMORY {
            return None;
        }
        let m = std::fs::metadata(&self.file).ok()?;
        Some(Seen { ino: m.ino(), dev: m.dev(), size: m.size(), mtime_ns: m.mtime() as i128 * 1_000_000_000 + m.mtime_nsec() as i128 })
    }

    fn remember(&mut self) {
        self.seen = self.stat();
    }

    pub fn changed_on_disk(&self) -> bool {
        match (self.stat(), self.seen) {
            (Some(now), Some(seen)) => now != seen,
            _ => false,
        }
    }

    /// Re-reads the file if another device replaced it.
    pub fn refresh(&mut self) -> bool {
        if self.file == MEMORY || self.in_transaction() || !self.changed_on_disk() {
            return false;
        }
        let next = match Self::connect(&self.file) {
            Ok(c) => c,
            Err(_) => return false,
        };
        if next.query_row("SELECT count(*) FROM meta", [], |r| r.get::<_, i64>(0)).is_err() || Self::migrate(&next).is_err() {
            return false;
        }
        self.conn = next;
        self.remember();
        self.revision += 1;
        self.reloaded = true;
        true
    }

    fn write<T>(&mut self, run: impl FnOnce(&Connection) -> rusqlite::Result<T>) -> Result<T> {
        if !self.in_transaction() {
            self.refresh();
        }
        let result = run(&self.conn)?;
        if !self.in_transaction() {
            self.remember();
        }
        Ok(result)
    }

    pub fn transaction<T>(&mut self, f: impl FnOnce(&mut Store) -> Result<T>) -> Result<T> {
        self.refresh();
        self.conn.execute_batch("BEGIN IMMEDIATE")?;
        match f(self) {
            Ok(v) => {
                if let Err(e) = self.conn.execute_batch("COMMIT") {
                    if self.in_transaction() {
                        let _ = self.conn.execute_batch("ROLLBACK");
                    }
                    return Err(e.into());
                }
                self.remember();
                Ok(v)
            }
            Err(e) => {
                if self.in_transaction() {
                    let _ = self.conn.execute_batch("ROLLBACK");
                }
                Err(e)
            }
        }
    }

    /// Removes every item, category, setting and key, then compacts the file.
    pub fn wipe(&mut self) -> Result<()> {
        self.transaction(|s| {
            for t in ["files", "entries", "categories", "meta"] {
                s.conn.execute_batch(&format!("DELETE FROM {t}"))?;
            }
            Ok(())
        })?;
        if self.conn.execute_batch("VACUUM").is_err() {
            eprintln!("Compacting after erase failed");
        }
        self.remember();
        Ok(())
    }

    /// The file was there and now isn't.
    pub fn vanished(&self) -> bool {
        self.file != MEMORY && self.seen.is_some() && !Path::new(&self.file).exists()
    }

    pub fn copy_to(&mut self, file: &str) -> Result<()> {
        self.refresh();
        self.conn.execute("VACUUM INTO ?", [file])?;
        Ok(())
    }

    pub fn get_meta(&mut self, key: &str) -> Result<Option<String>> {
        self.refresh();
        Ok(self.conn.query_row("SELECT value FROM meta WHERE key = ?", [key], |r| r.get(0)).optional()?)
    }

    pub fn set_meta(&mut self, key: &str, value: &str) -> Result<()> {
        self.write(|c| {
            c.execute("INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value", params![key, value])
        })?;
        Ok(())
    }

    pub fn delete_meta(&mut self, key: &str) -> Result<()> {
        self.write(|c| c.execute("DELETE FROM meta WHERE key = ?", [key]))?;
        Ok(())
    }

    pub fn all(&mut self, table: Table) -> Result<Vec<Row>> {
        self.refresh();
        let mut st = self.conn.prepare(&format!("SELECT {} FROM {} ORDER BY created_at", table.columns(), table.name()))?;
        let rows = st.query_map([], row_of)?.collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(rows)
    }

    pub fn get(&mut self, table: Table, id: &str) -> Result<Option<Row>> {
        self.refresh();
        let mut st = self.conn.prepare(&format!("SELECT {} FROM {} WHERE id = ?", table.columns(), table.name()))?;
        Ok(st.query_row([id], row_of).optional()?)
    }

    pub fn set_deleted(&mut self, id: &str, at: Option<i64>) -> Result<bool> {
        let fallback = at.unwrap_or_else(now_ms);
        let n = self.write(|c| {
            c.execute(
                "UPDATE entries SET deleted_at = ?, revision = MAX(COALESCE(revision, 0) + 1, updated_at + 1, COALESCE(deleted_at, 0) + 1, ?) WHERE id = ?",
                params![at, fallback, id],
            )
        })?;
        Ok(n > 0)
    }

    pub fn insert(&mut self, table: Table, row: &Row) -> Result<()> {
        self.write(|c| {
            c.execute(
                &format!("INSERT INTO {} (id, blob, created_at, updated_at) VALUES (?, ?, ?, ?)", table.name()),
                params![row.id, row.blob, row.created_at, row.updated_at],
            )
        })?;
        Ok(())
    }

    pub fn put_raw(&mut self, table: Table, row: &Row) -> Result<()> {
        self.write(|c| match table {
            Table::Entries => c.execute(
                "INSERT OR REPLACE INTO entries (id, blob, created_at, updated_at, deleted_at, revision) VALUES (?, ?, ?, ?, ?, ?)",
                params![row.id, row.blob, row.created_at, row.updated_at, row.deleted_at, row.revision],
            ),
            Table::Categories => c.execute(
                "INSERT OR REPLACE INTO categories (id, blob, created_at, updated_at) VALUES (?, ?, ?, ?)",
                params![row.id, row.blob, row.created_at, row.updated_at],
            ),
        })?;
        Ok(())
    }

    pub fn update(&mut self, table: Table, id: &str, blob: &[u8], updated_at: i64, revision: Option<i64>) -> Result<bool> {
        let n = self.write(|c| match revision {
            None => c.execute(&format!("UPDATE {} SET blob = ?, updated_at = ? WHERE id = ?", table.name()), params![blob, updated_at, id]),
            Some(rev) => {
                c.execute("UPDATE entries SET blob = ?, updated_at = ?, revision = ? WHERE id = ?", params![blob, updated_at, rev, id])
            }
        })?;
        Ok(n > 0)
    }

    pub fn delete(&mut self, table: Table, id: &str) -> Result<bool> {
        let n = self.write(|c| c.execute(&format!("DELETE FROM {} WHERE id = ?", table.name()), [id]))?;
        Ok(n > 0)
    }

    // ---- attached files

    pub fn get_file(&mut self, id: &str) -> Result<Option<FileRow>> {
        self.refresh();
        Ok(self.conn.query_row("SELECT id, entry_id, blob, created_at FROM files WHERE id = ?", [id], file_of).optional()?)
    }

    pub fn file_ids(&mut self, entry_id: &str) -> Result<Vec<String>> {
        self.refresh();
        let mut st = self.conn.prepare("SELECT id FROM files WHERE entry_id = ?")?;
        let ids = st.query_map([entry_id], |r| r.get(0))?.collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(ids)
    }

    pub fn put_file(&mut self, f: &FileRow) -> Result<()> {
        self.write(|c| c.execute("INSERT OR REPLACE INTO files (id, entry_id, blob, created_at) VALUES (?, ?, ?, ?)", params![f.id, f.entry_id, f.blob, f.created_at]))?;
        Ok(())
    }

    pub fn delete_file(&mut self, id: &str) -> Result<()> {
        self.write(|c| c.execute("DELETE FROM files WHERE id = ?", [id]))?;
        Ok(())
    }

    /// Replaces everything with what `other` (an up-to-date Keys database) holds.
    pub fn replace_with(&mut self, other: &Path) -> Result<()> {
        self.refresh();
        self.conn.execute("ATTACH DATABASE ? AS other", [other.to_string_lossy()])?;
        let result = self.transaction(|s| {
            for (table, columns) in [
                ("meta", "key, value"),
                ("entries", "id, blob, created_at, updated_at, deleted_at, revision"),
                ("categories", "id, blob, created_at, updated_at"),
                ("files", "id, entry_id, blob, created_at"),
            ] {
                s.conn.execute_batch(&format!("DELETE FROM main.{table}; INSERT INTO main.{table} ({columns}) SELECT {columns} FROM other.{table};"))?;
            }
            let version: i64 = s.conn.query_row("PRAGMA other.user_version", [], |r| r.get(0))?;
            Ok(s.conn.execute_batch(&format!("PRAGMA main.user_version = {version}"))?)
        });
        let _ = self.conn.execute_batch("DETACH DATABASE other");
        result
    }

    pub fn remember_purged<'a>(&mut self, ids: impl IntoIterator<Item = &'a String>) -> Result<()> {
        // Keeps insertion order like a JS Set: the old list first, then the new ids.
        let raw = self.get_meta("purged")?;
        let mut list: Vec<String> = Vec::new();
        let existing = purged_ids(&self.conn);
        if let Some(raw) = raw {
            if let Ok(serde_json::Value::Array(a)) = serde_json::from_str::<serde_json::Value>(&raw) {
                for v in a {
                    if let Some(s) = v.as_str() {
                        if existing.contains(s) && !list.iter().any(|x| x == s) {
                            list.push(s.to_string());
                        }
                    }
                }
            }
        }
        for id in ids {
            if !list.contains(id) {
                list.push(id.clone());
            }
        }
        let start = list.len().saturating_sub(50_000);
        self.set_meta("purged", &serde_json::to_string(&list[start..]).unwrap())
    }
}

/// `mkdir -p` with mode 0700 for folders it creates.
pub fn create_private_dir(dir: &Path) {
    use std::os::unix::fs::DirBuilderExt;
    let _ = std::fs::DirBuilder::new().recursive(true).mode(0o700).create(dir);
}
