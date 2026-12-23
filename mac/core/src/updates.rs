//! Signed updates: check the feed (its address is in Info.plist) shortly after launch and every six
//! hours, download in the background, verify, then offer it. Updates are signed with minisign, and
//! the signed version must match the announced one.

use crate::Events;
use base64::Engine;
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

const FIRST_CHECK: Duration = Duration::from_secs(4);
const RECHECK: Duration = Duration::from_secs(6 * 60 * 60);
const MAX_SIZE: usize = 300 << 20;
const STALLED: Duration = Duration::from_secs(30);

pub struct Config {
    pub current: String,
    pub url: String,
    pub key: String,
    pub bundle: PathBuf,
}

enum Phase {
    None,
    Downloading { version: String },
    /// `problem`: why the last try to install it failed.
    Ready { version: String, notes: Value, bytes: Vec<u8>, problem: Option<String> },
    Installing { version: String },
    Failed { message: String },
}

struct State {
    phase: Phase,
    dismissed: bool,
    skipped: Option<String>,
}

pub struct Updates {
    config: Config,
    events: Events,
    state: Mutex<State>,
    /// The install under way, so quitting waits for it instead of stopping it half-way.
    installing: Mutex<Option<std::thread::JoinHandle<()>>>,
    me: std::sync::Weak<Updates>,
}

fn skip_file() -> PathBuf {
    keys_server::db::config_dir().join("update-native.json")
}

fn read_skipped() -> Option<String> {
    let text = std::fs::read_to_string(skip_file()).ok()?;
    serde_json::from_str::<Value>(&text).ok()?.get("skip")?.as_str().map(String::from)
}

fn numbers(v: &str) -> Vec<u64> {
    v.trim_start_matches('v').split(['.', '-', '+']).take(3).map(|n| n.parse().unwrap_or(0)).collect()
}

pub fn newer(announced: &str, current: &str) -> bool {
    numbers(announced) > numbers(current)
}

fn unbase64(s: &str) -> Result<String, String> {
    let bytes = base64::engine::general_purpose::STANDARD.decode(s.trim()).map_err(|_| "the update’s signature can’t be read")?;
    String::from_utf8(bytes).map_err(|_| "the update’s signature can’t be read".into())
}

/// The bytes are signed with our key, and signed as this version (so an old release can't be
/// passed off as a new one).
pub fn verify(bytes: &[u8], signature: &str, key: &str, version: &str) -> Result<(), String> {
    let bad = |_| "the update’s signature is wrong".to_string();
    let key = minisign_verify::PublicKey::decode(&unbase64(key)?).map_err(bad)?;
    let signature = minisign_verify::Signature::decode(&unbase64(signature)?).map_err(bad)?;
    key.verify(bytes, &signature, true).map_err(bad)?;
    let signed = signature.trusted_comment().split('\t').find_map(|f| f.strip_prefix("version:"));
    if signed.map(|v| v.trim_start_matches('v')) != Some(version.trim_start_matches('v')) {
        return Err("the update was signed for another version".into());
    }
    Ok(())
}

/// Unpacks the new app beside the old one, then swaps them, putting the old one back on failure.
pub fn replace_bundle(bytes: &[u8], bundle: &Path) -> Result<(), String> {
    let folder = bundle.parent().filter(|_| bundle.extension().is_some_and(|e| e == "app")).ok_or("Keys isn’t running from an app")?;
    let work = tempfile::Builder::new()
        .prefix(".keys-update-")
        .tempdir_in(folder)
        .map_err(|_| "Keys can’t change the folder it’s in. Move it to a folder you own, then try again")?;
    let fresh = work.path().join("new");
    tar::Archive::new(flate2::read::GzDecoder::new(bytes)).unpack(&fresh).map_err(|e| format!("the update couldn’t be unpacked: {e}"))?;
    let app = std::fs::read_dir(&fresh)
        .map_err(|e| e.to_string())?
        .flatten()
        .map(|e| e.path())
        .find(|p| p.extension().is_some_and(|e| e == "app") && p.join("Contents/MacOS").is_dir())
        .ok_or("the update has no app in it")?;
    let old = work.path().join("old.app");
    std::fs::rename(bundle, &old).map_err(|e| format!("Keys couldn’t be replaced: {e}"))?;
    if let Err(e) = std::fs::rename(&app, bundle) {
        let _ = std::fs::rename(&old, bundle);
        return Err(format!("Keys couldn’t be replaced: {e}"));
    }
    Ok(())
}

