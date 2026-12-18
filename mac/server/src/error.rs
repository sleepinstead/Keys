//! Errors carry an HTTP status, a message the UI shows, and an optional `code` the client keys off.

use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use serde_json::json;

#[derive(Debug, Clone)]
pub struct HttpError {
    pub status: u16,
    pub message: String,
    pub code: Option<&'static str>,
}

impl HttpError {
    pub fn new(status: u16, message: impl Into<String>) -> Self {
        Self { status, message: message.into(), code: None }
    }
    pub fn coded(status: u16, message: impl Into<String>, code: &'static str) -> Self {
        Self { status, message: message.into(), code: Some(code) }
    }
    pub fn locked() -> Self {
        Self::coded(401, "Locked. Unlock to continue", "LOCKED")
    }
    pub fn internal() -> Self {
        Self::new(500, "Internal error")
    }
}

impl std::fmt::Display for HttpError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}
impl std::error::Error for HttpError {}

impl IntoResponse for HttpError {
    fn into_response(self) -> Response {
        let status = StatusCode::from_u16(self.status).unwrap_or(StatusCode::INTERNAL_SERVER_ERROR);
        let body = match self.code {
            Some(code) => json!({ "error": self.message, "code": code }),
            None => json!({ "error": self.message }),
        };
        let mut res = (status, axum::Json(body)).into_response();
        res.headers_mut().insert("cache-control", "no-store".parse().unwrap());
        res
    }
}

/// SQLite failures, mapped the way the Node server maps them (app.ts).
impl From<rusqlite::Error> for HttpError {
    fn from(err: rusqlite::Error) -> Self {
        if let rusqlite::Error::SqliteFailure(e, _) = &err {
            let primary = e.extended_code & 0xff;
            match primary {
                8 => return Self::coded(409, "Your database just changed on another device. Try that again.", "DB_CHANGED"),
                5 | 6 => return Self::coded(503, "The database is busy (another program is using it). Try again in a moment.", "BUSY"),
                13 | 10 => {
                    return Self::coded(
                        507,
                        "Keys couldn’t write to the database (the disk may be full or offline). Nothing was changed.",
                        "WRITE_FAILED",
                    )
                }
                _ => {}
            }
        }
        eprintln!("Unexpected database error");
        Self::internal()
    }
}

impl From<crate::crypto::DecryptionError> for HttpError {
    fn from(_: crate::crypto::DecryptionError) -> Self {
        eprintln!("Unexpected error: decryption failed");
        Self::internal()
    }
}

impl From<crate::crypto::KeyWiped> for HttpError {
    fn from(_: crate::crypto::KeyWiped) -> Self {
        Self::locked()
    }
}

pub type Result<T, E = HttpError> = std::result::Result<T, E>;
