//! Small helpers that keep JavaScript semantics where the Node server relied on them.

use std::time::{SystemTime, UNIX_EPOCH};

/// `Date.now()`.
pub fn now_ms() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as i64).unwrap_or(0)
}

/// `string.length` in JavaScript: UTF-16 code units.
pub fn js_len(s: &str) -> usize {
    s.encode_utf16().count()
}

/// `string.slice(0, n)` in JavaScript (never splits a character in two here).
pub fn js_slice(s: &str, n: usize) -> String {
    let mut units = 0;
    let mut end = 0;
    for (i, c) in s.char_indices() {
        let w = c.len_utf16();
        if units + w > n {
            return s[..i].to_string();
        }
        units += w;
        end = i + c.len_utf8();
    }
    s[..end].to_string()
}

/// `a.localeCompare(b)`, approximately: case-insensitive first, then exact.
pub fn locale_cmp(a: &str, b: &str) -> std::cmp::Ordering {
    a.to_lowercase().cmp(&b.to_lowercase()).then_with(|| a.cmp(b))
}

/// JavaScript's `trim()` (Unicode whitespace).
pub fn js_trim(s: &str) -> &str {
    s.trim_matches(|c: char| c == '\u{feff}' || (c.is_whitespace() && c != '\u{85}'))
}

/// `new URL(url.includes('://') ? url : 'https://' + url).hostname.replace(/^www\./, '')`, or ''.
pub fn host_of(raw: &str) -> String {
    let text = if raw.contains("://") { raw.to_string() } else { format!("https://{raw}") };
    match url::Url::parse(&text) {
        Ok(u) => u.host_str().map(|h| h.strip_prefix("www.").unwrap_or(h).to_string()).unwrap_or_default(),
        Err(_) => String::new(),
    }
}

/// A rough `new Date().toISOString().slice(0, 10)`.
pub fn iso_now() -> String {
    chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
}
