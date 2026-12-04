#!/usr/bin/env bash
# Builds Release, signs it with your Personal Team and installs it on an
# iPhone over Wi-Fi (or USB) with Xcode's command-line tools. Rerun before a
# free team's 7-day profile expires; app data is kept.
#
# It builds for the named device, not generic iOS: a free team only registers a
# device (and so can only make a profile) when building for that device.
# Re-running while the old profile is still valid reuses it, so the expiry
# printed at the end does not move until that profile has run out.
#
#   TEAM    team ID (default GP5PTJVBS7)
#   DEVICE  name or UDID from `xcrun devicectl list devices` (default Nathan)
set -euo pipefail
cd "$(dirname "$0")/.."

TEAM="${TEAM:-GP5PTJVBS7}"
DEVICE="${DEVICE:-Nathan}"

xcodebuild -project AHPApp.xcodeproj -scheme AHPApp -configuration Release \
    -destination "platform=iOS,name=$DEVICE" -derivedDataPath build/device \
    AHP_DEVELOPMENT_TEAM="$TEAM" \
    -allowProvisioningUpdates -allowProvisioningDeviceRegistration -quiet build
xcrun devicectl device install app --device "$DEVICE" build/device/Build/Products/Release-iphoneos/AHPApp.app
APP=build/device/Build/Products/Release-iphoneos/AHPApp.app
shopt -s nullglob
for p in "$APP/embedded.mobileprovision" "$APP"/PlugIns/*.appex/embedded.mobileprovision; do
    exp=$(security cms -D -i "$p" | plutil -extract ExpirationDate raw -o - -)
    echo "Profile for $(basename "$(dirname "$p")") expires $(date -j -f %Y-%m-%dT%H:%M:%SZ -u "$exp" +%s | xargs -I{} date -r {} '+%a %b %-d %-I:%M %p')"
done
