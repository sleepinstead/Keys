//! Keys for Mac. The Rust vault server (../server, the same HTTP API as web/server) runs inside
//! the app on 127.0.0.1:5174 and the window shows the web UI from it, so the React app and the
//! Chrome extension talk to it exactly as they talk to the Node server.

mod updates;

use rust_embed::RustEmbed;
use std::sync::Arc;
use tauri::{Manager, RunEvent, WebviewUrl, WebviewWindowBuilder};

#[derive(RustEmbed)]
#[folder = "../../web/dist"]
struct Ui;

fn alert(message: &str) {
    let script = format!("display alert \"Keys can’t start\" message \"{}\" as critical", message.replace('"', "'"));
    let _ = std::process::Command::new("osascript").args(["-e", &script]).status();
}

fn main() {
    let port: u16 = std::env::var("KEYS_PORT").ok().and_then(|p| p.parse().ok()).filter(|p| *p > 0).unwrap_or(5174);
    if Ui::get("index.html").is_none() {
        alert("This build has no interface. Build web/ first (npm run build in mac/).");
        std::process::exit(1);
    }

    // Bound before anything else: never 0.0.0.0, never "localhost".
    // After an update the old process may still hold the port for a moment: wait up to 5 s.
    let mut bound = std::net::TcpListener::bind(("127.0.0.1", port));
    for _ in 0..50 {
        match &bound {
            Err(e) if e.kind() == std::io::ErrorKind::AddrInUse => {
                std::thread::sleep(std::time::Duration::from_millis(100));
                bound = std::net::TcpListener::bind(("127.0.0.1", port));
            }
            _ => break,
        }
    }
    let listener = match bound {
        Ok(l) => l,
        Err(e) if e.kind() == std::io::ErrorKind::AddrInUse => {
            alert(&format!("Port {port} is already in use, probably by Keys in the browser (npm start in web/). Stop it, then open Keys again."));
            std::process::exit(1);
        }
        Err(e) => {
            alert(&format!("Keys couldn’t start its server: {e}"));
            std::process::exit(1);
        }
    };
    listener.set_nonblocking(true).expect("nonblocking listener");

    let assets: keys_server::Assets = Arc::new(|path: &str| Ui::get(path).map(|f| f.data));
    let (stop_tx, stop_rx) = tokio::sync::oneshot::channel::<()>();
    let server_slot: Arc<std::sync::OnceLock<Arc<keys_server::App>>> = Arc::default();

    let url: url::Url = format!("http://127.0.0.1:{port}/").parse().unwrap();
    let slot = server_slot.clone();
    let app = tauri::Builder::default()
        .plugin(tauri_plugin_updater::Builder::new().build())
        .setup(move |app| {
            let updates = updates::Updates::new(app.handle().clone());
            app.manage(updates.clone());
            let server = keys_server::App::new(keys_server::Options {
                db_file: None,
                port,
                assets: Some(assets.clone()),
                presence: true,
                updates: Some(updates.clone() as Arc<dyn keys_server::Updates>),
            });
            let _ = slot.set(server.clone());
            tauri::async_runtime::spawn(async move {
                let listener = tokio::net::TcpListener::from_std(listener).expect("listener");
                if let Err(e) = keys_server::serve_listener(server, listener, async {
                    let _ = stop_rx.await;
                })
                .await
                {
                    eprintln!("Keys server stopped: {e}");
                }
            });
            updates.start();
            WebviewWindowBuilder::new(app, "main", WebviewUrl::External(url.clone()))
                .title("Keys")
                .inner_size(1180.0, 780.0)
                .min_inner_size(760.0, 520.0)
                .build()?;
            Ok(())
        })
        .build(tauri::generate_context!())
        .expect("Keys window");

    let mut stop = Some(stop_tx);
    app.run(move |handle, event| match event {
        // Closing the window quits, as a single-window utility should; the key is wiped on exit.
        RunEvent::WindowEvent { event: tauri::WindowEvent::Destroyed, .. } => {
            if handle.webview_windows().is_empty() {
                handle.exit(0);
            }
        }
        RunEvent::Exit => {
            if let Some(server) = server_slot.get() {
                server.shutdown();
            }
            if let Some(updates) = handle.try_state::<Arc<updates::Updates>>() {
                updates.install_on_exit();
            }
            if let Some(tx) = stop.take() {
                let _ = tx.send(());
            }
        }
        _ => {}
    });
}
