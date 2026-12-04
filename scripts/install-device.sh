#!/usr/bin/env bash
# Builds Release, signs it with your Personal Team and installs it on an
# iPhone over Wi-Fi (or USB) with Xcode's command-line tools. Rerun before a
# free team's 7-day profile expires; app data is kept.
#
# It builds for the named device, not generic iOS: a free team only registers a
# device (and so can only make a profile) when building for that device.
# Each run deletes the app's cached profiles first, so every install gets a
# fresh 7-day profile.
#
#   TEAM    team ID (default GP5PTJVBS7)
#   DEVICE  name or UDID from `xcrun devicectl list devices` (default Nathan)
set -euo pipefail
cd "$(dirname "$0")/.."

TEAM="${TEAM:-GP5PTJVBS7}"
DEVICE="${DEVICE:-Nathan}"

# Drop this app's cached profiles so Xcode fetches fresh ones: otherwise it
# reuses a still-valid profile and the 7-day expiry never moves.
PROFILES="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
for f in "$PROFILES"/*.mobileprovision; do
    [ -f "$f" ] || continue
    id=$(security cms -D -i "$f" 2>/dev/null | plutil -extract Entitlements.application-identifier raw -o - - 2>/dev/null || true)
    case "$id" in "$TEAM.com.jhumbert.agent-host-client"*) rm -f "$f" ;; esac
done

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
