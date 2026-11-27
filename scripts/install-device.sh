#!/usr/bin/env bash
# Builds Release, signs it with your Personal Team and installs it on an
# iPhone over Wi-Fi (or USB) with Xcode's command-line tools. Rerun before a
# free team's 7-day profile expires; app data is kept.
#
#   TEAM    team ID (default GP5PTJVBS7)
#   DEVICE  name or UDID from `xcrun devicectl list devices` (default Nathan)
set -euo pipefail
cd "$(dirname "$0")/.."

TEAM="${TEAM:-GP5PTJVBS7}"
DEVICE="${DEVICE:-Nathan}"

xcodebuild -project AHPApp.xcodeproj -scheme AHPApp -configuration Release \
    -destination generic/platform=iOS -derivedDataPath build/device \
    AHP_DEVELOPMENT_TEAM="$TEAM" \
    -allowProvisioningUpdates -allowProvisioningDeviceRegistration -quiet build
xcrun devicectl device install app --device "$DEVICE" build/device/Build/Products/Release-iphoneos/AHPApp.app
