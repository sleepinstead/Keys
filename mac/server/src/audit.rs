//! The password audit and the Have I Been Pwned range check (web/server/audit.ts).

use crate::strength::check_strength;
use crate::types::{Entry, Settings, Strength};
use crate::util::{host_of, locale_cmp, now_ms};
use base64::engine::general_purpose::STANDARD;
use base64::Engine;
use serde_json::{json, Value};
use sha1::Sha1;
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};

const DAY: i64 = 86_400_000;

fn sha256_b64(s: &str) -> String {
    STANDARD.encode(Sha256::digest(s.as_bytes()))
}

/// What a rating depends on: the password and the hints it's checked against.
pub fn strength_key(e: &Entry) -> String {
    let d = &e.data;
    let text = serde_json::to_string(&json!([d.password, d.username, d.title, host_of(&d.url)])).unwrap();
    sha256_b64(&text)[..22].to_string()
}

fn hints(e: &Entry) -> Vec<String> {
    vec![e.data.username.clone(), e.data.title.clone(), host_of(&e.data.url)]
}

/// Rates every login without an up-to-date rating. Slow: run off the async runtime.
pub fn rate_logins(entries: &mut [Entry]) -> Vec<(String, Strength)> {
    let mut fresh = vec![];
    for e in entries.iter_mut() {
        if e.data.kind != "login" || e.data.password.is_empty() {
            continue;
        }
        let key = strength_key(e);
        if e.data.strength.as_ref().is_some_and(|s| s.key == key) {
            continue;
        }
        let r = check_strength(&e.data.password, &hints(e));
        let rating = Strength { key, score: r.score, crack_time: r.crack_time };
        e.data.strength = Some(rating.clone());
        fresh.push((e.id.clone(), rating));
    }
    fresh
}

const WEIGHTS: [(&str, f64); 4] = [("breached", 1.0), ("weak", 0.6), ("reused", 0.5), ("outdated", 0.2)];
fn weight(issue: &str) -> f64 {
    WEIGHTS.iter().find(|(k, _)| *k == issue).map(|(_, w)| *w).unwrap_or(0.0)
}

