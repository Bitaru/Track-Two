#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077

if [[ $# -ne 1 || "$1" != /* || "$1" != *.app ]]; then
    printf 'Usage: DEVELOPMENT_TEAM=... INTERCOM_MAC_DESTINATION_ID=... bash scripts/package-recording.sh ABS_NEW_APP_PATH\n' >&2
    exit 2
fi
: "${DEVELOPMENT_TEAM:?DEVELOPMENT_TEAM is required}"
: "${INTERCOM_MAC_DESTINATION_ID:?INTERCOM_MAC_DESTINATION_ID is required}"
app=$1
if [[ -e "$app" || -L "$app" ]]; then
    printf 'App path already exists: %s\n' "$app" >&2
    exit 1
fi
if [[ ! -d "$(dirname "$app")" ]]; then
    printf 'App parent directory does not exist: %s\n' "$(dirname "$app")" >&2
    exit 1
fi

mkdir -p .local
stage=$(mktemp -d "$PWD/.local/recording-build.XXXXXXXX")
success=0
finish() {
    if [[ $success -eq 1 ]]; then
        rm -rf "$stage"
    else
        printf 'Build evidence retained at %s\n' "$stage" >&2
    fi
}
trap finish EXIT

xcodebuild -project Diagnostics/R32/Probe.xcodeproj -scheme Probe -configuration Debug \
    -destination "platform=macOS,id=$INTERCOM_MAC_DESTINATION_ID" \
    -derivedDataPath "$stage/DerivedData" DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" \
    build > "$stage/build.log" 2>&1
inner="$stage/DerivedData/Build/Products/Debug-iphoneos/Probe.app"
codesign --verify --strict "$inner"
purpose=$(/usr/libexec/PlistBuddy -c 'Print :NSMicrophoneUsageDescription' "$inner/Info.plist")
if [[ -z "$purpose" ]]; then
    printf 'Microphone purpose string is missing or empty\n' >&2
    exit 1
fi

# mkdir claims the new path atomically; it never replaces an existing bundle.
mkdir "$app"
mkdir "$app/Wrapper"
ditto "$inner" "$app/Wrapper/Probe.app"
ln -s Wrapper/Probe.app "$app/WrappedBundle"
codesign --verify --strict "$app/Wrapper/Probe.app"
if [[ $(readlink "$app/WrappedBundle") != Wrapper/Probe.app || ! -d "$app/WrappedBundle" ]]; then
    printf 'WrappedBundle verification failed\n' >&2
    exit 1
fi
success=1
printf '%s\n' "$app"