impl Updates {
    pub fn new(config: Config, events: Events) -> Arc<Updates> {
        Arc::new_cyclic(|me| Updates {
            config,
            events,
            state: Mutex::new(State { phase: Phase::None, dismissed: false, skipped: read_skipped() }),
            installing: Mutex::new(None),
            me: me.clone(),
        })
    }

    pub async fn run(self: Arc<Self>) {
        tokio::time::sleep(FIRST_CHECK).await;
        loop {
            let idle = matches!(self.state.lock().unwrap().phase, Phase::None | Phase::Failed { .. });
            if idle {
                if let Err(e) = self.look().await {
                    eprintln!("Update check failed: {e}");
                    self.state.lock().unwrap().phase = Phase::Failed { message: e };
                }
            }
            tokio::time::sleep(RECHECK).await;
        }
    }

    /// None: there's nothing at that address.
    async fn fetch(url: &str, max: usize) -> Result<Option<Vec<u8>>, String> {
        let local = url.starts_with("http://127.0.0.1:");
        if !url.starts_with("https://") && !local {
            return Err("the update address isn’t secure".into());
        }
        let client = reqwest::Client::builder().https_only(!local).connect_timeout(STALLED).read_timeout(STALLED).build().map_err(|e| e.to_string())?;
        let offline = |_| "the update server can’t be reached. Check your internet connection".to_string();
        let mut res = client.get(url).send().await.map_err(offline)?;
        if res.status() == reqwest::StatusCode::NOT_FOUND {
            return Ok(None);
        }
        if !res.status().is_success() {
            return Err(format!("the update server answered {}", res.status().as_u16()));
        }
        let mut out = vec![];
        while let Some(part) = res.chunk().await.map_err(offline)? {
            out.extend_from_slice(&part);
            if out.len() > max {
                return Err("the update is too large".into());
            }
        }
        Ok(Some(out))
    }

    async fn look(&self) -> Result<(), String> {
        if self.config.key.is_empty() || self.config.url.is_empty() {
            return Err("updates aren’t set up in this build".into());
        }
        let Some(feed) = Self::fetch(&self.config.url, 1 << 20).await? else {
            self.state.lock().unwrap().phase = Phase::None; // nothing has been released yet
            return Ok(());
        };
        let feed: Value = serde_json::from_slice(&feed).map_err(|_| "the update feed can’t be read")?;
        let version = feed["version"].as_str().unwrap_or("").trim_start_matches('v').to_string();
        let target = if cfg!(target_arch = "aarch64") { "darwin-aarch64" } else { "darwin-x86_64" };
        let build = &feed["platforms"][target];
        {
            let mut s = self.state.lock().unwrap();
            if !newer(&version, &self.config.current) || s.skipped.as_deref() == Some(&version) {
                s.phase = Phase::None;
                return Ok(());
            }
            s.phase = Phase::Downloading { version: version.clone() };
        }
        let bytes = Self::fetch(build["url"].as_str().unwrap_or(""), MAX_SIZE).await?.ok_or("the update can’t be downloaded")?;
        verify(&bytes, build["signature"].as_str().unwrap_or(""), &self.config.key, &version)?;
        let mut s = self.state.lock().unwrap();
        if s.skipped.as_deref() == Some(&version) {
            s.phase = Phase::None;
        } else {
            s.dismissed = false;
            s.phase = Phase::Ready { version, notes: feed["notes"].clone(), bytes, problem: None };
        }
        Ok(())
    }

