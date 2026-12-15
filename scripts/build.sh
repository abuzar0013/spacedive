#!/bin/bash
# Builds Spacedive and installs it as /Applications/Spacedive.app.
set -euo pipefail
cd "$(dirname "$0")/.."

name="Spacedive Local Signing"
bundle=com.spacedive.app
target=/Applications/Spacedive.app

swift build -c release
app=.build/Spacedive.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp .build/release/Spacedive "$app/Contents/MacOS/Spacedive"
cp scripts/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cp scripts/Info.plist "$app/Contents/Info.plist"

if security find-identity -p codesigning | grep -q "$name"; then identity="$name"; else identity=-; fi
codesign --force --options runtime --entitlements scripts/Spacedive.entitlements --sign "$identity" "$app"

pkill -x Spacedive && sleep 1 || true
rm -rf "$target"
ditto "$app" "$target"
rm -rf "$app"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$target"

if [ "$identity" = - ]; then
    # An ad-hoc signature is new every time, so the old permissions no longer apply but
    # still look switched on in System Settings. Clear them so macOS asks properly.
    for service in Microphone Accessibility ScreenCapture; do tccutil reset "$service" "$bundle" >/dev/null 2>&1 || true; done
    echo "Installed $target. macOS will ask for its permissions again."
    echo "To avoid that after every build, run scripts/make-signing-cert.sh once."
else
    echo "Installed $target"
fi
