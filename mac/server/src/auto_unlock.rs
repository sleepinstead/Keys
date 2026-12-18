//! "Open without a PIN or password on this computer" (web/server/autoUnlock.ts):
//! the vault key in `autounlock.json` in the config folder, filed under the vault's identity.

use crate::db::config_dir;
use base64::engine::general_purpose::STANDARD;
use base64::Engine;
use serde_json::{Map, Value};
use std::path::PathBuf;

pub struct AutoUnlock {
    file: Option<PathBuf>,
    memory: Map<String, Value>,
}

impl AutoUnlock {
    pub fn new(memory_only: bool) -> Self {
        AutoUnlock { file: (!memory_only).then(|| config_dir().join("autounlock.json")), memory: Map::new() }
    }

    pub fn id(where_: &str, created_at: Option<&str>, wrapped_key: Option<&str>) -> Option<String> {
        let (c, w) = (created_at?, wrapped_key?);
        Some(crate::crypto::sha256_hex(format!("{where_}\n{c}\n{w}").as_bytes()))
    }

    fn read(&self) -> Map<String, Value> {
        let Some(file) = &self.file else { return self.memory.clone() };
        std::fs::read_to_string(file)
            .ok()
            .and_then(|t| serde_json::from_str::<Value>(&t).ok())
            .and_then(|v| match v {
                Value::Object(m) => Some(m),
                _ => None,
            })
            .unwrap_or_default()
    }

    fn write(&mut self, all: Map<String, Value>) -> std::io::Result<()> {
        let Some(file) = self.file.clone() else {
            self.memory = all;
            return Ok(());
        };
        if all.is_empty() {
            let _ = std::fs::remove_file(&file);
            return Ok(());
        }
        if let Some(dir) = file.parent() {
            crate::db::create_private_dir(dir);
        }
        let tmp = file.with_extension(format!("{}.tmp", std::process::id()));
        crate::storage::write_private(&tmp, serde_json::to_string(&Value::Object(all)).unwrap().as_bytes())?;
        std::fs::rename(&tmp, &file)?;
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o600));
        Ok(())
    }

    fn encoded(&self, id: Option<&str>) -> Option<String> {
        let v = self.read().get(id?)?.as_str()?.to_string();
        let ok = v.len() == 44 && v.ends_with('=') && v[..43].bytes().all(|b| b.is_ascii_alphanumeric() || b == b'+' || b == b'/');
        ok.then_some(v)
    }

    pub fn has(&self, id: Option<&str>) -> bool {
        self.encoded(id).is_some()
    }

    pub fn get(&self, id: Option<&str>) -> Option<crate::crypto::Key> {
        let v = self.encoded(id)?;
        STANDARD.decode(v).ok().map(zeroize::Zeroizing::new)
    }

    pub fn save(&mut self, id: &str, key: &[u8]) -> std::io::Result<()> {
        let mut all = self.read();
        all.insert(id.to_string(), Value::String(STANDARD.encode(key)));
        self.write(all)
    }

    pub fn remove(&mut self, id: Option<&str>) -> std::io::Result<()> {
        let Some(id) = id else { return Ok(()) };
        let mut all = self.read();
        if all.remove(id).is_none() {
            return Ok(());
        }
        self.write(all)
    }
}
