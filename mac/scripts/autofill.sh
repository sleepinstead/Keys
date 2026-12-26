#!/bin/sh
# Builds the AutoFill extension into an app bundle: autofill.sh APP APP_ID VERSION
# build.sh runs this, then signs. Writes the entitlements for both to build/.
set -e
cd "$(dirname "$0")/.."
app=$1 id=$2.autofill version=$3
x="$app/Contents/PlugIns/AutoFill.appex/Contents"
mkdir -p "$x/MacOS"
xcrun swiftc -O -swift-version 5 -parse-as-library -application-extension -module-name AutoFill \
  -target arm64-apple-macosx14.0 -Xlinker -e -Xlinker _NSExtensionMain autofill/*.swift -o "$x/MacOS/AutoFill"
cat > "$x/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDisplayName</key><string>Keys</string>
  <key>CFBundleExecutable</key><string>AutoFill</string>
  <key>CFBundleIdentifier</key><string>$id</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>Keys</string>
  <key>CFBundlePackageType</key><string>XPC!</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$version</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
  <key>NSExtension</key>
  <dict>
    <key>NSExtensionPointIdentifier</key><string>com.apple.authentication-services-credential-provider-ui</string>
    <key>NSExtensionPrincipalClass</key><string>AutoFill</string>
    <key>NSExtensionAttributes</key>
    <dict>
      <key>ASCredentialProviderExtensionShowsConfigurationUI</key><true/>
      <key>ASCredentialProviderExtensionCapabilities</key>
      <dict>
        <key>ProvidesPasswords</key><true/>
        <key>ProvidesOneTimeCodes</key><true/>
      </dict>
    </dict>
  </dict>
</dict>
</plist>
PLIST

# The team and app names in the entitlements have to match the profiles.
profile() { security cms -D -i "$1" 2>/dev/null | plutil -extract "Entitlements.$2" raw -; }
entitlements() { # FILE PROFILE EXTRA
  cat > "$1" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>com.apple.application-identifier</key><string>$(profile "$2" 'com\.apple\.application-identifier')</string>
  <key>com.apple.developer.team-identifier</key><string>$(profile "$2" 'com\.apple\.developer\.team-identifier')</string>
  <key>com.apple.developer.authentication-services.autofill-credential-provider</key><true/>
$3
</dict>
</plist>
PLIST
  plutil -lint -s "$1"
}
plutil -lint -s "$x/Info.plist"
if [ "$KEYS_AUTOFILL_PROFILE" ]; then
  entitlements build/app.entitlements "$KEYS_PROFILE"
  entitlements build/autofill.entitlements "$KEYS_AUTOFILL_PROFILE" "  <key>com.apple.security.app-sandbox</key><true/>
  <key>com.apple.security.network.client</key><true/>"
fi
