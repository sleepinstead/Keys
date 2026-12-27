//! A website's own icon, fetched directly from the site (web/server/favicon.ts). Private, loopback
//! and link-local addresses are refused, at the connection itself (DNS rebinding included).

use crate::error::{HttpError, Result};
use base64::engine::general_purpose::STANDARD;
use base64::Engine;
use futures_util::StreamExt;
use regex::Regex;
use std::net::{IpAddr, SocketAddr};
use std::sync::{Arc, LazyLock};
use std::time::Duration;
use url::Url;

const MAX_HTML: usize = 512 * 1024;
const MAX_ICON: usize = 512 * 1024;
const MAX_REDIRECTS: usize = 3;

pub fn is_private(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            let [a, b, c, _] = v4.octets();
            a == 0
                || a == 10
                || a == 127
                || (a == 100 && (64..=127).contains(&b))
                || (a == 169 && b == 254)
                || (a == 172 && (16..=31).contains(&b))
                || (a == 192 && b == 168)
                || (a == 192 && b == 0 && c == 0)
                || (a == 198 && (b == 18 || b == 19))
                || a >= 224
        }
        IpAddr::V6(v6) => {
            if let Some(v4) = v6.to_ipv4_mapped() {
                return is_private(IpAddr::V4(v4));
            }
            let s = v6.segments();
            // ::a.b.c.d and ::ffff:0:a.b.c.d carry an IPv4 address too.
            if s[..6] == [0, 0, 0, 0, 0, 0] && !(s[6] == 0 && s[7] <= 1) || s[..6] == [0, 0, 0, 0, 0xffff, 0] {
                let v4 = std::net::Ipv4Addr::new((s[6] >> 8) as u8, s[6] as u8, (s[7] >> 8) as u8, s[7] as u8);
                return is_private(IpAddr::V4(v4));
            }
            v6.is_unspecified()
                || v6.is_loopback()
                || s[0] == 0x64 && s[1] == 0xff9b
                || s[0] == 0x2002
                || (s[0] & 0xffc0) == 0xfec0
                || s[0] == 0x100 && s[1..4] == [0, 0, 0]
                || (s[0] & 0xfe00) == 0xfc00
                || (s[0] & 0xffc0) == 0xfe80
                || (s[0] & 0xff00) == 0xff00
        }
    }
}

/// Resolves names for the connection and refuses private addresses there.
struct PublicOnly;
impl reqwest::dns::Resolve for PublicOnly {
    fn resolve(&self, name: reqwest::dns::Name) -> reqwest::dns::Resolving {
        let host = name.as_str().to_string();
        Box::pin(async move {
            let addrs: Vec<SocketAddr> = tokio::net::lookup_host((host.as_str(), 0)).await?.collect();
            if addrs.is_empty() || addrs.iter().any(|a| is_private(a.ip())) {
                return Err("That address is on your own network".into());
            }
            Ok(Box::new(addrs.into_iter()) as reqwest::dns::Addrs)
        })
    }
}

fn client() -> reqwest::Client {
    reqwest::Client::builder()
        .dns_resolver(Arc::new(PublicOnly))
        .redirect(reqwest::redirect::Policy::none())
        .timeout(Duration::from_secs(6))
        .user_agent("Mozilla/5.0 (compatible; Keys-Password-Manager)")
        .build()
        .expect("http client")
}

async fn assert_public(url: &Url) -> Result<()> {
    if url.scheme() != "https" && url.scheme() != "http" {
        return Err(HttpError::new(400, "Only web addresses are supported"));
    }
    let host = url.host_str().unwrap_or("").trim_start_matches('[').trim_end_matches(']').to_lowercase();
    if host.is_empty() || host == "localhost" || host.ends_with(".localhost") || host.ends_with(".local") || host.ends_with(".internal") {
        return Err(HttpError::new(400, "That address is on your own network"));
    }
    let addrs: Vec<IpAddr> = match host.parse::<IpAddr>() {
        Ok(ip) => vec![ip],
        Err(_) => tokio::net::lookup_host((host.as_str(), 0)).await.map(|a| a.map(|s| s.ip()).collect()).unwrap_or_default(),
    };
    if addrs.is_empty() {
        return Err(HttpError::new(400, "Couldn’t find that website"));
    }
    if addrs.into_iter().any(is_private) {
        return Err(HttpError::new(400, "That address is on your own network"));
    }
    Ok(())
}

pub fn site_url(raw: &str) -> Result<Url> {
    let text = raw.trim();
    if text.is_empty() {
        return Err(HttpError::new(400, "Add a website first"));
    }
    static SCHEME: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?i)^[a-z][a-z0-9+.-]*://").unwrap());
    let full = if SCHEME.is_match(text) { text.to_string() } else { format!("https://{text}") };
    let bad = || HttpError::new(400, "That doesn’t look like a website address");
    let url = Url::parse(&full).map_err(|_| bad())?;
    let origin = url.origin();
    if !origin.is_tuple() {
        return Err(bad());
    }
    Url::parse(&origin.ascii_serialization()).map_err(|_| bad())
}

