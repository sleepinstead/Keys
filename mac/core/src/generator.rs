//! The password generator: a port of web/shared/generator.ts, which the web app runs in the page.
//! `words.txt` is the EFF large wordlist (CC BY 3.0 US, Electronic Frontier Foundation).

use rand::{rngs::OsRng, Rng};
use serde::Deserialize;
use std::sync::OnceLock;

#[derive(Deserialize, Clone)]
#[serde(rename_all = "camelCase", default)]
pub struct Options {
    pub mode: String,
    pub length: f64,
    pub lowercase: bool,
    pub uppercase: bool,
    pub digits: bool,
    pub symbols: bool,
    pub exclude_ambiguous: bool,
    pub words: f64,
    pub separator: String,
    pub capitalize: bool,
    pub include_number: bool,
    pub pin_length: f64,
}

impl Default for Options {
    fn default() -> Self {
        Options {
            mode: "random".into(),
            length: 20.0,
            lowercase: true,
            uppercase: true,
            digits: true,
            symbols: true,
            exclude_ambiguous: false,
            words: 5.0,
            separator: "-".into(),
            capitalize: true,
            include_number: true,
            pin_length: 6.0,
        }
    }
}

const LOWER: &str = "abcdefghijklmnopqrstuvwxyz";
const UPPER: &str = "ABCDEFGHIJKLMNOPQRSTUVWXYZ";
const DIGITS: &str = "0123456789";
const SYMBOLS: &str = "!@#$%^&*()-_=+[]{};:,.<>?/~";
const AMBIGUOUS: &str = "lI1O0o|`'\"";
const SEPARATORS: [&str; 6] = ["-", ".", "_", " ", ",", ""];
const COMMON_PINS: [&str; 16] = [
    "1004", "2000", "2001", "6969", "1122", "1313", "2580", "0852", "1357", "2468", "5683", "0007", "112233", "123321", "696969", "159753",
];

pub fn words() -> &'static [&'static str] {
    static WORDS: OnceLock<Vec<&str>> = OnceLock::new();
    WORDS.get_or_init(|| include_str!("words.txt").lines().collect())
}

fn clamp(n: f64, min: usize, max: usize) -> usize {
    (n.floor() as i64).clamp(min as i64, max as i64) as usize
}

/// Uniform in [0, max): `gen_range` rejects, so there is no modulo bias.
fn pick(max: usize) -> usize {
    OsRng.gen_range(0..max)
}

fn pools(o: &Options) -> Vec<Vec<char>> {
    [(o.lowercase, LOWER), (o.uppercase, UPPER), (o.digits, DIGITS), (o.symbols, SYMBOLS)]
        .iter()
        .filter(|(on, _)| *on)
        .map(|(_, set)| set.chars().filter(|c| !o.exclude_ambiguous || !AMBIGUOUS.contains(*c)).collect())
        .collect()
}

pub fn generate(o: &Options) -> Result<String, &'static str> {
    match o.mode.as_str() {
        "passphrase" => {
            let count = clamp(o.words, 3, 12);
            let list = words();
            let mut out: Vec<String> = (0..count)
                .map(|_| {
                    let w = list[pick(list.len())];
                    if o.capitalize { w[..1].to_uppercase() + &w[1..] } else { w.to_string() }
                })
                .collect();
            if o.include_number {
                let i = pick(count);
                out[i].push_str(&pick(10).to_string());
            }
            Ok(out.join(if SEPARATORS.contains(&o.separator.as_str()) { &o.separator } else { "-" }))
        }
        "pin" => {
            let length = clamp(o.pin_length, 4, 12);
            loop {
                let out: String = (0..length).map(|_| char::from(b'0' + pick(10) as u8)).collect();
                if !weak_pin(&out) {
                    return Ok(out);
                }
            }
        }
        _ => {
            let sets = pools(o);
            if sets.is_empty() {
                return Err("Select at least one character set");
            }
            let all: Vec<char> = sets.concat();
            // One from every selected set, the rest from all of them, then a shuffle.
            let mut out: Vec<char> = sets.iter().map(|s| s[pick(s.len())]).collect();
            while out.len() < clamp(o.length, 8, 128) {
                out.push(all[pick(all.len())]);
            }
            for i in (1..out.len()).rev() {
                out.swap(i, pick(i + 1));
            }
            Ok(out.into_iter().collect())
        }
    }
}

