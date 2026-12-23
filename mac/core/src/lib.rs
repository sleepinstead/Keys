//! The C interface in ../../Sources/CKeys/include/keys_core.h. The vault, its rules and its storage are the `keys-server`
//! crate, unchanged: requests from the Swift UI go through the same router as the browser
//! extension's, but in this process, and only the extension's part is reachable from outside.

pub mod generator;
pub mod updates;

use axum::body::Body;
use axum::extract::State;
use axum::http::{HeaderMap, Request, StatusCode};
use http_body_util::BodyExt;
use keys_server::{App, Options};
use serde_json::{json, Value};
use std::borrow::Cow;
use std::ffi::{c_char, c_void, CStr, CString};
use std::sync::{Arc, Mutex, OnceLock};
use tower::ServiceExt;
use zeroize::Zeroize;

pub type Events = Arc<dyn Fn(&str) + Send + Sync>;

/// The running vault, for Swift through the C functions and for the tests directly.
pub struct Core {
    pub app: Arc<App>,
    router: axum::Router,
    port: u16,
    /// Kept here so it never reaches the UI.
    token: Mutex<Option<String>>,
}

impl Core {
    pub fn new(app: Arc<App>, port: u16) -> Core {
        Core { router: app.router(), app, port, token: Mutex::new(None) }
    }

    pub async fn request(&self, method: &str, path: &str, body: Vec<u8>) -> (u16, Vec<u8>) {
        let mut req = Request::builder()
            .method(method)
            .uri(format!("/api{path}"))
            .header("host", format!("127.0.0.1:{}", self.port))
            .header("x-keys-request", "1");
        if let Some(t) = self.token.lock().unwrap().as_deref() {
            req = req.header("x-keys-session", t);
        }
        if !body.is_empty() {
            req = req.header("content-type", "application/json");
        }
        let Ok(req) = req.body(Body::from(body)) else {
            return (400, br#"{"error":"Bad request"}"#.to_vec());
        };
        let res = match self.router.clone().oneshot(req).await {
            Ok(r) => r,
            Err(e) => match e {},
        };
        let status = res.status().as_u16();
        let bytes = res.into_body().collect().await.map(|b| b.to_bytes().to_vec()).unwrap_or_default();
        if path == "/lock" {
            *self.token.lock().unwrap() = None;
        }
        if status < 300 && (path == "/setup" || path.starts_with("/unlock")) {
            if let Ok(Value::Object(mut v)) = serde_json::from_slice::<Value>(&bytes) {
                if let Some(Value::String(t)) = v.shift_remove("sessionToken") {
                    *self.token.lock().unwrap() = Some(t);
                }
                return (status, serde_json::to_vec(&v).unwrap_or_default());
            }
        }
        (status, bytes)
    }
}

// ------------------------------------------------- what a browser can reach

fn page(path: &str) -> Option<Cow<'static, [u8]>> {
    Some(Cow::Borrowed(match path {
        "index.html" => include_bytes!("page/index.html"),
        "open.js" => include_bytes!("page/open.js"),
        "open.css" => include_bytes!("page/open.css"),
        "favicon.png" => include_bytes!("page/favicon.png"),
        _ => return None,
    }))
}

struct Outside {
    origin: String,
    events: Events,
}

/// The page above asks for the app. Same guards as `/api`: only our own page can send this.
async fn open_native(State(s): State<Arc<Outside>>, headers: HeaderMap, body: String) -> StatusCode {
    let is = |name: &str, want: &str| headers.get(name).and_then(|v| v.to_str().ok()) == Some(want);
    let host = s.origin.trim_start_matches("http://");
    if !is("x-keys-request", "1") || !is("host", host) || !is("origin", &s.origin) || headers.get("sec-fetch-site").is_some_and(|v| v != "same-origin") {
        return StatusCode::FORBIDDEN;
    }
    (s.events)(if body == "connect-browser" { "open:connect-browser" } else { "open" });
    StatusCode::NO_CONTENT
}

pub fn outside(app: &Arc<App>, port: u16, events: Events) -> axum::Router {
    let state = Arc::new(Outside { origin: format!("http://127.0.0.1:{port}"), events });
    axum::Router::new().route("/native/open", axum::routing::post(open_native)).with_state(state).fallback_service(app.router())
}

/// 127.0.0.1 only. After an update the old process may still hold the port for a moment: wait up to 5 s.
pub fn bind(port: u16) -> Result<std::net::TcpListener, String> {
    let mut tries = 0;
    loop {
        match std::net::TcpListener::bind(("127.0.0.1", port)) {
            Ok(l) => return l.set_nonblocking(true).map(|_| l).map_err(|e| format!("Keys couldn’t start its server: {e}")),
            Err(e) if e.kind() == std::io::ErrorKind::AddrInUse => {
                if tries == 50 {
                    return Err(format!("Port {port} is already in use, probably by Keys in the browser (npm start in web/). Stop it, then open Keys again."));
                }
                tries += 1;
                std::thread::sleep(std::time::Duration::from_millis(100));
            }
            Err(e) => return Err(format!("Keys couldn’t start its server: {e}")),
        }
    }
}

pub fn options(port: u16, db_file: Option<String>, updates: Option<Arc<dyn keys_server::Updates>>) -> Options {
    Options { db_file, port, assets: Some(Arc::new(page)), presence: true, updates }
}

// ---------------------------------------------------------------- C interface