pub fn build_report(entries: &[Entry], settings: &Settings) -> Value {
    let now = now_ms();
    let logins: Vec<&Entry> = entries.iter().filter(|e| e.data.kind == "login" && !e.data.password.is_empty()).collect();

    // Identical passwords, compared in memory only. Insertion order kept, as a JS Map does.
    let mut order: Vec<String> = vec![];
    let mut groups: HashMap<String, Vec<String>> = HashMap::new();
    for e in &logins {
        let fp = sha256_b64(&e.data.password);
        if !groups.contains_key(&fp) {
            order.push(fp.clone());
        }
        groups.entry(fp).or_default().push(e.id.clone());
    }
    let mut reuse_of: HashMap<String, usize> = HashMap::new();
    let mut reused_groups: Vec<Vec<String>> = vec![];
    for fp in &order {
        let ids = &groups[fp];
        if ids.len() < 2 {
            continue;
        }
        reused_groups.push(ids.clone());
        for id in ids {
            reuse_of.insert(id.clone(), ids.len());
        }
    }

    // Possible copies: same site, username and password.
    let mut copy_order: Vec<String> = vec![];
    let mut copies: HashMap<String, Vec<&Entry>> = HashMap::new();
    for e in &logins {
        let site = {
            let h = host_of(&e.data.url);
            if h.is_empty() { e.data.title.trim().to_lowercase() } else { h }
        };
        let key = sha256_b64(&serde_json::to_string(&json!([site, e.data.username.trim().to_lowercase(), e.data.password])).unwrap());
        if !copies.contains_key(&key) {
            copy_order.push(key.clone());
        }
        copies.entry(key).or_default().push(e);
    }
    // What a copy has that the one being kept doesn't: removing it would lose this.
    let own = |e: &Entry| -> Vec<Vec<String>> {
        let d = &e.data;
        let text = |s: &String| if s.is_empty() { vec![] } else { vec![s.clone()] };
        vec![
            text(&d.notes),
            text(&d.codes),
            text(&d.totp),
            d.urls.clone(),
            d.custom_fields.iter().map(|f| json!([f.label, f.value, f.hidden]).to_string()).collect(),
            d.passkeys.iter().map(|p| p.credential_id.clone()).collect(),
            d.attachments.iter().map(|a| a.id.clone()).collect(),
        ]
    };
    let mut duplicate_groups: Vec<(usize, String, Value)> = vec![];
    for key in &copy_order {
        let group = &copies[key];
        if group.len() < 2 {
            continue;
        }
        let mut sorted: Vec<&Entry> = group.clone();
        sorted.sort_by_key(|e| std::cmp::Reverse(e.updated_at));
        let first = sorted[0];
        let kept = own(first);
        let retained: HashSet<String> =
            first.data.history.iter().map(|h| serde_json::to_string(&json!([h.password, h.changed_at])).unwrap()).collect();
        let items: Vec<Value> = sorted
            .iter()
            .enumerate()
            .map(|(i, e)| {
                let extra = i > 0
                    && (e.data.url != first.data.url
                        || e.data.username != first.data.username
                        || own(e).iter().zip(&kept).any(|(mine, theirs)| !mine.is_empty() && mine != theirs)
                        || e.data.history.iter().any(|h| !retained.contains(&serde_json::to_string(&json!([h.password, h.changed_at])).unwrap())));
                json!({ "id": e.id, "title": e.data.title, "updatedAt": e.updated_at, "extra": extra })
            })
            .collect();
        let site = {
            let h = host_of(&first.data.url);
            if h.is_empty() { first.data.title.clone() } else { h }
        };
        duplicate_groups.push((items.len(), site.clone(), json!({ "username": first.data.username, "site": site, "items": items })));
    }
    duplicate_groups.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| locale_cmp(&a.1, &b.1)));
    let duplicates: usize = duplicate_groups.iter().map(|g| g.0 - 1).sum();

    struct Item {
        v: Value,
        issues: Vec<&'static str>,
        score: u8,
        title: String,
        checked: bool,
    }
    let mut items: Vec<Item> = logins
        .iter()
        .map(|e| {
            let key = strength_key(e);
            let (score, crack_time) = match &e.data.strength {
                Some(s) if s.key == key => (s.score, s.crack_time.clone()),
                _ => {
                    let r = check_strength(&e.data.password, &hints(e));
                    (r.score, r.crack_time)
                }
            };
            let age_days = ((now - e.data.password_updated_at) as f64 / DAY as f64).floor().max(0.0) as i64;
            let mut issues = vec![];
            if e.data.breach.as_ref().is_some_and(|b| b.count > 0) {
                issues.push("breached");
            }
            if score <= 2 {
                issues.push("weak");
            }
            if reuse_of.contains_key(&e.id) {
                issues.push("reused");
            }
            if age_days >= settings.outdated_days {
                issues.push("outdated");
            }
            let checked = e.data.breach.is_some();
            Item {
                v: json!({
                    "id": e.id, "title": e.data.title, "icon": e.data.icon, "username": e.data.username, "url": e.data.url,
                    "score": score, "crackTime": crack_time, "ageDays": age_days,
                    "reuseCount": reuse_of.get(&e.id).copied().unwrap_or(0),
                    "breachCount": e.data.breach.as_ref().map(|b| b.count),
                    "breachCheckedAt": e.data.breach.as_ref().map(|b| b.checked_at),
                    "issues": issues,
                }),
                issues,
                score,
                title: e.data.title.clone(),
                checked,
            }
        })
        .collect();

    let count = |issue: &str| items.iter().filter(|i| i.issues.contains(&issue)).count();
    let totals = json!({
        "logins": items.len(),
        "weak": count("weak"),
        "reused": count("reused"),
        "outdated": count("outdated"),
        "breached": count("breached"),
        "unchecked": items.iter().filter(|i| !i.checked).count(),
        "duplicates": duplicates,
    });
    let severity = |i: &Item| i.issues.iter().map(|x| weight(x)).sum::<f64>();
    let penalty: f64 = items.iter().map(|i| severity(i).min(1.0)).sum();
    let health = if items.is_empty() { 100 } else { (100.0 * (1.0 - penalty / items.len() as f64)).round() as i64 };
    items.sort_by(|a, b| {
        severity(b).partial_cmp(&severity(a)).unwrap().then(a.score.cmp(&b.score)).then_with(|| locale_cmp(&a.title, &b.title))
    });
    json!({
        "generatedAt": now,
        "health": health,
        "totals": totals,
        "items": items.into_iter().map(|i| i.v).collect::<Vec<_>>(),
        "reusedGroups": reused_groups,
        "duplicateGroups": duplicate_groups.into_iter().map(|g| g.2).collect::<Vec<_>>(),
        "breachCheckEnabled": settings.breach_check_enabled,
    })
}

