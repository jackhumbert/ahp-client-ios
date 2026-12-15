#!/usr/bin/env bash
# Builds Release, signs it with your Personal Team and installs it on an
# iPhone over Wi-Fi (or USB) with Xcode's command-line tools. Rerun before a
# free team's 7-day profile expires; app data is kept.
#
# It builds for the named device, not generic iOS: a free team only registers a
# device (and so can only make a profile) when building for that device.
# Each run sets the app's cached profiles aside first, so every install gets a
# fresh 7-day profile, and puts them back if the build fails.
#
#   TEAM    team ID (default GP5PTJVBS7)
#   DEVICE  name or UDID from `xcrun devicectl list devices` (default Nathan)
set -euo pipefail
cd "$(dirname "$0")/.."

TEAM="${TEAM:-GP5PTJVBS7}"
DEVICE="${DEVICE:-Nathan}"

# Move this app's cached profiles aside so Xcode fetches fresh ones: otherwise
# it reuses a still-valid profile and the 7-day expiry never moves. They are
# put back if the build fails, so a failed run (Xcode's account session gone,
# the phone off the network) never leaves the Mac with no profile at all.
PROFILES="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
STASH=$(mktemp -d)
BUILD_LOG=$(mktemp)
for f in "$PROFILES"/*.mobileprovision; do
    [ -f "$f" ] || continue
    id=$(security cms -D -i "$f" 2>/dev/null | plutil -extract Entitlements.application-identifier raw -o - - 2>/dev/null || true)
    case "$id" in "$TEAM.com.jhumbert.agent-host-client"*) mv "$f" "$STASH/" ;; esac
done
build_failed() {
    mv "$STASH"/*.mobileprovision "$PROFILES/" 2>/dev/null || true
    if grep -q "No Accounts" "$BUILD_LOG"; then
        echo "Xcode has dropped its Apple ID session. Open Xcode → Settings → Accounts" >&2
        echo "(no need to sign in again: showing the page reloads it), then rerun." >&2
    fi
    rm -rf "$STASH" "$BUILD_LOG"
    exit 1
}

if ! xcodebuild -project AHPApp.xcodeproj -scheme AHPApp -configuration Release \
    -destination "platform=iOS,name=$DEVICE" -derivedDataPath build/device \
    AHP_DEVELOPMENT_TEAM="$TEAM" \
    -allowProvisioningUpdates -allowProvisioningDeviceRegistration -quiet build 2>&1 | tee "$BUILD_LOG"; then
    build_failed
fi
rm -rf "$STASH" "$BUILD_LOG"
xcrun devicectl device install app --device "$DEVICE" build/device/Build/Products/Release-iphoneos/AHPApp.app
APP=build/device/Build/Products/Release-iphoneos/AHPApp.app
shopt -s nullglob
for p in "$APP/embedded.mobileprovision" "$APP"/PlugIns/*.appex/embedded.mobileprovision; do
    exp=$(security cms -D -i "$p" | plutil -extract ExpirationDate raw -o - -)
    echo "Profile for $(basename "$(dirname "$p")") expires $(date -j -f %Y-%m-%dT%H:%M:%SZ -u "$exp" +%s | xargs -I{} date -r {} '+%a %b %-d %-I:%M %p')"
done
