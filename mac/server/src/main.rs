//! Headless server: `keys-server [--static <dir>]`, port from KEYS_PORT (default 5174).
//! The desktop app embeds the same server; this binary is for testing it on its own.

use std::sync::Arc;

#[tokio::main]
async fn main() {
    let port: u16 = match std::env::var("KEYS_PORT").ok().map(|p| p.parse::<u16>()) {
        None => 5174,
        Some(Ok(p)) if p > 0 => p,
        _ => {
            eprintln!("KEYS_PORT must be a port number from 1 to 65535");
            std::process::exit(1);
        }
    };
    let args: Vec<String> = std::env::args().collect();
    let dir = args.iter().position(|a| a == "--static").and_then(|i| args.get(i + 1)).map(std::path::PathBuf::from);
    let assets: Option<keys_server::Assets> = dir.map(|dir| {
        Arc::new(move |p: &str| std::fs::read(dir.join(p)).ok().map(std::borrow::Cow::Owned)) as keys_server::Assets
    });
    let app = keys_server::App::new(keys_server::Options { db_file: None, port, assets, presence: true, updates: None });
    let shutdown_app = app.clone();
    println!("Keys: http://127.0.0.1:{port}");
    let result = keys_server::serve(app, port, async {
        let _ = tokio::signal::ctrl_c().await;
    })
    .await;
    shutdown_app.shutdown();
    if let Err(e) = result {
        if e.kind() == std::io::ErrorKind::AddrInUse {
            eprintln!("Port {port} is already in use. Stop the other program, or set KEYS_PORT to another port.");
        } else {
            eprintln!("Keys couldn’t start: {e}");
        }
        std::process::exit(1);
    }
}
