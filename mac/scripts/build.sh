#!/bin/sh
# Build Keys.app: the Rust core, the Swift app around it, then the bundle, signed for this Mac.
#
#   scripts/build.sh          build into build/Keys.app
#   scripts/build.sh --open   …and open it
#
# The app and the web server (web/) read the same database and both answer the browser extension on
# port 5174, so run one at a time.
# KEYS_VERSION, KEYS_BUNDLE_ID, KEYS_SIGN_ID (default: ad hoc), KEYS_UPDATE_URL and KEYS_UPDATE_KEY
# override the defaults.
#
# With an Apple Developer account (see README.md):
#   KEYS_SIGN_ID             "Developer ID Application: …": signs the way notarization needs
#   KEYS_PROFILE             the app's provisioning profile, needed with the next one
#   KEYS_AUTOFILL_PROFILE    the AutoFill extension's profile: adds Keys to Safari and other apps
set -e
cd "$(dirname "$0")/.."
version=${KEYS_VERSION:-$(tr -d '[:space:]' < VERSION)}
id=${KEYS_BUNDLE_ID:-app.keys.native}
url=${KEYS_UPDATE_URL-https://github.com/sleepinstead/Keys/releases/download/mac-latest/latest.json}
key=${KEYS_UPDATE_KEY-dW50cnVzdGVkIGNvbW1lbnQ6IG1pbmlzaWduIHB1YmxpYyBrZXk6IDVGREE3M0Q5QzQxNkM0NDcKUldSSHhCYkUyWFBhWDNHajkyeHNTQWh0WmNVYTBNSFZTZFZzc0VxNW8wa3c1T29pZGJIVTJnc2IK}
export MACOSX_DEPLOYMENT_TARGET=14.0

cargo build --release -p keys-core
# SwiftPM doesn't see changes in the static library, so make it link again.
rm -f .build/release/Keys
swift build -c release --product Keys

app=build/Keys.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp .build/release/Keys "$app/Contents/MacOS/Keys"
strip -x "$app/Contents/MacOS/Keys"
cp -R .build/release/Keys_KeysUI.bundle "$app/Contents/Resources/"
cp icons/icon.icns "$app/Contents/Resources/icon.icns"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleDisplayName</key><string>Keys</string>
  <key>CFBundleExecutable</key><string>Keys</string>
  <key>CFBundleIconFile</key><string>icon</string>
  <key>CFBundleIdentifier</key><string>$id</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>Keys</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$version</string>
  <key>KeysUpdateKey</key><string>$key</string>
  <key>KeysUpdateURL</key><string>$url</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST
plutil -lint -s "$app/Contents/Info.plist"

# Ad hoc by default. A real identity also gets the hardened runtime and a timestamp, for notarization.
sign() { if [ "$KEYS_SIGN_ID" ]; then codesign --force --options runtime --timestamp --sign "$KEYS_SIGN_ID" "$@"; else codesign --force --sign - "$@"; fi; }
if [ "$KEYS_AUTOFILL_PROFILE" ]; then
  [ "$KEYS_SIGN_ID" ] && [ "$KEYS_PROFILE" ] || { echo "KEYS_AUTOFILL_PROFILE needs KEYS_SIGN_ID and KEYS_PROFILE too"; exit 1; }
  scripts/autofill.sh "$app" "$id" "$version"
  cp "$KEYS_PROFILE" "$app/Contents/embedded.provisionprofile"
  cp "$KEYS_AUTOFILL_PROFILE" "$app/Contents/PlugIns/AutoFill.appex/Contents/embedded.provisionprofile"
  sign --entitlements build/autofill.entitlements "$app/Contents/PlugIns/AutoFill.appex"
  sign --entitlements build/app.entitlements "$app"
else
  sign "$app"
fi
codesign --verify --strict "$app"
echo "Built $app ($version, $(du -sh "$app" | cut -f1 | tr -d ' '))"
if [ "$1" = "--open" ]; then open "$app"; fi
