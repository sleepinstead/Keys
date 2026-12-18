//! Updates from GitHub releases, with Tauri's signed updater.
//!
//! Shortly after Keys opens it checks the release feed and, if there's a newer version, downloads
//! it in the background (the signature is checked against the public key in tauri.conf.json). The
//! UI then offers it in a toast:
//!   - Install: replace the app now and restart.
//!   - Not now: hide the offer; the update installs by itself when Keys quits, so the next launch
//!     is the new version.
//!   - Skip: never offer this version again (remembered in update.json in the config folder).

use serde_json::{json, Value};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tauri::AppHandle;
use tauri_plugin_updater::{Update, UpdaterExt};

const FIRST_CHECK: Duration = Duration::from_secs(4);
const RECHECK: Duration = Duration::from_secs(6 * 60 * 60);

enum Phase {
    None,
    Downloading { version: String },
    Ready { update: Update, bytes: Vec<u8> },
    Installing { version: String },
    Failed { message: String },
}

struct State {
    phase: Phase,
    dismissed: bool,
    skipped: Option<String>,
}

pub struct Updates {
    app: AppHandle,
    state: Mutex<State>,
}

fn skip_file() -> std::path::PathBuf {
    keys_server::db::config_dir().join("update.json")
}

fn read_skipped() -> Option<String> {
    let text = std::fs::read_to_string(skip_file()).ok()?;
    serde_json::from_str::<Value>(&text).ok()?.get("skip")?.as_str().map(String::from)
}

impl Updates {
    pub fn new(app: AppHandle) -> Arc<Self> {
        Arc::new(Updates { app, state: Mutex::new(State { phase: Phase::None, dismissed: false, skipped: read_skipped() }) })
    }

    /// Checks soon after launch, then every few hours while nothing is waiting.
    pub fn start(self: &Arc<Self>) {
        let this = self.clone();
        tauri::async_runtime::spawn(async move {
            tokio::time::sleep(FIRST_CHECK).await;
            loop {
                let idle = matches!(this.state.lock().unwrap().phase, Phase::None | Phase::Failed { .. });
                if idle {
                    if let Err(e) = this.check().await {
                        eprintln!("Update check failed: {e}");
                        this.state.lock().unwrap().phase = Phase::Failed { message: e };
                    }
                }
                tokio::time::sleep(RECHECK).await;
            }
        });
    }

    async fn check(&self) -> Result<(), String> {
        // No public key in tauri.conf.json (a local build): updates are off.
        let pubkey = self.app.config().plugins.0.get("updater").and_then(|u| u.get("pubkey")).and_then(|k| k.as_str()).unwrap_or("");
        if pubkey.trim().is_empty() {
            return Err("updates aren’t set up in this build".into());
        }
        let updater = self.app.updater().map_err(|e| e.to_string())?;
        let Some(update) = updater.check().await.map_err(|e| e.to_string())? else {
            self.state.lock().unwrap().phase = Phase::None;
            return Ok(());
        };
        {
            let mut s = self.state.lock().unwrap();
            if s.skipped.as_deref() == Some(update.version.as_str()) {
                s.phase = Phase::None;
                return Ok(());
            }
            s.phase = Phase::Downloading { version: update.version.clone() };
        }
        // `download` verifies the signature before returning the bytes.
        let bytes = update.download(|_, _| {}, || {}).await.map_err(|e| e.to_string())?;
        let mut s = self.state.lock().unwrap();
        if s.skipped.as_deref() == Some(update.version.as_str()) {
            s.phase = Phase::None;
        } else {
            s.dismissed = false;
            s.phase = Phase::Ready { update, bytes };
        }
        Ok(())
    }

    /// Called as Keys quits: a downloaded update the person didn't skip goes in now.
    pub fn install_on_exit(&self) {
        let mut s = self.state.lock().unwrap();
        if let Phase::Ready { update, bytes } = std::mem::replace(&mut s.phase, Phase::None) {
            let version = update.version.clone();
            s.phase = Phase::Installing { version };
            if let Err(e) = update.install(&bytes) {
                eprintln!("Installing the update failed: {e}");
            }
        }
    }
}

impl keys_server::Updates for Updates {
    fn status(&self) -> Value {
        let s = self.state.lock().unwrap();
        let current = self.app.package_info().version.to_string();
        match &s.phase {
            Phase::None => json!({ "state": "none", "current": current }),
            Phase::Downloading { version } => json!({ "state": "downloading", "current": current, "version": version }),
            Phase::Ready { update, .. } => json!({
                "state": "ready", "current": current, "version": update.version,
                "notes": update.body, "dismissed": s.dismissed,
            }),
            Phase::Installing { version } => json!({ "state": "installing", "current": current, "version": version }),
            Phase::Failed { message } => json!({ "state": "error", "current": current, "error": message }),
        }
    }

    fn install(&self) -> Result<(), String> {
        let (update, bytes) = {
            let mut s = self.state.lock().unwrap();
            match std::mem::replace(&mut s.phase, Phase::None) {
                Phase::Ready { update, bytes } => {
                    s.phase = Phase::Installing { version: update.version.clone() };
                    (update, bytes)
                }
                other => {
                    s.phase = other;
                    return Err("there's no downloaded update".into());
                }
            }
        };
        // Replacing the app bundle takes a moment: off the request, then restart into the new version.
        let app = self.app.clone();
        let version = update.version.clone();
        std::thread::spawn(move || match update.install(&bytes) {
            Ok(()) => app.restart(),
            Err(e) => {
                eprintln!("Installing Keys {version} failed: {e}");
                if let Some(this) = app.try_state::<Arc<Updates>>() {
                    this.state.lock().unwrap().phase = Phase::Failed { message: e.to_string() };
                }
            }
        });
        Ok(())
    }

    fn skip(&self) {
        let mut s = self.state.lock().unwrap();
        let version = match &s.phase {
            Phase::Ready { update, .. } => Some(update.version.clone()),
            Phase::Downloading { version } => Some(version.clone()),
            _ => None,
        };
        if let Some(v) = version {
            let _ = std::fs::create_dir_all(keys_server::db::config_dir());
            let _ = std::fs::write(skip_file(), json!({ "skip": v }).to_string());
            s.skipped = Some(v);
            s.phase = Phase::None;
        }
    }

    fn later(&self) {
        self.state.lock().unwrap().dismissed = true;
    }

    fn check(&self) -> std::pin::Pin<Box<dyn std::future::Future<Output = Value> + Send>> {
        let app = self.app.clone();
        Box::pin(async move {
            let Some(this) = app.try_state::<Arc<Updates>>().map(|s| s.inner().clone()) else { return json!({ "state": "none" }) };
            // Asking by hand brings a skipped version back.
            let busy = {
                let mut s = this.state.lock().unwrap();
                s.skipped = None;
                s.dismissed = false;
                let _ = std::fs::remove_file(skip_file());
                matches!(s.phase, Phase::Downloading { .. } | Phase::Ready { .. } | Phase::Installing { .. })
            };
            if !busy {
                if let Err(e) = this.check().await {
                    this.state.lock().unwrap().phase = Phase::Failed { message: e };
                }
            }
            keys_server::Updates::status(this.as_ref())
        })
    }
}

use tauri::Manager;
