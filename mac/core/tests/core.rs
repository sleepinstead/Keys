//! The bridge as Swift uses it: requests without HTTP, a vault the Node server made, what a
//! browser can reach, and signed updates. HOME is always a scratch folder.

use axum::body::Body;
use axum::http::Request;
use keys_core::{options, outside, updates, Core, Events};
use keys_server::App;
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, Once};
use tower::ServiceExt;

const PASSWORD: &str = "correct horse battery staple 42";
const PORT: u16 = 5181;

fn scratch() -> PathBuf {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| std::env::set_var("HOME", tempfile::tempdir().unwrap().keep()));
    tempfile::tempdir().unwrap().keep()
}

fn core() -> Core {
    let file = scratch().join("Keys.sqlite");
    std::fs::copy(concat!(env!("CARGO_MANIFEST_DIR"), "/../server/tests/fixtures/web-vault.sqlite"), &file).unwrap();
    Core::new(App::new(options(PORT, Some(file.to_string_lossy().into()), None)), PORT)
}

async fn ask(c: &Core, method: &str, path: &str, body: Value) -> (u16, Value) {
    let bytes = if body.is_null() { vec![] } else { serde_json::to_vec(&body).unwrap() };
    let (s, out) = c.request(method, path, bytes).await;
    (s, serde_json::from_slice(&out).unwrap_or(Value::Null))
}

#[tokio::test]
async fn opens_a_vault_the_original_app_made() {
    let c = core();
    let (s, v) = ask(&c, "GET", "/status", Value::Null).await;
    assert_eq!((s, &v["initialized"], &v["unlocked"]), (200, &json!(true), &json!(false)));
    assert_eq!(ask(&c, "GET", "/entries", Value::Null).await.1["code"], "LOCKED");

    let (s, v) = ask(&c, "POST", "/unlock", json!({ "password": "not the password" })).await;
    assert_eq!((s, &v["code"]), (401, &json!("BAD_PASSWORD")));

    let (s, v) = ask(&c, "POST", "/unlock", json!({ "password": PASSWORD })).await;
    assert_eq!((s, &v["unlocked"]), (200, &json!(true)));
    assert!(v.get("sessionToken").is_none(), "the session token stays in Rust");

    let (_, list) = ask(&c, "GET", "/entries", Value::Null).await;
    let id = list.as_array().unwrap().iter().find(|e| e["title"] == "GitHub").unwrap()["id"].as_str().unwrap().to_string();
    let (_, mut e) = ask(&c, "GET", &format!("/entries/{id}"), Value::Null).await;
    assert_eq!(e["password"], "hunter2-web");

    e["password"] = json!("changed in the native app");
    e["baseRevision"] = e["revision"].clone();
    assert_eq!(ask(&c, "PUT", &format!("/entries/{id}"), e).await.0, 200);

    ask(&c, "POST", "/lock", Value::Null).await;
    assert_eq!(ask(&c, "GET", "/entries", Value::Null).await.0, 401);
    ask(&c, "POST", "/unlock", json!({ "password": PASSWORD })).await;
    let (_, e) = ask(&c, "GET", &format!("/entries/{id}"), Value::Null).await;
    assert_eq!(e["password"], "changed in the native app");
}

#[tokio::test]
async fn a_browser_only_gets_the_landing_page_and_the_extension_api() {
    let c = core();
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let log = seen.clone();
    let events: Events = Arc::new(move |e: &str| log.lock().unwrap().push(e.into()));
    let router = outside(&c.app, PORT, events);
    let me = format!("127.0.0.1:{PORT}");
    let send = |method: &str, path: &str, headers: &[(&str, &str)], body: &str| {
        let mut r = Request::builder().method(method).uri(path);
        for (k, v) in headers {
            r = r.header(*k, *v);
        }
        router.clone().oneshot(r.body(Body::from(body.to_string())).unwrap())
    };
    let own = format!("http://{me}");
    assert_eq!(send("GET", "/", &[("host", &me)], "").await.unwrap().status(), 200);
    assert_eq!(send("GET", "/", &[("host", "evil.example")], "").await.unwrap().status(), 421);
    assert_eq!(send("GET", "/api/entries", &[("host", &me)], "").await.unwrap().status(), 403);
    assert_eq!(send("GET", "/api/extension/status", &[("host", &me)], "").await.unwrap().status(), 403);
    assert_eq!(send("GET", "/api/extension/status", &[("host", &me), ("x-keys-extension", "1")], "").await.unwrap().status(), 401, "not paired");

    let good = [("host", me.as_str()), ("origin", own.as_str()), ("x-keys-request", "1")];
    assert_eq!(send("POST", "/native/open", &good, "connect-browser").await.unwrap().status(), 204);
    assert_eq!(send("POST", "/native/open", &good, "anything else").await.unwrap().status(), 204);
    for bad in [&good[..2], &good[1..], &[good[0], ("origin", "https://evil.example"), good[2]], &[good[0], good[2]]] {
        assert_eq!(send("POST", "/native/open", bad, "").await.unwrap().status(), 403, "{bad:?}");
    }
    assert_eq!(*seen.lock().unwrap(), ["open:connect-browser", "open"]);
}

