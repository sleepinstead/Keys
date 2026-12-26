#!/bin/sh
# Build a signed release of Keys for Mac and (with --publish) put it on GitHub Releases.
#
#   scripts/release.sh NOTES.md            build + stage the files in release/v<version>/
#   scripts/release.sh NOTES.md --publish  …and create the GitHub release mac-v<version>
#
# The version comes from VERSION. Each release gets:
#   Keys-<version>-mac.zip  the app, for a first install from the browser
#   Keys.app.tar.gz         the signed bundle the app's updater installs
#   latest.json             the update feed (version, notes, signature, download address)
# Publishing also copies latest.json to the release `mac-latest`, which every Keys app checks.
#
# Needs the updater's private key: ~/.tauri/keys-updater.key (or KEYS_SIGNING_KEY, with
# KEYS_SIGNING_KEY_PASSWORD if it has one). Never commit that key; without it no update can be signed.
#
# With an Apple Developer account, KEYS_SIGN_ID and KEYS_NOTARY_PROFILE (a name saved with
# `xcrun notarytool store-credentials`) also notarize the app, so it opens without a warning.
set -e
notes=${1:?usage: scripts/release.sh NOTES.md [--publish]}
[ -f "$notes" ] || { echo "No notes at $notes"; exit 1; }
notes=$(cd "$(dirname "$notes")" && pwd)/$(basename "$notes")
publish=$2
[ -z "$publish" ] || [ "$publish" = "--publish" ] || { echo "Unknown option: $publish"; exit 1; }
cd "$(dirname "$0")/.."
repo=sleepinstead/Keys
version=$(tr -d '[:space:]' < VERSION)
export KEYS_SIGNING_KEY="${KEYS_SIGNING_KEY:-$HOME/.tauri/keys-updater.key}"
[ -f "$KEYS_SIGNING_KEY" ] || { echo "No signing key at $KEYS_SIGNING_KEY"; exit 1; }

if [ "$publish" ]; then
  # What people download must be exactly what's on GitHub, and newer than what they have.
  [ -z "$(git status --porcelain)" ] || { echo "Commit your changes first."; exit 1; }
  git fetch -q origin main
  [ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || { echo "Push this commit to main first."; exit 1; }
  if gh release view "mac-v$version" --repo "$repo" >/dev/null 2>&1; then
    echo "mac-v$version is already published. Raise the number in VERSION."; exit 1
  fi
fi

# Always the shipping app: no overrides left over from testing.
unset KEYS_AUDIT KEYS_VERSION KEYS_BUNDLE_ID KEYS_UPDATE_URL KEYS_UPDATE_KEY
scripts/build.sh
if [ "$KEYS_NOTARY_PROFILE" ]; then
  [ "$KEYS_SIGN_ID" ] || { echo "Notarizing needs KEYS_SIGN_ID"; exit 1; }
  ditto -c -k --keepParent build/Keys.app build/notarize.zip
  xcrun notarytool submit build/notarize.zip --keychain-profile "$KEYS_NOTARY_PROFILE" --wait
  xcrun stapler staple build/Keys.app # fails, and stops the release, if Apple turned it down
  spctl --assess --type execute build/Keys.app
fi
key=$(plutil -extract KeysUpdateKey raw build/Keys.app/Contents/Info.plist)

out=release/v$version
rm -rf "$out" && mkdir -p "$out"
COPYFILE_DISABLE=1 tar -czf "$out/Keys.app.tar.gz" -C build Keys.app
ditto -c -k --keepParent build/Keys.app "$out/Keys-$version-mac.zip"
cargo run -q --release -p keys-core --example feed -- "$out/Keys.app.tar.gz" "$version" "$notes" \
  "https://github.com/$repo/releases/download/mac-v$version/Keys.app.tar.gz" "$key" > "$out/latest.json"
echo "Staged $out:"; ls -l "$out"

if [ "$publish" ]; then
  gh release create "mac-v$version" "$out/Keys-$version-mac.zip" "$out/Keys.app.tar.gz" "$out/latest.json" \
    --repo "$repo" --target "$(git rev-parse HEAD)" --title "Keys for Mac $version" --notes-file "$notes" --latest=false
  # The feed goes last: from here on every app sees the new version.
  gh release view mac-latest --repo "$repo" >/dev/null 2>&1 || \
    gh release create mac-latest --repo "$repo" --target "$(git rev-parse HEAD)" --title "Keys for Mac: update feed" --latest=false \
      --notes "Keys for Mac reads latest.json here to find updates. Downloads are in the mac-v* releases."
  gh release upload mac-latest "$out/latest.json" --repo "$repo" --clobber
fi
