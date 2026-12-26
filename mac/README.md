# Keys for Mac

The Keys app for macOS: a Swift interface (SwiftUI, with AppKit underneath) around a vault core in
Rust. There is no web view. It opens the same database
(`~/Library/Application Support/Keys/Keys.sqlite`, or the file `location.json` points to), and the
Chrome extension in `../ext` connects to it as before.

`../web/src` is the reference for every pixel, timing and behaviour.
[PARITY.md](PARITY.md) lists each part, how it was checked, and what differs.

## Commands (run in `mac/`)

Needs Xcode 16 or later and Rust (stable).

```bash
scripts/build.sh --open
```

Builds the Rust core, the Swift app and `build/Keys.app`, signs it for this Mac, and opens it. The
app and the web server in `../web` both use port 5174 for the extension, so run one at a time.

To try it without touching your real vault:

```bash
HOME=$(mktemp -d) KEYS_PORT=5570 build/Keys.app/Contents/MacOS/Keys
```

Tests (the Swift ones link the core, so build it first):

```bash
cargo test
```

```bash
cargo build --release -p keys-core && swift test
```

## How it fits together

- `server/`: the `keys-server` crate, a port of `../web/server`: encryption, storage, import and export,
  sharing and the browser-extension API. Also a headless `keys-server` binary for testing.
- `core/`: a static library around `server/`. Swift calls it in process through a small C interface
  (`Sources/CKeys`): the same routes and JSON as the HTTP API, without a socket. It also holds the
  updater and the listener on `127.0.0.1:5174`, which serves only the extension API and a small
  "Connect in Keys" page.
- `Sources/KeysUI/Foundation`: colours, fonts, motion, focus, keyboard and layers.
- `Sources/KeysUI/Components`: buttons, fields, menus, selects, dialogs, tooltips. Base UI is a React
  library and can't run here, so its parts are the behaviour spec: each one the original imports has a
  native version with the same states, focus handling, keys and ways to dismiss it.
- `Sources/KeysUI/Screens`, `Model`, `App`: the screens, their state, and the window, menus and lifecycle.
- `scripts/assets.mjs` (needs Node) regenerates `Resources/` (icons, icon set, logo, fonts) from `../web`.

## Comparing with the original

A debug build with `KEYS_AUDIT=1` can run a script of clicks, keys and screenshots in a window behind
yours, with a private clipboard. `audit/refshot.swift` runs the same script against the original in a
WKWebView. Release builds leave this out.

```bash
KEYS_AUDIT=1 swift build
```

```bash
HOME=$SCRATCH CFFIXED_USER_HOME=$SCRATCH KEYS_PORT=5571 KEYS_AUDIT_SCRIPT=script.txt KEYS_AUDIT_OUT=out .build/debug/Keys
```

`audit/seed.mjs PORT` fills a scratch `keys-server` with the sample vault. A script looks like this:

```
type correct horse battery staple 42
key enter
until New
click Generator
shot generator
```

`KEYS_AUDIT_SIZE=1440x900`, `KEYS_AUDIT_THEME=dark` and `KEYS_AUDIT_REDUCED=1` (reduced motion) set
the conditions. The commands are in `Sources/KeysUI/App/Audit.swift`.

## Updates

About 4 seconds after Keys opens, and every 6 hours after that, it checks the update feed on GitHub
(release `mac-latest`, asset `latest.json`). If there's a newer version it downloads it in the
background, checks its signature against the public key in `scripts/build.sh`, and offers it:

- **Restart**: replaces the app and reopens it (the vault locks, as on any restart).
- **Later**: hides the card. The update installs by itself when you quit Keys.
- **Skip**: never offers that version again. Settings → Updates → Check for updates brings it back.

### Publishing a version

Releases are built, signed and published from this Mac (Apple silicon only). The signing key is
`~/.tauri/keys-updater.key`; never commit it. Lose it, and installed apps can't be updated any more.

1. Raise the number in `VERSION`, commit, and push to `main`. Write the notes in a file outside the repo.
2. Build, sign and publish:

   ```bash
   scripts/release.sh notes.md --publish
   ```

   This creates the GitHub release `mac-v<version>` (with a zip for first installs), then updates the
   feed that every Keys app checks. Without `--publish` it only stages the files in `release/v<version>/`.

The app isn't signed with an Apple Developer ID, so macOS blocks the first launch of a downloaded copy:
allow it in System Settings → Privacy & Security. Updates installed by the app itself aren't affected.

## Signing with an Apple Developer account

Both parts need a paid Apple Developer account. The scripts are ready but have never run against one.

**No warning on first launch (notarization).** Create a "Developer ID Application" certificate in Xcode
(Settings → Accounts → Manage Certificates), then save the login for Apple's checker once:

```bash
xcrun notarytool store-credentials keys-notary
```

and publish with both names set:

```bash
KEYS_SIGN_ID="Developer ID Application: …" KEYS_NOTARY_PROFILE=keys-notary scripts/release.sh notes.md --publish
```

**Filling in Safari and other apps (macOS AutoFill).** `autofill/` is an AutoFill extension for logins and
two-factor codes (not passkeys). It asks the running Keys app, like the browser extension does. macOS only
runs it with Apple's permission:

1. On developer.apple.com, register `app.keys.native` and `app.keys.native.autofill`, both with the
   capability "AutoFill Credential Provider".
2. Make a Developer ID provisioning profile for each. If that capability isn't offered for Developer ID,
   Apple allows it only for Mac App Store or development builds.
3. Add `KEYS_PROFILE=…` and `KEYS_AUTOFILL_PROFILE=…` (the two files) to the command above.
4. Turn Keys on in System Settings → General → AutoFill & Passwords, and enter the code it shows in
   Keys → Settings → Browser extension → Connect.
