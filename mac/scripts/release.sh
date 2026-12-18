#!/bin/sh
# Build a signed release of Keys for Mac and (with --publish) put it on GitHub Releases.
#
#   scripts/release.sh NOTES.md            build + stage the files in release/v<version>/
#   scripts/release.sh NOTES.md --publish  …and create the GitHub release mac-v<version>
#
# The version comes from src-tauri/tauri.conf.json. Each release gets:
#   Keys-<version>-mac.zip  the app, for a first install from the browser
#   Keys.app.tar.gz         the signed bundle the in-app updater installs
#   latest.json             the update feed (version, notes, signature, download URL)
# Publishing also copies latest.json to the release `mac-latest`, which every Keys app checks.
#
# Needs the updater private key: ~/.tauri/keys-updater.key (or KEYS_SIGNING_KEY, with
# KEYS_SIGNING_KEY_PASSWORD if it has one). Never commit that key; without it no update can be signed.
set -e
cd "$(dirname "$0")/.."
notes=${1:?usage: scripts/release.sh NOTES.md [--publish]}
publish=$2
repo=${KEYS_RELEASE_REPO:-sleepinstead/Keys}
version=$(node -p "require('./src-tauri/tauri.conf.json').version")
key=${KEYS_SIGNING_KEY:-$HOME/.tauri/keys-updater.key}
[ -f "$key" ] || { echo "No signing key at $key"; exit 1; }

npm run ui
TAURI_SIGNING_PRIVATE_KEY=$(cat "$key") TAURI_SIGNING_PRIVATE_KEY_PASSWORD=${KEYS_SIGNING_KEY_PASSWORD:-} \
  npx tauri build --bundles app

bundle=target/release/bundle/macos
out=release/v$version
rm -rf "$out" && mkdir -p "$out"
cp "$bundle/Keys.app.tar.gz" "$out/"
ditto -c -k --keepParent "$bundle/Keys.app" "$out/Keys-$version-mac.zip"
node -e '
  const fs = require("fs");
  const [out, version, notes, repo, bundle] = process.argv.slice(1);
  const signature = fs.readFileSync(`${bundle}/Keys.app.tar.gz.sig`, "utf8").trim();
  const url = `https://github.com/${repo}/releases/download/mac-v${version}/Keys.app.tar.gz`;
  const manifest = {
    version,
    notes: fs.readFileSync(notes, "utf8").trim(),
    pub_date: new Date().toISOString(),
    platforms: { "darwin-aarch64": { signature, url } },
  };
  fs.writeFileSync(`${out}/latest.json`, JSON.stringify(manifest, null, 2) + "\n");
' "$out" "$version" "$notes" "$repo" "$bundle"
echo "Staged $out:"; ls -la "$out"

if [ "$publish" = "--publish" ]; then
  gh release create "mac-v$version" "$out/Keys-$version-mac.zip" "$out/Keys.app.tar.gz" "$out/latest.json" \
    --repo "$repo" --title "Keys for Mac $version" --notes-file "$notes" --latest=false
  gh release view mac-latest --repo "$repo" >/dev/null 2>&1 || \
    gh release create mac-latest --repo "$repo" --title "Keys for Mac: update feed" --latest=false \
      --notes "Keys for Mac reads latest.json here to find updates. Downloads are in the mac-v* releases."
  gh release upload mac-latest "$out/latest.json" --repo "$repo" --clobber
fi