async fn get(client: &reqwest::Client, url: Url) -> Result<(reqwest::Response, Url)> {
    let mut current = url;
    for _ in 0..=MAX_REDIRECTS {
        assert_public(&current).await?;
        let res = client.get(current.clone()).header("Accept", "*/*").send().await.map_err(|_| HttpError::new(502, "fetch failed"))?;
        let status = res.status().as_u16();
        if (300..400).contains(&status) {
            if let Some(loc) = res.headers().get("location").and_then(|l| l.to_str().ok()) {
                current = current.join(loc).map_err(|_| HttpError::new(502, "bad redirect"))?;
                continue;
            }
        }
        return Ok((res, current));
    }
    Err(HttpError::new(502, "The website redirected too many times"))
}

async fn read_limited(res: reqwest::Response, max: usize) -> Result<Vec<u8>> {
    if res.content_length().is_some_and(|n| n as usize > max) {
        return Err(HttpError::new(502, "The icon is too large"));
    }
    let mut out = vec![];
    let mut stream = res.bytes_stream();
    while let Some(chunk) = stream.next().await {
        let chunk = chunk.map_err(|_| HttpError::new(502, "read failed"))?;
        out.extend_from_slice(&chunk);
        if out.len() > max {
            return Err(HttpError::new(502, "The icon is too large"));
        }
    }
    Ok(out)
}

/// Icon links in the page, best first.
pub fn icon_candidates(html: &str, base: &Url) -> Vec<Url> {
    static LINK: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?i)<link\b[^>]*>").unwrap());
    static ICON: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"\bicon\b").unwrap());
    static ATTRS: LazyLock<Regex> = LazyLock::new(|| Regex::new(r#"(?i)\b(rel|href|sizes)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#).unwrap());
    let attr = |tag: &str, name: &str| -> Option<String> {
        let c = ATTRS.captures_iter(tag).find(|c| c[1].eq_ignore_ascii_case(name))?;
        c.get(2).or(c.get(3)).or(c.get(4)).map(|m| m.as_str().to_string())
    };
    let mut found: Vec<(Url, i64)> = vec![];
    for m in LINK.find_iter(html) {
        let tag = m.as_str();
        let rel = attr(tag, "rel").unwrap_or_default().to_lowercase();
        let Some(href) = attr(tag, "href") else { continue };
        let is_icon = ICON.is_match(&rel) || rel.contains("apple-touch-icon");
        if href.is_empty() || !is_icon || rel.contains("mask-icon") {
            continue;
        }
        let Ok(url) = base.join(&href.replace("&amp;", "&")) else { continue };
        if url.scheme() != "https" && url.scheme() != "http" {
            continue;
        }
        let size = attr(tag, "sizes")
            .unwrap_or_default()
            .split_whitespace()
            .map(|s| s.split('x').next().and_then(|n| n.parse::<i64>().ok()).unwrap_or(0))
            .max()
            .unwrap_or(0)
            .max(0);
        let rank = if rel.contains("apple-touch-icon") { 180 } else { 0 } + size.min(256) + if url.path().ends_with(".svg") { 120 } else { 0 };
        found.push((url, rank));
    }
    found.sort_by_key(|f| std::cmp::Reverse(f.1));
    found.into_iter().map(|f| f.0).collect()
}

static IMAGE_TYPES: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^image/(png|jpeg|gif|webp|svg\+xml|x-icon|vnd\.microsoft\.icon|ico)$").unwrap());

pub async fn fetch_site_icon(raw: &str) -> Result<String> {
    let site = site_url(raw)?;
    let client = client();
    let mut candidates: Vec<Url> = vec![];
    match get(&client, site.clone()).await {
        Ok((res, url)) => {
            let html = res.status().is_success()
                && res.headers().get("content-type").and_then(|c| c.to_str().ok()).unwrap_or("").contains("html");
            if html {
                if let Ok(body) = read_limited(res, MAX_HTML).await {
                    candidates.extend(icon_candidates(&String::from_utf8_lossy(&body), &url));
                }
            }
        }
        Err(e) if e.status == 400 => return Err(e),
        Err(_) => {}
    }
    candidates.push(site.join("/apple-touch-icon.png").unwrap());
    candidates.push(site.join("/favicon.ico").unwrap());
    for url in candidates.into_iter().take(6) {
        match get(&client, url).await {
            Ok((res, _)) => {
                if !res.status().is_success() {
                    continue;
                }
                let kind = res.headers().get("content-type").and_then(|c| c.to_str().ok()).unwrap_or("").split(';').next().unwrap_or("").trim().to_lowercase();
                if !IMAGE_TYPES.is_match(&kind) {
                    continue;
                }
                let Ok(body) = read_limited(res, MAX_ICON).await else { continue };
                if body.len() < 16 {
                    continue;
                }
                let kind = if kind == "image/vnd.microsoft.icon" || kind == "image/ico" { "image/x-icon".to_string() } else { kind };
                return Ok(format!("data:{kind};base64,{}", STANDARD.encode(body)));
            }
            Err(e) if e.status == 400 => return Err(e),
            Err(_) => {}
        }
    }
    Err(HttpError::new(404, "This website doesn’t have an icon Keys can use"))
}
