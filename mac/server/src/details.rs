//! The fields of cards and identities: the same list and rules as web/shared/details.ts.

use serde_json::{Map, Value};

pub const CARD: [(&str, &str); 5] =
    [("holder", "Name on card"), ("number", "Card number"), ("expiry", "Expires"), ("cvv", "Security code"), ("pin", "PIN")];
pub const IDENTITY: [(&str, &str); 12] = [
    ("firstName", "First name"),
    ("lastName", "Last name"),
    ("email", "Email"),
    ("phone", "Phone"),
    ("company", "Company"),
    ("address", "Address"),
    ("address2", "Address line 2"),
    ("city", "City"),
    ("state", "State or region"),
    ("postcode", "Postcode"),
    ("country", "Country"),
    ("birthday", "Birthday"),
];

pub fn fields(kind: &str) -> &'static [(&'static str, &'static str)] {
    match kind {
        "card" => &CARD,
        "identity" => &IDENTITY,
        _ => &[],
    }
}

pub fn card_brand(number: &str) -> &'static str {
    let n: String = number.chars().filter(|c| c.is_ascii_digit()).collect();
    let p = |len: usize| n.get(..len).and_then(|s| s.parse::<u32>().ok()).unwrap_or(0);
    match () {
        _ if n.starts_with('4') => "Visa",
        _ if (51..=55).contains(&p(2)) || (2221..=2720).contains(&p(4)) => "Mastercard",
        _ if matches!(p(2), 34 | 37) => "American Express",
        _ if p(4) == 6011 || p(2) == 65 || (644..=649).contains(&p(3)) => "Discover",
        _ if p(2) == 35 => "JCB",
        _ if (300..=305).contains(&p(3)) || matches!(p(2), 36 | 38 | 39) => "Diners Club",
        _ => "",
    }
}

pub fn subtitle(kind: &str, d: &Map<String, Value>) -> String {
    let get = |k: &str| d.get(k).and_then(|v| v.as_str()).unwrap_or("");
    match kind {
        "card" => {
            let digits: String = get("number").chars().filter(|c| c.is_ascii_digit()).collect();
            if digits.len() >= 4 {
                format!("{} •••• {}", card_brand(&digits), &digits[digits.len() - 4..]).trim().to_string()
            } else {
                get("holder").to_string()
            }
        }
        "identity" => {
            let name = [get("firstName"), get("lastName")].into_iter().filter(|s| !s.is_empty()).collect::<Vec<_>>().join(" ");
            if name.is_empty() { get("email").to_string() } else { name }
        }
        _ => String::new(),
    }
}

/// "1/2028", "01 / 28" and "2028-01" all become MM/YY; anything else is left as typed.
pub fn tidy_expiry(raw: &str) -> String {
    use std::sync::LazyLock;
    static MONTH_FIRST: LazyLock<regex::Regex> =
        LazyLock::new(|| regex::Regex::new(r"^(?:(\d{1,2})\s*[/.\- ]\s*(\d{4}|\d{2})|(\d{2})(\d{4}|\d{2}))$").unwrap());
    static YEAR_FIRST: LazyLock<regex::Regex> = LazyLock::new(|| regex::Regex::new(r"^(\d{4})\s*[/.\-]\s*(\d{1,2})$").unwrap());
    let t = raw.trim();
    let pair = if let Some(c) = MONTH_FIRST.captures(t) {
        let g = |a: usize, b: usize| c.get(a).or(c.get(b)).map_or("", |m| m.as_str()).to_string();
        Some((g(1, 3), g(2, 4)))
    } else {
        YEAR_FIRST.captures(t).map(|c| (c[2].to_string(), c[1].to_string()))
    };
    match pair {
        Some((m, y)) if (1..=12).contains(&m.parse::<u32>().unwrap_or(0)) => format!("{m:0>2}/{}", &y[y.len() - 2..]),
        _ => t.to_string(),
    }
}