const UPDATE: &[u8] = include_bytes!("fixtures/update.bin");
const SIG: &str = include_str!("fixtures/update.sig");
const KEY: &str = include_str!("fixtures/update.pub");

#[test]
fn updates_must_be_signed_for_the_announced_version() {
    assert_eq!(updates::verify(UPDATE, SIG, KEY, "9.9.9"), Ok(()));
    assert!(updates::verify(UPDATE, SIG, KEY, "10.0.0").is_err(), "another version");
    let mut changed = UPDATE.to_vec();
    changed[20] ^= 1;
    assert!(updates::verify(&changed, SIG, KEY, "9.9.9").is_err(), "changed bytes");
    let released = "dW50cnVzdGVkIGNvbW1lbnQ6IG1pbmlzaWduIHB1YmxpYyBrZXk6IDVGREE3M0Q5QzQxNkM0NDcKUldSSHhCYkUyWFBhWDNHajkyeHNTQWh0WmNVYTBNSFZTZFZzc0VxNW8wa3c1T29pZGJIVTJnc2IK";
    assert!(updates::verify(UPDATE, SIG, released, "9.9.9").is_err(), "another key");
    assert!(updates::newer("0.0.2", "0.0.1") && updates::newer("0.10.0", "0.9.9") && !updates::newer("0.0.1", "0.0.1") && !updates::newer("0.0.1", "0.1.0"));
}

#[tokio::test]
async fn an_update_is_found_offered_and_installed() {
    let dir = scratch();
    let bundle = dir.join("Keys.app");
    std::fs::create_dir_all(bundle.join("Contents/MacOS")).unwrap();
    std::fs::write(bundle.join("Contents/MacOS/Keys"), "old").unwrap();

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let at = format!("http://{}", listener.local_addr().unwrap());
    let feed = json!({ "version": "9.9.9", "notes": "New things", "platforms": {
        "darwin-aarch64": { "signature": SIG.trim(), "url": format!("{at}/app") }, "darwin-x86_64": { "signature": SIG.trim(), "url": format!("{at}/app") } } });
    let feed = feed.to_string();
    let site = axum::Router::new()
        .route("/latest.json", axum::routing::get(move || async move { feed }))
        .route("/app", axum::routing::get(|| async { UPDATE }));
    tokio::spawn(async move { axum::serve(listener, site).await.unwrap() });

    let (tx, rx) = std::sync::mpsc::channel::<String>();
    let tx = Mutex::new(tx);
    let u = updates::Updates::new(
        updates::Config { current: "0.0.1".into(), url: format!("{at}/latest.json"), key: KEY.into(), bundle: bundle.clone() },
        Arc::new(move |e: &str| tx.lock().unwrap().send(e.into()).unwrap()),
    );
    use keys_server::Updates;
    assert_eq!(u.status()["state"], "none");
    let s = u.check().await;
    assert_eq!((&s["state"], &s["version"], &s["notes"], &s["dismissed"]), (&json!("ready"), &json!("9.9.9"), &json!("New things"), &json!(false)));
    u.later();
    assert_eq!(u.status()["dismissed"], true);
    u.skip();
    assert_eq!(u.status()["state"], "none");
    assert_eq!(u.check().await["state"], "ready", "asking by hand brings it back");

    // An install that fails (here: the app was moved away) says why and can be tried again.
    let away = dir.join("Away.app");
    std::fs::rename(&bundle, &away).unwrap();
    u.install().unwrap();
    u.install_on_exit(); // quitting waits for the install under way
    let s = u.status();
    assert_eq!((&s["state"], &s["version"]), (&json!("ready"), &json!("9.9.9")));
    assert!(s["error"].as_str().unwrap().contains("couldn’t be installed"), "{s}");
    std::fs::rename(&away, &bundle).unwrap();

    u.install().unwrap();
    assert_eq!(rx.recv_timeout(std::time::Duration::from_secs(5)).unwrap(), "restart");
    assert_eq!(std::fs::read_to_string(bundle.join("Contents/MacOS/Keys")).unwrap(), "new\n");
    assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 1, "nothing left behind");
}