// --------------------------------------------------------------- breaches

pub fn sha1_upper(password: &str) -> String {
    Sha1::digest(password.as_bytes()).iter().map(|b| format!("{b:02X}")).collect()
}

pub fn parse_range(body: &str) -> HashMap<String, i64> {
    let mut out = HashMap::new();
    for line in body.lines() {
        let mut parts = line.trim().split(':');
        if let (Some(suffix), Some(count)) = (parts.next(), parts.next()) {
            if !suffix.is_empty() && !count.is_empty() {
                out.insert(suffix.to_uppercase(), count.trim().parse::<f64>().map(|f| f as i64).unwrap_or(0));
            }
        }
    }
    out
}

const UNREACHABLE: &str = "couldn’t reach the breach service. Check your internet connection";

/// k-anonymity lookup: only the first 5 hex characters of each SHA-1 leave the machine.
pub async fn fetch_range(client: &reqwest::Client, prefix: &str) -> Result<String, String> {
    let res = client
        .get(format!("https://api.pwnedpasswords.com/range/{prefix}"))
        .header("Add-Padding", "true")
        .header("User-Agent", "Keys-Password-Manager")
        .timeout(std::time::Duration::from_secs(10))
        .send()
        .await
        .map_err(|_| UNREACHABLE.to_string())?;
    if !res.status().is_success() {
        return Err(format!("Breach service responded with {}", res.status().as_u16()));
    }
    res.text().await.map_err(|_| UNREACHABLE.to_string())
}

/// Breach counts keyed by entry id. Lookups for the same prefix are shared; four at a time.
pub async fn check_breaches(targets: &[(String, String)]) -> Result<HashMap<String, i64>, String> {
    let client = reqwest::Client::new();
    let mut by_prefix: Vec<(String, Vec<(String, String)>)> = vec![];
    for (id, password) in targets {
        if password.is_empty() {
            continue;
        }
        let hash = sha1_upper(password);
        let (prefix, suffix) = hash.split_at(5);
        match by_prefix.iter_mut().find(|(p, _)| p == prefix) {
            Some((_, list)) => list.push((id.clone(), suffix.to_string())),
            None => by_prefix.push((prefix.to_string(), vec![(id.clone(), suffix.to_string())])),
        }
    }
    let mut results = HashMap::new();
    for chunk in by_prefix.chunks(4) {
        let fetches = chunk.iter().map(|(prefix, _)| fetch_range(&client, prefix));
        let bodies = futures_util::future::join_all(fetches).await;
        for ((_, list), body) in chunk.iter().zip(bodies) {
            let range = parse_range(&body?);
            for (id, suffix) in list {
                results.insert(id.clone(), range.get(suffix).copied().unwrap_or(0));
            }
        }
    }
    Ok(results)
}