    /// The downloaded update, now marked as installing.
    fn take_ready(&self) -> Option<(String, Value, Vec<u8>)> {
        let mut s = self.state.lock().unwrap();
        match std::mem::replace(&mut s.phase, Phase::None) {
            Phase::Ready { version, notes, bytes, .. } => {
                s.phase = Phase::Installing { version: version.clone() };
                Some((version, notes, bytes))
            }
            other => {
                s.phase = other;
                None
            }
        }
    }

    /// Called as Keys quits: a downloaded update the person didn't skip goes in now.
    pub fn install_on_exit(&self) {
        if let Some(work) = self.installing.lock().unwrap().take() {
            let _ = work.join();
            return;
        }
        if let Some((_, _, bytes)) = self.take_ready() {
            if let Err(e) = replace_bundle(&bytes, &self.config.bundle) {
                eprintln!("Installing the update failed: {e}");
            }
        }
    }
}

impl keys_server::Updates for Updates {
    fn status(&self) -> Value {
        let s = self.state.lock().unwrap();
        let current = &self.config.current;
        match &s.phase {
            Phase::None => json!({ "state": "none", "current": current }),
            Phase::Downloading { version } => json!({ "state": "downloading", "current": current, "version": version }),
            Phase::Ready { version, notes, problem, .. } => {
                json!({ "state": "ready", "current": current, "version": version, "notes": notes, "dismissed": s.dismissed, "error": problem })
            }
            Phase::Installing { version } => json!({ "state": "installing", "current": current, "version": version }),
            Phase::Failed { message } => json!({ "state": "error", "current": current, "error": message }),
        }
    }

    fn install(&self) -> Result<(), String> {
        let mut installing = self.installing.lock().unwrap();
        let (version, notes, bytes) = self.take_ready().ok_or("There’s no downloaded update")?;
        let Some(me) = self.me.upgrade() else { return Ok(()) };
        *installing = Some(std::thread::spawn(move || match replace_bundle(&bytes, &me.config.bundle) {
            Ok(()) => (me.events)("restart"),
            Err(e) => {
                eprintln!("Installing the update failed: {e}");
                // Offered again, with the reason, so it can be retried.
                me.state.lock().unwrap().phase = Phase::Ready { version, notes, bytes, problem: Some(format!("The update couldn’t be installed: {e}")) };
            }
        }));
        Ok(())
    }

    fn skip(&self) {
        let mut s = self.state.lock().unwrap();
        let version = match &s.phase {
            Phase::Ready { version, .. } | Phase::Downloading { version } => version.clone(),
            _ => return,
        };
        let _ = std::fs::create_dir_all(keys_server::db::config_dir());
        let _ = std::fs::write(skip_file(), json!({ "skip": version }).to_string());
        s.skipped = Some(version);
        s.phase = Phase::None;
    }

    fn later(&self) {
        self.state.lock().unwrap().dismissed = true;
    }

    fn check(&self) -> std::pin::Pin<Box<dyn std::future::Future<Output = Value> + Send>> {
        let Some(me) = self.me.upgrade() else { return Box::pin(async { json!({ "state": "none" }) }) };
        Box::pin(async move {
            // Asking by hand brings a skipped version back.
            let busy = {
                let mut s = me.state.lock().unwrap();
                s.skipped = None;
                s.dismissed = false;
                let _ = std::fs::remove_file(skip_file());
                matches!(s.phase, Phase::Downloading { .. } | Phase::Ready { .. } | Phase::Installing { .. })
            };
            if !busy {
                if let Err(e) = me.look().await {
                    me.state.lock().unwrap().phase = Phase::Failed { message: e };
                }
            }
            keys_server::Updates::status(me.as_ref())
        })
    }
}