struct Running {
    core: Arc<Core>,
    rt: tokio::runtime::Runtime,
    updates: Arc<updates::Updates>,
    stop: Mutex<Option<tokio::sync::oneshot::Sender<()>>>,
}
static RUNNING: OnceLock<Running> = OnceLock::new();

unsafe fn text(p: *const c_char) -> String {
    if p.is_null() { String::new() } else { CStr::from_ptr(p).to_string_lossy().into_owned() }
}

fn give(s: String) -> *mut c_char {
    CString::new(s).map(CString::into_raw).unwrap_or(std::ptr::null_mut())
}

/// # Safety
/// The pointers are NULL or NUL-terminated strings; `events` can be called from any thread.
#[no_mangle]
pub unsafe extern "C" fn keys_start(
    port: u16,
    app_version: *const c_char,
    update_url: *const c_char,
    update_key: *const c_char,
    bundle_path: *const c_char,
    events: extern "C" fn(*const c_char),
) -> *mut c_char {
    if RUNNING.get().is_some() {
        return give("Keys is already running".into());
    }
    let listener = match bind(port) {
        Ok(l) => l,
        Err(e) => return give(e),
    };
    let events: Events = Arc::new(move |e: &str| {
        if let Ok(c) = CString::new(e) {
            events(c.as_ptr());
        }
    });
    let rt = match tokio::runtime::Builder::new_multi_thread().enable_all().build() {
        Ok(rt) => rt,
        Err(e) => return give(format!("Keys couldn’t start its server: {e}")),
    };
    let updates = updates::Updates::new(
        updates::Config { current: text(app_version), url: text(update_url), key: text(update_key), bundle: text(bundle_path).into() },
        events.clone(),
    );
    let app = App::new(options(port, None, Some(updates.clone())));
    let (stop, stopped) = tokio::sync::oneshot::channel::<()>();
    let router = outside(&app, port, events);
    let served = app.clone();
    rt.spawn(async move {
        served.spawn_timers();
        let Ok(listener) = tokio::net::TcpListener::from_std(listener) else { return };
        let done = async {
            let _ = stopped.await;
        };
        if let Err(e) = axum::serve(listener, router).with_graceful_shutdown(done).await {
            eprintln!("Keys server stopped: {e}");
        }
    });
    rt.spawn(updates.clone().run());
    let _ = RUNNING.set(Running { core: Arc::new(Core::new(app, port)), rt, updates, stop: Mutex::new(Some(stop)) });
    std::ptr::null_mut()
}

struct Ctx(*mut c_void);
unsafe impl Send for Ctx {}

/// # Safety
/// `body` points to `len` bytes; `reply` takes `ctx` on any thread, exactly once.
#[no_mangle]
pub unsafe extern "C" fn keys_request(
    method: *const c_char,
    path: *const c_char,
    body: *const u8,
    len: usize,
    reply: extern "C" fn(*mut c_void, i32, *const u8, usize),
    ctx: *mut c_void,
) {
    let (method, path) = (text(method), text(path));
    let body = if body.is_null() { vec![] } else { std::slice::from_raw_parts(body, len).to_vec() };
    let ctx = Ctx(ctx);
    let Some(r) = RUNNING.get() else {
        let msg = br#"{"error":"Keys isn't running"}"#;
        return reply(ctx.0, 503, msg.as_ptr(), msg.len());
    };
    let core = r.core.clone();
    r.rt.spawn(async move {
        let ctx = ctx;
        // A panic in a handler must still answer, or the UI would wait for ever.
        let (status, mut out) = tokio::spawn(async move { core.request(&method, &path, body).await })
            .await
            .unwrap_or_else(|_| (500, br#"{"error":"Something went wrong in Keys"}"#.to_vec()));
        let ctx = ctx;
        reply(ctx.0, status as i32, out.as_ptr(), out.len());
        out.zeroize();
    });
}

pub fn call(name: &str, input: &Value) -> Value {
    let options = || serde_json::from_value::<generator::Options>(input.clone()).unwrap_or_default();
    match name {
        "generate" => match generator::generate(&options()) {
            Ok(p) => json!({ "password": p }),
            Err(e) => json!({ "error": e }),
        },
        "entropy" => json!(generator::entropy(&options())),
        "pin_problem" => json!(generator::pin_problem(input["pin"].as_str().unwrap_or(""), input["length"].as_u64().unwrap_or(0) as usize)),
        "host" => json!(keys_server::util::host_of(input.as_str().unwrap_or(""))),
        _ => Value::Null,
    }
}

/// # Safety
/// Both arguments are NUL-terminated strings.
#[no_mangle]
pub unsafe extern "C" fn keys_call(name: *const c_char, json: *const c_char) -> *mut c_char {
    give(call(&text(name), &serde_json::from_str(&text(json)).unwrap_or(Value::Null)).to_string())
}

#[no_mangle]
pub extern "C" fn keys_stop() {
    let Some(r) = RUNNING.get() else { return };
    let Some(stop) = r.stop.lock().unwrap().take() else { return };
    r.core.app.shutdown();
    r.updates.install_on_exit();
    let _ = stop.send(());
}

/// # Safety
/// `s` came from this library and isn't used again.
#[no_mangle]
pub unsafe extern "C" fn keys_free(s: *mut c_char) {
    if !s.is_null() {
        CString::from_raw(s).into_bytes().zeroize();
    }
}
