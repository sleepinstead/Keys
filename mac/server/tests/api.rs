//! End-to-end tests of the Rust server through its HTTP API, including a vault the
//! Node server (web/) created: tests/fixtures/web-vault.sqlite (see make-fixture.sh).

use axum::body::Body;
use axum::http::Request;
use base64::Engine;
use http_body_util::BodyExt;
use keys_server::{App, Options};
use serde_json::{json, Value};
use std::sync::{Arc, Once};
use tower::ServiceExt;

const WEB_PASSWORD: &str = "correct horse battery staple 42";
const PORT: u16 = 5180;

/// Every test runs with HOME in a scratch folder, never the real vault.
fn scratch_home() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        let dir = tempfile::tempdir().unwrap().keep();
        std::env::set_var("HOME", &dir);
    });
}

fn memory_app() -> Arc<App> {
    scratch_home();
    App::new(Options { db_file: Some(":memory:".into()), port: PORT, assets: None, presence: false, updates: None })
}

/// A copy of the web-created vault, in its own folder.
fn web_vault_app() -> (Arc<App>, std::path::PathBuf) {
    scratch_home();
    let dir = tempfile::tempdir().unwrap().keep();
    let file = dir.join("Keys.sqlite");
    std::fs::copy(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/web-vault.sqlite"), &file).unwrap();
    let app = App::new(Options { db_file: Some(file.to_string_lossy().into()), port: PORT, assets: None, presence: false, updates: None });
    (app, file)
}

struct Call<'a> {
    method: &'a str,
    path: &'a str,
    body: Option<Value>,
    token: Option<&'a str>,
    headers: Vec<(&'a str, String)>,
}

async fn send(app: &Arc<App>, c: Call<'_>) -> (u16, Value, axum::http::HeaderMap) {
    let mut req = Request::builder().method(c.method).uri(c.path).header("host", format!("127.0.0.1:{PORT}"));
    if !c.path.starts_with("/api/extension") {
        req = req.header("x-keys-request", "1").header("origin", format!("http://127.0.0.1:{PORT}")).header("sec-fetch-site", "same-origin");
    }
    if let Some(t) = c.token {
        req = req.header("x-keys-session", t);
    }
    for (k, v) in &c.headers {
        req = req.header(*k, v);
    }
    let body = match c.body {
        Some(b) => {
            req = req.header("content-type", "application/json");
            Body::from(serde_json::to_vec(&b).unwrap())
        }
        None => Body::empty(),
    };
    let res = app.router().oneshot(req.body(body).unwrap()).await.unwrap();
    let status = res.status().as_u16();
    let headers = res.headers().clone();
    let bytes = res.into_body().collect().await.unwrap().to_bytes();
    let v = serde_json::from_slice(&bytes).unwrap_or(Value::Null);
    (status, v, headers)
}

async fn api(app: &Arc<App>, method: &str, path: &str, body: Option<Value>, token: Option<&str>) -> (u16, Value) {
    let (s, v, _) = send(app, Call { method, path: &format!("/api{path}"), body, token, headers: vec![] }).await;
    (s, v)
}

async fn unlock(app: &Arc<App>, password: &str) -> String {
    let (s, v) = api(app, "POST", "/unlock", Some(json!({ "password": password })), None).await;
    assert_eq!(s, 200, "{v}");
    v["sessionToken"].as_str().unwrap().to_string()
}

#[tokio::test]
async fn opens_and_edits_a_vault_the_web_app_created() {
    let (app, file) = web_vault_app();
    let (s, status) = api(&app, "GET", "/status", None, None).await;
    assert_eq!(s, 200);
    assert_eq!(status["initialized"], true);
    assert_eq!(status["credential"]["type"], "password");
    assert_eq!(status["appearance"], "dark");

    let (s, v) = api(&app, "POST", "/unlock", Some(json!({ "password": "wrong password here" })), None).await;
    assert_eq!((s, v["code"].as_str()), (401, Some("BAD_PASSWORD")));

    let token = unlock(&app, WEB_PASSWORD).await;
    let t = Some(token.as_str());

    let (_, settings) = api(&app, "GET", "/settings", None, t).await;
    assert_eq!(settings["autoLockMinutes"], 15);

    let (_, list) = api(&app, "GET", "/entries", None, t).await;
    let titles: Vec<&str> = list.as_array().unwrap().iter().map(|e| e["title"].as_str().unwrap()).collect();
    assert_eq!(titles.len(), 3, "{titles:?}");
    assert!(titles.contains(&"Ünïcödé note 🔑"));

    let (_, cats) = api(&app, "GET", "/categories", None, t).await;
    let work = cats.as_array().unwrap().iter().find(|c| c["name"] == "Work").unwrap().clone();
    assert_eq!(work["color"], "blue");
    assert_eq!(cats.as_array().unwrap().len(), 5);

    let github = list.as_array().unwrap().iter().find(|e| e["title"] == "GitHub").unwrap();
    let (_, entry) = api(&app, "GET", &format!("/entries/{}", github["id"].as_str().unwrap()), None, t).await;
    assert_eq!(entry["password"], "hunter2-web");
    assert_eq!(entry["categoryId"], work["id"]);
    assert_eq!(entry["favorite"], true);
    assert_eq!(entry["customFields"][0]["value"], "1234");

    let example = list.as_array().unwrap().iter().find(|e| e["title"] == "Example").unwrap();
    let (_, ex) = api(&app, "GET", &format!("/entries/{}", example["id"].as_str().unwrap()), None, t).await;
    assert_eq!(ex["password"], "second");
    assert_eq!(ex["history"][0]["password"], "first");

    let (_, trash) = api(&app, "GET", "/trash", None, t).await;
    assert_eq!(trash[0]["title"], "Old key");

    // Edit it: a saved revision mismatch is refused, the right one goes through.
    let id = github["id"].as_str().unwrap();
    let mut edit = entry.clone();
    edit["password"] = json!("changed-by-rust");
    edit["baseRevision"] = json!(1);
    let (s, v) = api(&app, "PUT", &format!("/entries/{id}"), Some(edit.clone()), t).await;
    assert_eq!((s, v["code"].as_str()), (409, Some("CHANGED")));
    edit["baseRevision"] = entry["revision"].clone();
    let (s, saved) = api(&app, "PUT", &format!("/entries/{id}"), Some(edit), t).await;
    assert_eq!(s, 200, "{saved}");
    assert_eq!(saved["history"][0]["password"], "hunter2-web");

    let (s, _) = api(&app, "POST", "/entries", Some(json!({ "type": "login", "title": "Made in Rust", "password": "pw", "url": "rust-lang.org" })), t).await;
    assert_eq!(s, 201);

    // A second app on the same file (a restart) reads the edits back.
    drop(app);
    let again = App::new(Options { db_file: Some(file.to_string_lossy().into()), port: PORT, assets: None, presence: false, updates: None });
    let token = unlock(&again, WEB_PASSWORD).await;
    let (_, after) = api(&again, "GET", &format!("/entries/{id}"), None, Some(&token)).await;
    assert_eq!(after["password"], "changed-by-rust");
    let (_, list) = api(&again, "GET", "/entries", None, Some(&token)).await;
    assert_eq!(list.as_array().unwrap().len(), 4);
}

/// A browser that hangs up while Keys checks its password used to leave Keys refusing every later
/// unlock until it was restarted.
#[tokio::test]
async fn a_dropped_unlock_does_not_block_the_next() {
    let (app, _) = web_vault_app();
    let body = Some(json!({ "password": WEB_PASSWORD }));
    let hung_up = tokio::time::timeout(std::time::Duration::from_millis(5), api(&app, "POST", "/unlock", body.clone(), None)).await;
    assert!(hung_up.is_err(), "the check takes longer than that");
    for _ in 0..200 {
        let (status, v) = api(&app, "POST", "/unlock", body.clone(), None).await;
        if status == 200 {
            return;
        }
        assert_eq!(status, 429, "{v}");
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    }
    panic!("Keys never unlocks again");
}

/// Editors on Windows put a byte-order mark in front of a file they save.
#[tokio::test]
async fn imports_a_backup_that_starts_with_a_byte_order_mark() {
    let (app, _) = web_vault_app();
    let token = unlock(&app, WEB_PASSWORD).await;
    let (_, file) = api(&app, "POST", "/export", Some(json!({ "format": "json", "masterPassword": WEB_PASSWORD })), Some(&token)).await;
    let content = format!("\u{feff}{}", file["content"].as_str().unwrap());
    let (status, v) = api(&app, "POST", "/import", Some(json!({ "content": content })), Some(&token)).await;
    assert_eq!(status, 200, "{v}");
}

#[tokio::test]
async fn change_password_rekeys_the_web_vault() {
    let (app, _) = web_vault_app();
    let token = unlock(&app, WEB_PASSWORD).await;
    let t = Some(token.as_str());
    let next = "a brand new passphrase for keys 9";
    let (s, v) = api(&app, "POST", "/account/change-password", Some(json!({ "current": WEB_PASSWORD, "next": next, "type": "password" })), t).await;
    assert_eq!(s, 200, "{v}");
    let (s, _) = api(&app, "GET", "/entries", None, t).await;
    assert_eq!(s, 200, "the session carries on with the new key");
    api(&app, "POST", "/lock", None, t).await;
    let (s, _) = api(&app, "POST", "/unlock", Some(json!({ "password": WEB_PASSWORD })), None).await;
    assert_eq!(s, 401);
    let token = unlock(&app, next).await;
    let (_, list) = api(&app, "GET", "/entries", None, Some(&token)).await;
    assert_eq!(list.as_array().unwrap().len(), 3);
}

#[tokio::test]
async fn setup_entries_categories_and_trash() {
    let app = memory_app();
    let (s, v) = api(&app, "POST", "/setup", Some(json!({ "password": "short", "type": "password" })), None).await;
    assert_eq!(s, 400, "{v}");
    let (s, v) = api(&app, "POST", "/setup", Some(json!({ "password": "plenty long passphrase here 7", "type": "password" })), None).await;
    assert_eq!(s, 200, "{v}");
    let token = v["sessionToken"].as_str().unwrap().to_string();
    let t = Some(token.as_str());
    assert_eq!(v["unlocked"], true);

    let (s, _) = api(&app, "GET", "/entries", None, None).await;
    assert_eq!(s, 401);

    let (s, e) = api(&app, "POST", "/entries", Some(json!({ "type": "login", "title": "  A  ", "password": "x" })), t).await;
    assert_eq!((s, e["title"].as_str()), (201, Some("A")));
    let id = e["id"].as_str().unwrap().to_string();
    let (s, _) = api(&app, "POST", "/entries", Some(json!({ "type": "bogus", "title": "A" })), t).await;
    assert_eq!(s, 400);

    let (s, c) = api(&app, "POST", "/categories", Some(json!({ "name": "Games" })), t).await;
    assert_eq!(s, 201);
    let (s, _) = api(&app, "POST", "/categories", Some(json!({ "name": "games" })), t).await;
    assert_eq!(s, 409);
    let (s, _) = api(&app, "POST", "/entries/update", Some(json!({ "ids": [id], "categoryId": c["id"], "favorite": true })), t).await;
    assert_eq!(s, 200);
    let (_, e2) = api(&app, "GET", &format!("/entries/{id}"), None, t).await;
    assert_eq!(e2["categoryId"], c["id"]);
    assert_eq!(e2["updatedAt"], e["updatedAt"], "filing isn't editing");
    api(&app, "DELETE", &format!("/categories/{}", c["id"].as_str().unwrap()), None, t).await;
    let (_, e3) = api(&app, "GET", &format!("/entries/{id}"), None, t).await;
    assert_eq!(e3["categoryId"], Value::Null);

    api(&app, "DELETE", &format!("/entries/{id}"), None, t).await;
    let (_, trash) = api(&app, "GET", "/trash", None, t).await;
    assert_eq!(trash.as_array().unwrap().len(), 1);
    let (s, _) = api(&app, "POST", "/trash/purge", Some(json!({ "all": true, "current": "nope nope nope" })), t).await;
    assert_eq!(s, 401);
    let (s, v) = api(&app, "POST", "/trash/purge", Some(json!({ "all": true, "current": "plenty long passphrase here 7" })), t).await;
    assert_eq!((s, v["purged"].as_i64()), (200, Some(1)));

    let (_, audit) = api(&app, "GET", "/audit", None, t).await;
    assert_eq!(audit["totals"]["logins"], 0);
}

#[tokio::test]
async fn export_and_import_round_trip() {
    let app = memory_app();
    let (_, v) = api(&app, "POST", "/setup", Some(json!({ "password": "plenty long passphrase here 7", "type": "password" })), None).await;
    let token = v["sessionToken"].as_str().unwrap().to_string();
    let t = Some(token.as_str());
    for (title, pw) in [("One", "=cmd()"), ("Two", "pw,with \"quotes\"")] {
        api(&app, "POST", "/entries", Some(json!({ "type": "login", "title": title, "password": pw, "username": "u" })), t).await;
    }
    let (s, file) = api(&app, "POST", "/export", Some(json!({ "format": "encrypted", "masterPassword": "plenty long passphrase here 7" })), t).await;
    assert_eq!(s, 200, "{file}");
    let (s, csv) = api(&app, "POST", "/export", Some(json!({ "format": "csv", "masterPassword": "plenty long passphrase here 7" })), t).await;
    assert_eq!(s, 200);
    assert!(csv["content"].as_str().unwrap().contains("'=cmd()"));

    let other = memory_app();
    let (_, v) = api(&other, "POST", "/setup", Some(json!({ "password": "another long passphrase 12", "type": "password" })), None).await;
    let t2 = v["sessionToken"].as_str().unwrap().to_string();
    let (s, v) = api(&other, "POST", "/import", Some(json!({ "content": file["content"] })), Some(&t2)).await;
    assert_eq!((s, v["code"].as_str()), (400, Some("NEEDS_PASSWORD")));
    let (s, v) = api(&other, "POST", "/import", Some(json!({ "content": file["content"], "password": "plenty long passphrase here 7" })), Some(&t2)).await;
    assert_eq!(s, 200, "{v}");
    assert_eq!(v["imported"], 2);
    let (s, v) = api(&other, "POST", "/import", Some(json!({ "content": csv["content"] })), Some(&t2)).await;
    assert_eq!((s, v["skipped"].as_i64()), (200, Some(2)), "{v}");
    let (_, list) = api(&other, "GET", "/entries", None, Some(&t2)).await;
    let one = list.as_array().unwrap().iter().find(|e| e["title"] == "One").unwrap();
    let (_, one) = api(&other, "GET", &format!("/entries/{}", one["id"].as_str().unwrap()), None, Some(&t2)).await;
    assert_eq!(one["password"], "=cmd()");
}

#[tokio::test]
async fn guards_refuse_foreign_requests() {
    let app = memory_app();
    let req = |host: &str, header: bool, origin: Option<&str>| {
        let mut r = Request::builder().uri("/api/status").header("host", host);
        if header {
            r = r.header("x-keys-request", "1");
        }
        if let Some(o) = origin {
            r = r.header("origin", o);
        }
        r.body(Body::empty()).unwrap()
    };
    let status = |r: Request<Body>| {
        let app = app.clone();
        async move { app.router().oneshot(r).await.unwrap().status().as_u16() }
    };
    assert_eq!(status(req("evil.example:5180", true, None)).await, 421);
    assert_eq!(status(req("127.0.0.1:5180", false, None)).await, 403);
    assert_eq!(status(req("127.0.0.1:5180", true, Some("http://127.0.0.1:9999"))).await, 403);
    assert_eq!(status(req("127.0.0.1:5180", true, None)).await, 200);
    let res = app.router().oneshot(req("localhost:5180", true, None)).await.unwrap();
    assert!(res.headers().get("content-security-policy").is_some());
}

fn sign(hash: &str, method: &str, url: &str, body: &[u8]) -> String {
    use hmac::{Hmac, Mac};
    let ts = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis();
    let nonce = uuid::Uuid::new_v4().simple().to_string();
    let body_hash = base64::engine::general_purpose::STANDARD.encode(<sha2::Sha256 as sha2::Digest>::digest(body));
    let mut mac = Hmac::<sha2::Sha256>::new_from_slice(hash.as_bytes()).unwrap();
    mac.update(format!("{method}\n{url}\n{ts}\n{nonce}\n{body_hash}").as_bytes());
    format!("{ts}.{nonce}.{}", base64::engine::general_purpose::STANDARD.encode(mac.finalize().into_bytes()))
}

#[tokio::test]
async fn browser_extension_pairs_and_fills() {
    let app = memory_app();
    let (_, v) = api(&app, "POST", "/setup", Some(json!({ "password": "plenty long passphrase here 7", "type": "password" })), None).await;
    let token = v["sessionToken"].as_str().unwrap().to_string();
    api(&app, "POST", "/entries", Some(json!({ "type": "login", "title": "GH", "username": "me", "password": "s3cret", "url": "github.com" })), Some(&token)).await;

    let ext = "chrome-extension://abcdefghijklmnopabcdefghijklmnop";
    let ext_headers = || vec![("x-keys-extension", "1".to_string()), ("origin", ext.to_string())];
    let (s, pair, _) = send(&app, Call { method: "POST", path: "/api/extension/pair", body: Some(json!({ "name": "Chrome" })), token: None, headers: ext_headers() }).await;
    assert_eq!(s, 200, "{pair}");
    let (s, _) = api(&app, "POST", "/browsers/approve", Some(json!({ "code": pair["code"] })), Some(&token)).await;
    assert_eq!(s, 200);
    let path = format!("/api/extension/pair/{}", pair["requestId"].as_str().unwrap());
    let (_, got, _) = send(&app, Call { method: "GET", path: &path, body: None, token: None, headers: ext_headers() }).await;
    assert_eq!(got["status"], "approved");
    let hash = base64::engine::general_purpose::STANDARD.encode(<sha2::Sha256 as sha2::Digest>::digest(got["token"].as_str().unwrap().as_bytes()));

    let url = "/api/extension/logins?url=https%3A%2F%2Fgithub.com%2Flogin";
    let mut h = ext_headers();
    h.push(("x-keys-extension-auth", sign(&hash, "GET", url, b"")));
    let (s, logins, headers) = send(&app, Call { method: "GET", path: url, body: None, token: None, headers: h }).await;
    assert_eq!(s, 200, "{logins}");
    assert!(headers.get("x-keys-proof").is_some());
    let id = logins["logins"][0]["id"].as_str().unwrap().to_string();

    let body = json!({ "id": id, "url": "https://github.com/login" });
    let raw = serde_json::to_vec(&body).unwrap();
    let mut h = ext_headers();
    h.push(("x-keys-extension-auth", sign(&hash, "POST", "/api/extension/fill", &raw)));
    let (s, fill, _) = send(&app, Call { method: "POST", path: "/api/extension/fill", body: Some(body.clone()), token: None, headers: h }).await;
    assert_eq!((s, fill["password"].as_str()), (200, Some("s3cret")));

    let mut h = ext_headers();
    h.push(("x-keys-extension-auth", sign(&hash, "POST", "/api/extension/fill", b"tampered")));
    let (s, v, _) = send(&app, Call { method: "POST", path: "/api/extension/fill", body: Some(body), token: None, headers: h }).await;
    assert_eq!((s, v["code"].as_str()), (401, Some("NOT_PAIRED")));
}

#[test]
fn site_matching_follows_the_node_rules() {
    use keys_server::app::matches_site;
    assert!(matches_site("github.com", "https://github.com/login"));
    assert!(matches_site("example.com", "https://accounts.example.com/"));
    assert!(!matches_site("example.com", "http://example.com/"));
    assert!(matches_site("http://example.com", "http://example.com/"));
    assert!(!matches_site("example.com:8443", "https://example.com/"));
    assert!(!matches_site("accounts.example.com", "https://example.com/"));
}