#[tokio::test]
async fn no_release_yet_is_not_an_error() {
    scratch();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}/latest.json", listener.local_addr().unwrap());
    tokio::spawn(async move { axum::serve(listener, axum::Router::new()).await.unwrap() });
    let at = |url: String| updates::Updates::new(updates::Config { current: "0.0.1".into(), url, key: KEY.into(), bundle: "/nowhere/Keys.app".into() }, Arc::new(|_: &str| {}));
    use keys_server::Updates;
    assert_eq!(at(url).check().await["state"], "none");
    let s = at("http://127.0.0.1:1/latest.json".into()).check().await;
    assert_eq!(s["state"], "error");
    assert!(!s["error"].as_str().unwrap().contains("127.0.0.1"), "no addresses in what the person reads: {s}");
}

#[tokio::test]
async fn touch_id_and_sleep_are_for_this_app_only() {
    let c = core();
    let (s, v) = ask(&c, "GET", "/device/id", Value::Null).await;
    let id = v["id"].as_str().expect("known while locked").to_string();
    assert_eq!(s, 200);
    assert_eq!(ask(&c, "POST", "/device/key", json!({ "current": PASSWORD })).await.0, 401, "locked");
    ask(&c, "POST", "/unlock", json!({ "password": PASSWORD })).await;
    assert_eq!(ask(&c, "POST", "/device/key", json!({ "current": "wrong password here" })).await.1["code"], "BAD_PASSWORD");
    let (_, v) = ask(&c, "POST", "/device/key", json!({ "current": PASSWORD })).await;
    assert_eq!(v["id"], id.as_str());
    let key = v["key"].clone();

    // Sleep locks, unless that's switched off.
    ask(&c, "PUT", "/settings", json!({ "lockOnSleep": false })).await;
    assert_eq!(ask(&c, "POST", "/device/sleep", Value::Null).await.1["locked"], false);
    assert_eq!(ask(&c, "GET", "/entries", Value::Null).await.0, 200);
    ask(&c, "PUT", "/settings", json!({ "lockOnSleep": true })).await;
    assert_eq!(ask(&c, "POST", "/device/sleep", Value::Null).await.1["locked"], true);
    assert_eq!(ask(&c, "GET", "/entries", Value::Null).await.1["code"], "LOCKED");

    assert_eq!(ask(&c, "POST", "/device/unlock", json!({ "id": "another vault", "key": key })).await.1["code"], "TOUCH_ID_STALE");
    let (s, v) = ask(&c, "POST", "/device/unlock", json!({ "id": id, "key": key })).await;
    assert_eq!((s, &v["unlocked"]), (200, &json!(true)));
    assert!(v.get("sessionToken").is_none());
    assert_eq!(ask(&c, "GET", "/entries", Value::Null).await.0, 200);

    // A new password makes a new vault key: the old one no longer fits.
    let (s, _) = ask(&c, "POST", "/account/change-password", json!({ "current": PASSWORD, "next": "fresh lantern orbit 77 meadow", "type": "password" })).await;
    assert_eq!(s, 200);
    ask(&c, "POST", "/lock", Value::Null).await;
    assert_eq!(ask(&c, "POST", "/device/unlock", json!({ "id": id, "key": key })).await.1["code"], "TOUCH_ID_STALE");

    // None of it over HTTP.
    let router = outside(&c.app, PORT, Arc::new(|_: &str| {}));
    for path in ["/api/device/id", "/api/device/unlock", "/api/device/key", "/device/key"] {
        let r = Request::builder().method("POST").uri(path).header("host", format!("127.0.0.1:{PORT}")).header("x-keys-request", "1").header("origin", format!("http://127.0.0.1:{PORT}")).header("sec-fetch-site", "same-origin").header("content-type", "application/json");
        let res = router.clone().oneshot(r.body(Body::from("{}")).unwrap()).await.unwrap();
        assert!(res.status().as_u16() >= 400, "{path}: {}", res.status());
    }
}
