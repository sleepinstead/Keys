//! Signs a release and prints its update feed (latest.json). scripts/release.sh runs this.
//!
//!   feed ARCHIVE VERSION NOTES_FILE DOWNLOAD_URL PUBLIC_KEY > latest.json
//!
//! KEYS_SIGNING_KEY is the private key's file, KEYS_SIGNING_KEY_PASSWORD its password, if it has one.
//! The result is checked with the app's own code, so a feed the app would refuse is never printed.
use base64::{engine::general_purpose::STANDARD, Engine};
use minisign::SecretKeyBox;
use std::{env, error::Error, fs, io::Cursor};

fn main() -> Result<(), Box<dyn Error>> {
    let args: Vec<String> = env::args().skip(1).collect();
    let [archive, version, notes, url, public] = args.as_slice() else {
        return Err("usage: feed ARCHIVE VERSION NOTES_FILE DOWNLOAD_URL PUBLIC_KEY".into());
    };
    let bytes = fs::read(archive)?;
    let secret = String::from_utf8(STANDARD.decode(fs::read_to_string(env::var("KEYS_SIGNING_KEY")?)?.trim())?)?;
    let secret = SecretKeyBox::from_string(&secret)?.into_secret_key(Some(env::var("KEYS_SIGNING_KEY_PASSWORD").unwrap_or_default()))?;
    let now = chrono::Utc::now();
    let comment = format!("timestamp:{}\tfile:Keys.app.tar.gz\tversion:{version}", now.timestamp());
    let signed = minisign::sign(None, &secret, Cursor::new(&bytes), Some(&comment), Some("signature from Keys"))?;
    let signature = STANDARD.encode(signed.to_string());
    keys_core::updates::verify(&bytes, &signature, public, version)?;
    let feed = serde_json::json!({
        "version": version,
        "notes": fs::read_to_string(notes)?.trim(),
        "pub_date": now.to_rfc3339_opts(chrono::SecondsFormat::Secs, true),
        "platforms": { "darwin-aarch64": { "signature": signature, "url": url } },
    });
    println!("{}", serde_json::to_string_pretty(&feed)?);
    Ok(())
}
