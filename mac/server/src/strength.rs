//! Password strength (zxcvbn), as web/server/strength.ts reports it.

use serde::Serialize;

#[derive(Serialize, Clone, Debug)]
#[serde(rename_all = "camelCase")]
pub struct StrengthResult {
    pub score: u8,
    pub guesses_log10: f64,
    pub crack_time: String,
    pub warning: Option<String>,
    pub suggestions: Vec<String>,
}

/// zxcvbn's cost grows with length; only the first 100 characters are analysed.
const MAX_ANALYSED: usize = 100;

pub fn check_strength(password: &str, user_inputs: &[String]) -> StrengthResult {
    if password.is_empty() {
        return StrengthResult { score: 0, guesses_log10: 0.0, crack_time: "instantly".into(), warning: None, suggestions: vec![] };
    }
    let text = crate::util::js_slice(password, MAX_ANALYSED);
    let inputs: Vec<&str> = user_inputs.iter().filter(|s| !s.is_empty()).take(10).map(|s| s.as_str()).collect();
    let r = zxcvbn::zxcvbn(&text, &inputs);
    let feedback = r.feedback();
    StrengthResult {
        score: r.score() as u8,
        guesses_log10: (r.guesses_log10() * 10.0).round() / 10.0,
        crack_time: r.crack_times().offline_slow_hashing_1e4_per_second().to_string(),
        warning: feedback.and_then(|f| f.warning()).map(|w| w.to_string()),
        suggestions: feedback.map(|f| f.suggestions().iter().map(|s| s.to_string()).collect()).unwrap_or_default(),
    }
}