pub fn entropy(o: &Options) -> i64 {
    let bits = match o.mode.as_str() {
        "passphrase" => {
            let count = clamp(o.words, 3, 12) as f64;
            count * (words().len() as f64).log2() + if o.include_number { (10.0 * count).log2() } else { 0.0 }
        }
        "pin" => clamp(o.pin_length, 4, 12) as f64 * 10f64.log2(),
        _ => match pools(o).concat().len() {
            0 => 0.0,
            n => clamp(o.length, 8, 128) as f64 * (n as f64).log2(),
        },
    };
    bits.round() as i64
}

fn obvious_pin(pin: &str) -> bool {
    let d: Vec<i32> = pin.bytes().map(|b| b as i32 - 48).collect();
    if d.len() < 2 {
        return false;
    }
    if d.iter().all(|x| *x == d[0]) {
        return true;
    }
    let step = d[1] - d[0];
    (step.abs() == 1 && d.windows(2).all(|w| w[1] - w[0] == step)) || (pin.len() % 2 == 0 && pin == pin[..2].repeat(pin.len() / 2))
}

/// PINs an attacker would try first: patterns, popular picks, years, and repeated halves.
pub fn weak_pin(pin: &str) -> bool {
    let half = &pin[..pin.len() / 2];
    obvious_pin(pin)
        || COMMON_PINS.contains(&pin)
        || (pin.len() == 4 && (pin.starts_with("19") || pin.starts_with("20")))
        || (pin.len() % 2 == 0 && !pin.is_empty() && half.repeat(2) == pin)
}

/// web/shared/credential.ts pinProblem.
pub fn pin_problem(pin: &str, length: usize) -> Option<String> {
    if !pin.bytes().all(|b| b.is_ascii_digit()) {
        return Some("Digits only".into());
    }
    if pin.len() != length {
        return Some(format!("Enter {length} digits"));
    }
    weak_pin(pin).then(|| "Too easy to guess: avoid patterns, repeats and years".into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn random_has_every_set_and_the_right_length() {
        for _ in 0..200 {
            let p = generate(&Options { length: 8.0, exclude_ambiguous: true, ..Default::default() }).unwrap();
            assert_eq!(p.chars().count(), 8);
            for set in [LOWER, UPPER, DIGITS, SYMBOLS] {
                assert!(p.chars().any(|c| set.contains(c)), "{p}");
            }
            assert!(!p.chars().any(|c| AMBIGUOUS.contains(c)), "{p}");
        }
        let none = Options { lowercase: false, uppercase: false, digits: false, symbols: false, ..Default::default() };
        assert!(generate(&none).is_err());
        assert_eq!(entropy(&none), 0);
    }

    #[test]
    fn passphrases_and_pins() {
        assert_eq!(words().len(), 7776);
        let p = generate(&Options { mode: "passphrase".into(), separator: " ".into(), words: 4.0, ..Default::default() }).unwrap();
        assert_eq!(p.split(' ').count(), 4);
        assert_eq!(p.chars().filter(|c| c.is_ascii_digit()).count(), 1);
        for _ in 0..500 {
            assert!(!weak_pin(&generate(&Options { mode: "pin".into(), pin_length: 4.0, ..Default::default() }).unwrap()));
        }
    }

    #[test]
    fn matches_the_web_rules() {
        // Values from web/shared/generator.ts.
        assert_eq!(entropy(&Options::default()), 130);
        assert_eq!(entropy(&Options { mode: "passphrase".into(), ..Default::default() }), 70);
        assert_eq!(entropy(&Options { mode: "pin".into(), ..Default::default() }), 20);
        for weak in ["1111", "1234", "9876", "1212", "1987", "2024", "2580", "123123"] {
            assert!(weak_pin(weak), "{weak}");
        }
        for fine in ["8305", "4927", "830517"] {
            assert!(!weak_pin(fine), "{fine}");
        }
        assert_eq!(pin_problem("12a4", 4).as_deref(), Some("Digits only"));
        assert_eq!(pin_problem("123", 4).as_deref(), Some("Enter 4 digits"));
        assert_eq!(pin_problem("8305", 4), None);
    }
}
