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
    // Up to a minute: the first check is slow while other tests derive keys too.
    for _ in 0..1200 {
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
async fn exporting_a_pin_vault_asks_for_the_pin() {
    let app = memory_app();
    let (_, v) = api(&app, "POST", "/setup", Some(json!({ "password": "4829", "type": "pin" })), None).await;
    let t = v["sessionToken"].as_str();
    api(&app, "POST", "/entries", Some(json!({ "type": "note", "title": "One", "notes": "x" })), t).await;
    for (typed, code, message) in [(Value::Null, 400, "Enter your PIN to export"), (json!("4820"), 401, "Incorrect PIN")] {
        let (s, v) = api(&app, "POST", "/export", Some(json!({ "format": "json", "masterPassword": typed })), t).await;
        assert_eq!((s, v["error"].as_str()), (code, Some(message)));
    }
    let (s, v) = api(&app, "POST", "/export", Some(json!({ "format": "json", "masterPassword": "4829" })), t).await;
    assert_eq!(s, 200, "{v}");
}

/// Removing a copy must never lose a two-factor key, a website, a passkey or a file only it has.
#[tokio::test]
async fn copies_with_something_of_their_own_are_kept() {
    let app = memory_app();
    let (_, v) = api(&app, "POST", "/setup", Some(json!({ "password": "plenty long passphrase here 7", "type": "password" })), None).await;
    let t = v["sessionToken"].as_str();
    let login = json!({ "type": "login", "title": "GitHub", "username": "me", "password": "Correct-Horse-1", "url": "https://github.com" });
    let mut ids = vec![];
    for (key, value) in [("notes", json!("")), ("totp", json!("JBSWY3DPEHPK3PXP")), ("urls", json!(["https://gist.github.com"])), ("title", json!("With a file")), ("title", json!("Newest"))] {
        let mut one = login.clone();
        one[key] = value;
        let (s, v) = api(&app, "POST", "/entries", Some(one), t).await;
        assert_eq!(s, 201, "{v}");
        ids.push(v["id"].as_str().unwrap().to_string());
        if v["title"] == "With a file" {
            api(&app, "POST", &format!("/entries/{}/files", ids[3]), Some(json!({ "name": "key.txt", "data": "aGk=" })), t).await;
        }
        tokio::time::sleep(std::time::Duration::from_millis(3)).await;
    }
    let (_, report) = api(&app, "GET", "/audit", None, t).await;
    let extra = |id: &str| report["duplicateGroups"][0]["items"].as_array().unwrap().iter().find(|i| i["id"] == id).unwrap()["extra"].as_bool().unwrap();
    assert_eq!(ids.iter().map(|id| extra(id)).collect::<Vec<_>>(), [false, true, true, true, false]);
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

// ===================================================================== features (web/test/features.test.ts)

fn fixture(name: &str) -> String {
    let file = format!("{}/../../web/test/fixtures/{name}", env!("CARGO_MANIFEST_DIR"));
    base64::engine::general_purpose::STANDARD.encode(std::fs::read(file).unwrap())
}

async fn new_vault(app: &Arc<App>) -> String {
    let (s, v) = api(app, "POST", "/setup", Some(json!({ "password": WEB_PASSWORD })), None).await;
    assert_eq!(s, 200, "{v}");
    v["sessionToken"].as_str().unwrap().to_string()
}

async fn all_entries(app: &Arc<App>, t: Option<&str>) -> std::collections::HashMap<String, Value> {
    let (_, list) = api(app, "GET", "/entries", None, t).await;
    let mut out = std::collections::HashMap::new();
    for e in list.as_array().unwrap() {
        let (_, full) = api(app, "GET", &format!("/entries/{}", e["id"].as_str().unwrap()), None, t).await;
        out.insert(full["title"].as_str().unwrap().to_string(), full);
    }
    out
}

#[test]
fn two_factor_codes_match_the_standard() {
    use keys_server::totp::{code_for, parse};
    let secret = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ";
    let link = format!("otpauth://totp/x?secret={secret}&digits=8");
    assert_eq!(code_for(&link, 59_000).unwrap(), "94287082");
    assert_eq!(code_for(&link, 1_111_111_109_000).unwrap(), "07081804");
    assert_eq!(code_for(&link, 20_000_000_000_000).unwrap(), "65353130");
    let long = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZA";
    assert_eq!(code_for(&format!("otpauth://totp/x?secret={long}&digits=8&algorithm=SHA256"), 59_000).unwrap(), "46119246");
    assert_eq!(code_for("gezd gnbv-gy3t qojq gezd gnbv gy3t qojq", 59_000).unwrap(), "287082");
    assert_eq!(code_for("steam://JBSWY3DPEHPK3PXP", 59_000).unwrap().len(), 5);
    for bad in ["", "short", "otpauth://hotp/x?secret=JBSWY3DPEHPK3PXP", "otpauth://totp/x?secret=JBSWY3DPEHPK3PXP&digits=99", "not a key!", "ünïcödé"] {
        assert!(parse(bad).is_none(), "{bad}");
    }
}

#[test]
fn a_shared_address_never_covers_the_people_under_it() {
    use keys_server::app::matches_site;
    assert!(matches_site("github.io", "https://github.io/"));
    assert!(!matches_site("github.io", "https://someone.github.io/"));
    assert!(!matches_site("co.uk", "https://bank.co.uk/"));
    assert!(matches_site("me.github.io", "https://blog.me.github.io/"));
}

#[tokio::test]
async fn cards_files_and_a_kit_through_the_api() {
    let app = memory_app();
    let token = new_vault(&app).await;
    let t = Some(token.as_str());
    let (s, card) = api(&app, "POST", "/entries", Some(json!({ "type": "card", "title": "Visa", "details": { "number": "4111 1111 1111 1111", "bogus": "x", "pin": "9876" } })), t).await;
    assert_eq!((s, &card["details"]), (201, &json!({ "number": "4111 1111 1111 1111", "pin": "9876" })));
    let (s, login) = api(&app, "POST", "/entries", Some(json!({ "type": "login", "title": "Site", "password": "pw", "url": "a.example", "urls": ["b.example", ""], "totp": "JBSWY3DPEHPK3PXP" })), t).await;
    assert_eq!((s, &login["urls"]), (201, &json!(["b.example"])));
    let (s, bad) = api(&app, "POST", "/entries", Some(json!({ "type": "login", "title": "Site", "totp": "nope!" })), t).await;
    assert_eq!((s, bad["code"].as_str()), (400, Some("BAD_TOTP")));
    let (_, list) = api(&app, "GET", "/entries", None, t).await;
    let row = |title: &str| list.as_array().unwrap().iter().find(|e| e["title"] == title).unwrap().clone();
    assert_eq!(row("Visa")["username"], "Visa •••• 1111");
    assert_eq!(row("Site")["hasTotp"], true);

    let id = login["id"].as_str().unwrap();
    let data = base64::engine::general_purpose::STANDARD.encode("a private file");
    let (s, e) = api(&app, "POST", &format!("/entries/{id}/files"), Some(json!({ "name": "../../etc/pass\u{0}wd", "data": data })), t).await;
    assert_eq!((s, e["attachments"][0]["name"].as_str()), (201, Some("passwd")));
    let file = e["attachments"][0]["id"].as_str().unwrap().to_string();

    // A backup file carries the attached file.
    let (_, backup) = api(&app, "POST", "/export", Some(json!({ "format": "json", "masterPassword": WEB_PASSWORD })), t).await;
    let other = memory_app();
    let ot = new_vault(&other).await;
    let (s, r) = api(&other, "POST", "/import", Some(json!({ "content": backup["content"] })), Some(&ot)).await;
    assert_eq!((s, r["imported"].as_i64()), (200, Some(2)), "{r}");
    let copy = &all_entries(&other, Some(&ot)).await["Site"];
    let (_, f) = api(&other, "GET", &format!("/entries/{id}/files/{}", copy["attachments"][0]["id"].as_str().unwrap()), None, Some(&ot)).await;
    assert_eq!(f["data"], data);

    let (s, _) = api(&app, "POST", "/recovery-kit", Some(json!({ "current": "wrong" })), t).await;
    assert_eq!(s, 401);
    let (_, kit) = api(&app, "POST", "/recovery-kit", Some(json!({ "current": WEB_PASSWORD })), t).await;
    let recovery = kit["recoveryKey"].as_str().unwrap().to_lowercase().replace('-', " ");
    let (_, status) = api(&app, "GET", "/status", None, None).await;
    assert_eq!(status["recoveryKit"], true);
    let next = "brand-new-secret-42-fox";
    let (s, _) = api(&app, "POST", "/unlock/recovery", Some(json!({ "recoveryKey": "AAAA", "next": next })), None).await;
    assert_eq!(s, 401);
    let (s, v) = api(&app, "POST", "/unlock/recovery", Some(json!({ "recoveryKey": recovery, "next": next })), None).await;
    assert_eq!((s, v["recoveryKit"].as_bool()), (200, Some(false)), "{v}");
    let t = v["sessionToken"].as_str();
    let (_, f) = api(&app, "GET", &format!("/entries/{id}/files/{file}"), None, t).await;
    assert_eq!(f["data"], data, "files follow the new key");
    let (s, _) = api(&app, "POST", "/unlock/recovery", Some(json!({ "recoveryKey": recovery, "next": WEB_PASSWORD })), None).await;
    assert_eq!(s, 409, "a kit works once");
    let (s, e) = api(&app, "DELETE", &format!("/entries/{id}/files/{file}"), None, t).await;
    assert_eq!((s, e["attachments"].as_array().unwrap().len()), (200, 0));
}

#[tokio::test]
async fn backups_go_back_and_replace_a_damaged_file() {
    scratch_home();
    let dir = tempfile::tempdir().unwrap().keep();
    let file = dir.join("Mine.sqlite");
    let make = || App::new(Options { db_file: Some(file.to_string_lossy().into()), port: PORT, assets: None, presence: false, updates: None });
    let app = make();
    let token = new_vault(&app).await;
    let t = Some(token.as_str());
    let (_, login) = api(&app, "POST", "/entries", Some(json!({ "type": "login", "title": "Before", "password": "pw" })), t).await;
    let (s, made) = api(&app, "POST", "/backups", None, t).await;
    assert_eq!(s, 200, "{made}");
    let name = made[0]["name"].clone();
    api(&app, "PUT", &format!("/entries/{}", login["id"].as_str().unwrap()), Some(json!({ "type": "login", "title": "After", "password": "pw" })), t).await;
    let (s, _) = api(&app, "POST", "/backups/restore", Some(json!({ "name": "../Mine.sqlite", "current": WEB_PASSWORD })), t).await;
    assert_eq!(s, 400);
    let (s, v) = api(&app, "POST", "/backups/restore", Some(json!({ "name": name, "current": WEB_PASSWORD })), t).await;
    assert_eq!((s, v["unlocked"].as_bool()), (200, Some(false)), "{v}");
    let token = unlock(&app, WEB_PASSWORD).await;
    let entries = all_entries(&app, Some(&token)).await;
    assert!(entries.contains_key("Before") && entries.len() == 1);

    drop(app);
    std::fs::write(&file, "damaged").unwrap();
    let app = make();
    let (_, v) = api(&app, "GET", "/status", None, None).await;
    assert_eq!(v["storage"]["available"], false, "{v}");
    let (s, v) = api(&app, "POST", "/backups/restore", Some(json!({ "name": name })), None).await;
    assert_eq!((s, v["initialized"].as_bool()), (200, Some(true)), "{v}");
    unlock(&app, WEB_PASSWORD).await;
    assert!(std::fs::read_dir(&dir).unwrap().flatten().any(|f| f.file_name().to_string_lossy().ends_with(".damaged")));
}

#[tokio::test]
async fn imports_other_apps_files() {
    for name in ["keepass3.kdbx", "keepass4.kdbx"] {
        let app = memory_app();
        let token = new_vault(&app).await;
        let t = Some(token.as_str());
        let (_, v) = api(&app, "POST", "/import", Some(json!({ "data": fixture(name) })), t).await;
        assert_eq!(v["code"], "NEEDS_PASSWORD");
        let (_, v) = api(&app, "POST", "/import", Some(json!({ "data": fixture(name), "password": "wrong" })), t).await;
        assert_eq!(v["code"], "BAD_PASSWORD", "{name} {v}");
        let (s, v) = api(&app, "POST", "/import", Some(json!({ "data": fixture(name), "password": "fixture-password" })), t).await;
        assert_eq!((s, v["source"].as_str(), v["imported"].as_i64()), (200, Some("KeePass"), Some(1)), "{v}");
        let e = &all_entries(&app, t).await["Router"];
        assert_eq!(json!([e["username"], e["password"], e["url"], e["urls"], e["notes"]]), json!(["admin", "n€w-pass", "https://router.example", ["https://router2.example"], "Line one\nLine <two> & três"]));
        assert!(e["totp"].as_str().unwrap().starts_with("otpauth://"));
        let fields: Vec<Value> = e["customFields"].as_array().unwrap().iter().map(|f| json!([f["label"], f["value"], f["hidden"]])).collect();
        assert_eq!(json!(fields), json!([["Room", "Attic", false], ["Serial", "SN-1", true]]));
        assert_eq!(e["history"][0]["password"], "old-pass");
        assert_eq!(e["attachments"][0]["size"], 10);
    }

    let app = memory_app();
    let token = new_vault(&app).await;
    let t = Some(token.as_str());
    let (s, v) = api(&app, "POST", "/import", Some(json!({ "data": fixture("onepassword.1pux") })), t).await;
    assert_eq!((s, v["imported"].as_i64(), v["unsupported"].as_i64()), (200, Some(4), Some(1)), "{v}");
    let by = all_entries(&app, t).await;
    assert_eq!(json!([by["Shop"]["username"], by["Shop"]["password"], by["Shop"]["urls"], by["Shop"]["favorite"]]), json!(["ana", "pw-1", ["https://pay.shop.example"], true]));
    assert_eq!(by["Visa"]["details"], json!({ "holder": "Ana Lima", "number": "4111111111111111", "expiry": "11/28", "cvv": "123", "pin": "9876" }));
    assert_eq!(by["Me"]["details"], json!({ "firstName": "Ana", "email": "ana@example.com", "address": "Rua 1", "city": "Lisboa", "postcode": "1000", "country": "pt" }));
    assert_eq!(by["Paper"]["attachments"][0]["name"], "scan.txt");

    let card = "NoteType:Credit Card\nName on Card:Ana Lima\nType:Visa\nNumber:4111111111111111\nExpiration Date:December,2028\nNotes:first\nsecond";
    let address = "NoteType:Address\nFirst Name:Ana\nBirthday:January,2,1990\nPhone:{\"\"num\"\":\"\"912345678\"\"}\nNotes:";
    let csv = format!("url,username,password,totp,extra,name,grouping,fav\nhttps://a.example,ana,pw,JBSWY3DPEHPK3PXP,hi,A,Work,1\nhttp://sn,,,,\"{card}\",My card,,0\nhttp://sn,,,,\"{address}\",Person,,0\n");
    let (_, v) = api(&app, "POST", "/import", Some(json!({ "content": csv })), t).await;
    assert_eq!(v["imported"], 3, "{v}");
    let by = all_entries(&app, t).await;
    assert_eq!(by["My card"]["details"], json!({ "holder": "Ana Lima", "number": "4111111111111111", "expiry": "12/28" }));
    assert_eq!(by["My card"]["notes"], "first\nsecond");
    assert_eq!(by["Person"]["details"], json!({ "firstName": "Ana", "phone": "912345678", "birthday": "1990-01-02" }));

    // Everything again from Keys' own CSV.
    let (_, out) = api(&app, "POST", "/export", Some(json!({ "format": "csv", "masterPassword": WEB_PASSWORD })), t).await;
    let other = memory_app();
    let ot = new_vault(&other).await;
    let (_, v) = api(&other, "POST", "/import", Some(json!({ "content": out["content"] })), Some(&ot)).await;
    assert_eq!(v["imported"], 7, "{v}");
    let back = all_entries(&other, Some(&ot)).await;
    assert_eq!(back["Visa"]["details"], by["Visa"]["details"]);
    assert_eq!(back["Shop"]["urls"], by["Shop"]["urls"]);

    // An item with something too long in it is named, not counted as already there.
    let app = memory_app();
    let token = new_vault(&app).await;
    let long = format!("name,url,username,password\nLong,https://a.example/{},ana,pw\nFine,https://b.example,ana,pw\nFine,https://b.example,ana,pw\n", "x".repeat(2100));
    let (_, v) = api(&app, "POST", "/import", Some(json!({ "content": long })), Some(&token)).await;
    assert_eq!(json!([v["imported"], v["skipped"], v["rejected"]]), json!([1, 1, ["Long"]]), "{v}");
}

#[test]
fn passkeys_verify_and_stay_on_their_site() {
    use keys_server::passkeys::{create, origin_for, sign};
    use p256::ecdsa::{signature::Verifier, Signature, VerifyingKey};
    use p256::pkcs8::DecodePublicKey;
    use sha2::{Digest, Sha256};
    let origin = origin_for("https://accounts.shop.example/login", "shop.example").unwrap();
    assert_eq!(origin, "https://accounts.shop.example");
    for (url, rp) in [("https://shop.example.evil.test/", "shop.example"), ("http://shop.example/", "shop.example"), ("https://a.github.io/", "github.io"), ("https://a.com/", "com"), ("https://notshop.example/", "shop.example")] {
        assert!(origin_for(url, rp).is_err(), "{url} {rp}");
    }
    let dec = |v: &Value| base64::engine::general_purpose::URL_SAFE_NO_PAD.decode(v.as_str().unwrap()).unwrap();
    let (key, made) = create("shop.example", "dQ".into(), "ana".into(), "Ana".into(), "Y2hhbGxlbmdl", &origin).unwrap();
    let public = VerifyingKey::from_public_key_der(&dec(&made["publicKey"])).unwrap();
    let auth = dec(&made["authenticatorData"]);
    assert_eq!(auth.len(), 32 + 5 + 16 + 2 + 16 + 77);
    assert!(dec(&made["attestationObject"]).ends_with(&auth));
    let signed = sign(&key, "bmV4dA", &origin).unwrap();
    let message = [dec(&signed["authenticatorData"]), Sha256::digest(dec(&signed["clientDataJSON"])).to_vec()].concat();
    public.verify(&message, &Signature::from_der(&dec(&signed["signature"])).unwrap()).unwrap();
}

// ===================================================================== versions (web/test/versions.test.ts)

/// A database an unreleased build wrote (version 4) opens, and comes out as one that 0.0.2 opens too.
#[tokio::test]
async fn every_version_opens_the_database() {
    use keys_server::{crypto, vault};
    scratch_home();
    let file = tempfile::tempdir().unwrap().keep().join("Keys.sqlite");
    std::fs::copy(concat!(env!("CARGO_MANIFEST_DIR"), "/../../web/test/fixtures/unsettled.sqlite"), &file).unwrap();
    let app = App::new(Options { db_file: Some(file.to_string_lossy().into()), port: PORT, assets: None, presence: false, updates: None });
    let db = rusqlite::Connection::open(&file).unwrap();
    let version = || db.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0)).unwrap();
    assert_eq!(version(), 4);
    let token = unlock(&app, WEB_PASSWORD).await;
    let t = Some(token.as_str());
    assert_eq!(version(), 3);
    let by = all_entries(&app, t).await;
    assert_eq!((by["Visa"]["type"].as_str(), by["Visa"]["details"]["expiry"].as_str()), (Some("card"), Some("01/28")));
    let att = &by["Site"]["attachments"][0];
    assert!(att.get("key").is_none(), "a file's key stays in the server");
    let path = format!("/entries/{}/files/{}", by["Site"]["id"].as_str().unwrap(), att["id"].as_str().unwrap());
    let (s, before) = api(&app, "GET", &path, None, t).await;
    assert_eq!(s, 200, "{before}");

    // On disk a card is a note, which 0.0.2 can list, and editing it there keeps what it doesn't know.
    let (_, old) = app.device_key(t, &json!({ "current": WEB_PASSWORD })).await.unwrap();
    let rows = |table: &str| -> Vec<(String, Vec<u8>)> {
        let mut st = db.prepare(&format!("SELECT id, blob FROM {table}")).unwrap();
        let rows = st.query_map([], |r| Ok((r.get(0)?, r.get(1)?))).unwrap().map(Result::unwrap).collect();
        rows
    };
    for (id, blob) in rows("entries") {
        let e: Value = crypto::decrypt_json(&old, &blob, &vault::entry_aad(&id)).unwrap();
        let expected = match e["title"].as_str().unwrap() { "Visa" => ("note", Some("card")), "Me" => ("note", Some("identity")), _ => ("login", None) };
        assert_eq!((e["type"].as_str().unwrap(), e["kind"].as_str()), expected);
    }

    // Changing the password as 0.0.2 does: only items and categories move to the new key.
    let (next, wrap): (Vec<u8>, String) = (vec![7; 32], db.query_row("SELECT value FROM meta WHERE key = 'wrapped_key'", [], |r| r.get(0)).unwrap());
    for (table, aad) in [("entries", vault::entry_aad as fn(&str) -> String), ("categories", vault::category_aad)] {
        for (id, blob) in rows(table) {
            let plain = crypto::decrypt(&old, &blob, &aad(&id)).unwrap();
            db.execute(&format!("UPDATE {table} SET blob = ? WHERE id = ?"), rusqlite::params![crypto::encrypt(&next, &plain, &aad(&id)).unwrap(), id]).unwrap();
        }
    }
    let kits = || db.query_row("SELECT count(*) FROM meta WHERE key = 'recovery'", [], |r| r.get::<_, i64>(0)).unwrap();
    assert_eq!(kits(), 1);
    db.execute("INSERT INTO meta (key, value) VALUES ('wrapped_key', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value", [format!("{wrap}=")]).unwrap();
    assert_eq!(kits(), 0, "a kit can't outlive the key it opens");
    let mut store = keys_server::db::Store::open(&file.to_string_lossy()).unwrap();
    let site = by["Site"]["id"].as_str().unwrap();
    let (name, data) = vault::read_file(&mut store, &next, site, att["id"].as_str().unwrap()).unwrap();
    assert_eq!((name.as_str(), data.as_slice()), ("note.txt", b"a private file".as_slice()));
    db.execute("DELETE FROM entries WHERE id = ?", [site]).unwrap();
    assert_eq!(rows("files").len(), 0, "files go with their item, whichever version deletes it");

    // One from a later version isn't refused.
    db.execute_batch("PRAGMA user_version = 9").unwrap();
    assert_eq!(keys_server::db::inspect_database(&file), Ok(false));
}
