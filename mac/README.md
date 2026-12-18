# Keys for Mac

The Keys web interface (`../web/src`, unchanged) in a native Tauri window, with the vault server
rewritten in Rust. It opens the same database as the web app
(`~/Library/Application Support/Keys/Keys.sqlite`, or the file `location.json` points to), and the
Chrome extension in `../ext` connects to it exactly as it does to the Node server.

## How it fits together

The app starts a Rust HTTP server on `127.0.0.1:5174` (the same port, routes, guards and JSON as
`web/server`) and the window loads the UI from it. Keeping the HTTP API, rather than Tauri commands
behind an adapter in `api.ts`, means `web/` and `ext/` need no changes and the browser extension
keeps working. The UI is embedded in the binary from `../web/dist` at build time.

- `server/`: the `keys-server` crate, a port of `web/server`: Argon2id KEK → random DEK, AES-256-GCM
  per entry and category with AAD = row id (the `vaultx:*` labels are unchanged), SQLite storage,
  `location.json`, settings, session and idle auto-lock, PIN quick unlock, automatic unlock, audit
  (zxcvbn, Have I Been Pwned range API), import/export, sharing (presence markers, conflict copies),
  website icons, and the browser-extension API (pairing, HMAC-signed requests). Also a headless
  `keys-server` binary for testing.
- `src-tauri/`: the `keys-mac` app: binds 127.0.0.1:5174, runs the server, opens the window.
- `icons/appicon.png`: source of the app icon (`npm run icons` regenerates `src-tauri/icons`).

## Commands (run in `mac/`)

Needs Rust (stable), Node 24.7+ (to build the UI) and Xcode command-line tools.

```bash
npm install
```

```bash
npm run build
```

Builds `../web/dist`, then `target/release/bundle/macos/Keys.app`.

```bash
npm test
```

Runs the Rust tests, including opening and editing `server/tests/fixtures/web-vault.sqlite`, a vault
made by the Node server (`server/tests/make-fixture.sh` rebuilds it).

`KEYS_PORT` changes the port. The app and `npm start` in `web/` can't both run on the same port; the
app says so if the port is taken. To try it without touching your real vault:

```bash
HOME=$(mktemp -d) KEYS_PORT=5190 target/release/bundle/macos/Keys.app/Contents/MacOS/keys-mac
```

## Updates

About 4 seconds after Keys opens, it checks the update feed on GitHub (release `mac-latest`, asset
`latest.json`). If there's a newer version it downloads it in the background and checks its
signature against the public key in `src-tauri/tauri.conf.json`. Then a toast offers it:

- **Install**: replaces the app and restarts (the vault locks, as on any restart).
- **Not now**: hides the toast. The update installs by itself when you quit Keys, so the next
  launch is the new version.
- **Skip**: never offers that version again. Settings → Updates → Check for updates brings it back.

It checks again every 6 hours while nothing is waiting. The browser version (`web/`) shows none of
this: its server has no updater.

### Publishing a version

1. Once: generate the signing key, keep the private key safe, and add it to GitHub.

   ```bash
   npx tauri signer generate -w ~/.tauri/keys.key
   ```

   Put the public key (`~/.tauri/keys.key.pub`) in `src-tauri/tauri.conf.json` →
   `plugins.updater.pubkey`, and the private key and its password in the repository's secrets as
   `TAURI_SIGNING_PRIVATE_KEY` and `TAURI_SIGNING_PRIVATE_KEY_PASSWORD`.
2. Each release: push a tag. The tag is the version.

   ```bash
   git tag mac-v0.4.0 && git push origin mac-v0.4.0
   ```

   `.github/workflows/mac-release.yml` builds a universal `Keys.app`, signs it, creates the release
   `mac-v0.4.0` (with a zip for first-time downloads) and updates `latest.json` in `mac-latest`.

Local builds without the private key: `npm run build:local` (no update files; updates are off when
`pubkey` is empty).

The app isn't signed with an Apple Developer ID, so the first download from the browser needs
right-click → Open. Updates installed by the app itself aren't affected.

## Differences from the Node server

- Password strength uses the Rust `zxcvbn` crate; scores and crack-time wording can differ slightly
  from `@zxcvbn-ts`.
- Mac only for now (file-permission and stat calls are Unix; the file dialog uses AppleScript).
