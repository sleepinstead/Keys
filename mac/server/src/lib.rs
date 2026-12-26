//! Keys' vault and HTTP API in Rust: a port of web/server that reads and writes the same
//! database files, so the web app, this desktop app and the browser extension share one vault.

pub mod app;
pub mod audit;
pub mod auto_unlock;
pub mod backups;
pub mod crypto;
pub mod db;
pub mod details;
pub mod error;
pub mod favicon;
pub mod import_export;
pub mod importers;
pub mod passkeys;
pub mod pin;
pub mod session;
pub mod sharing;
pub mod storage;
pub mod totp;
pub mod strength;
pub mod types;
pub mod util;
pub mod validate;
pub mod vault;

pub use app::{App, Assets, Options, Updates};

/// Binds 127.0.0.1:`port` (never another interface) and serves until `shutdown` resolves.
pub async fn serve(app: std::sync::Arc<App>, port: u16, shutdown: impl std::future::Future<Output = ()> + Send + 'static) -> std::io::Result<()> {
    let listener = tokio::net::TcpListener::bind(("127.0.0.1", port)).await?;
    serve_listener(app, listener, shutdown).await
}

/// Serves on a listener the caller already bound (to 127.0.0.1).
pub async fn serve_listener(
    app: std::sync::Arc<App>,
    listener: tokio::net::TcpListener,
    shutdown: impl std::future::Future<Output = ()> + Send + 'static,
) -> std::io::Result<()> {
    app.spawn_timers();
    axum::serve(listener, app.router()).with_graceful_shutdown(shutdown).await
}
