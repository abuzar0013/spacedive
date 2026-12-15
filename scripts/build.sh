#!/bin/bash
# Builds Spacedive and installs it as /Applications/Spacedive.app. Quits a running one.
set -euo pipefail
cd "$(dirname "$0")/.."

app=.build/Spacedive.app
target=/Applications/Spacedive.app

scripts/bundle.sh

# What macOS ties its permissions to.
identity() { codesign -d -r- "$1" 2>/dev/null | grep designated || true; }
before=$(identity "$target")
after=$(identity "$app")

pkill -x Spacedive && sleep 1 || true
rm -rf "$target"
ditto "$app" "$target"
rm -rf "$app"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$target"

echo "Installed $target"
if [ "$before" != "$after" ]; then
    # Permissions given to the app that was there before no longer apply, but still look
    # switched on in System Settings. Clear them so macOS asks properly.
    bundle=$(/usr/libexec/PlistBuddy -c "Print CFBundleIdentifier" scripts/Info.plist)
    for service in Microphone Accessibility ScreenCapture SpeechRecognition; do tccutil reset "$service" "$bundle" >/dev/null 2>&1 || true; done
    echo "macOS will ask for its permissions."
    if [[ "$after" == *cdhash* ]]; then echo "To avoid that after every build, run scripts/make-signing-cert.sh once."; fi
fi
