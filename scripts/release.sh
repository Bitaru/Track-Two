#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077

fail() { printf 'release: %s\n' "$*" >&2; exit 1; }
usage() { fail 'usage: bash scripts/release.sh build <version> <positive-build> | notarize <candidate.dmg>'; }

work=$(mktemp -d "${TMPDIR:-/tmp}/track-two-release.XXXXXXXX")
mountpoint="$work/mount"
mounted=0
candidate=''
complete=0
cleanup() {
    if [ "$mounted" -eq 1 ] && ! hdiutil detach "$mountpoint" >/dev/null; then
        printf 'release: could not detach image at %s; temporary files retained\n' "$mountpoint" >&2
    else
        rm -rf "$work"
    fi
    if [ -n "$candidate" ] && [ "$complete" -eq 0 ]; then rm -rf "$candidate"; fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

plist_value() { /usr/libexec/PlistBuddy -c "Print :$2" "$1"; }
verify_signature() {
    local path=$1 details
    codesign --verify --strict --verbose=2 "$path"
    details=$(codesign -dv --verbose=4 "$path" 2>&1)
    printf '%s\n' "$details" | grep -q '^Authority=Developer ID Application:' || fail "not signed with Developer ID Application: $path"
    printf '%s\n' "$details" | grep -q '^Timestamp=' || fail "missing secure timestamp: $path"
}
verify_app() {
    local app=$1 plist="$1/Contents/Info.plist" details entitlements
    [ -d "$app" ] && [ ! -L "$app" ] || fail 'missing application bundle'
    verify_signature "$app"
    details=$(codesign -dv --verbose=4 "$app" 2>&1)
    printf '%s\n' "$details" | grep -q 'flags=.*runtime' || fail 'missing hardened runtime'
    [ "$(plist_value "$plist" CFBundleIdentifier)" = 'com.bitaru.tracktwo' ] || fail 'incorrect bundle identifier'
    [ "$(plist_value "$plist" CFBundleExecutable)" = 'intercom-lab' ] || fail 'incorrect bundle executable'
    [ "$(plist_value "$plist" LSMinimumSystemVersion)" = '14.2' ] || fail 'incorrect minimum macOS version'
    [[ $(plist_value "$plist" CFBundleShortVersionString) =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'invalid application version'
    [[ $(plist_value "$plist" CFBundleVersion) =~ ^[1-9][0-9]*$ ]] || fail 'invalid build number'
    [ "$(plist_value "$plist" CFBundleIconFile)" = 'Intercom.icns' ] && [ -s "$app/Contents/Resources/Intercom.icns" ] || fail 'missing icon'
    for key in NSMicrophoneUsageDescription NSAudioCaptureUsageDescription NSBluetoothAlwaysUsageDescription; do
        [ -n "$(plist_value "$plist" "$key")" ] || fail "missing privacy description: $key"
    done
    lipo -verify_arch arm64 "$app/Contents/MacOS/intercom-lab" || fail 'missing arm64 executable'
    entitlements="$work/entitlements.plist"
    codesign -d --entitlements :- "$app" > "$entitlements" 2>/dev/null
    [ "$(plist_value "$entitlements" com.apple.security.device.audio-input)" = true ] || fail 'missing audio-input entitlement'
}
verify_image() {
    local image=$1 entries
    [ -f "$image" ] && [ ! -L "$image" ] || fail 'candidate image not found'
    verify_signature "$image"
    hdiutil verify "$image" >/dev/null
    hdiutil imageinfo -plist "$image" > "$work/imageinfo.plist"
    [ "$(plist_value "$work/imageinfo.plist" Format)" = UDZO ] || fail 'image must be read-only compressed UDZO'
    mkdir -p "$mountpoint"
    hdiutil attach "$image" -readonly -nobrowse -mountpoint "$mountpoint" >/dev/null
    mounted=1
    entries=$(find "$mountpoint" -mindepth 1 -maxdepth 1 -print | wc -l | tr -d ' ')
    [ "$entries" = 2 ] || fail 'image must contain only the app and Applications link'
    [ -L "$mountpoint/Applications" ] && [ "$(readlink "$mountpoint/Applications")" = /Applications ] || fail 'invalid Applications link'
    verify_app "$mountpoint/Track Two.app"
    hdiutil detach "$mountpoint" >/dev/null
    mounted=0
}

case ${1:-} in
    build)
        [ "$#" -eq 3 ] || usage
        version=$2 build=$3
        [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'version must have three numeric components'
        [[ $build =~ ^[1-9][0-9]*$ ]] || fail 'build must be a positive integer'
        identity=${INTERCOM_SIGN_IDENTITY:-}
        [[ $identity =~ ^[[:xdigit:]]{40}$ ]] || fail 'INTERCOM_SIGN_IDENTITY must be a Developer ID Application certificate SHA1'
        identities=$(security find-identity -v -p codesigning)
        printf '%s\n' "$identities" | grep -iE "^[[:space:]]*[0-9]+\) ${identity} \"Developer ID Application:" >/dev/null || fail 'Developer ID Application identity not found'
        mkdir -p dist
        candidate="$PWD/dist/Track-Two-$version-$build"
        mkdir "$candidate" || { candidate=''; fail 'candidate already exists or cannot be created'; }
        swift build -c release --arch arm64 -Xswiftc -DTRACK_TWO_BETA --product intercom-lab
        bin=$(swift build -c release --arch arm64 -Xswiftc -DTRACK_TWO_BETA --show-bin-path)
        source scripts/bundle.sh
        app="$candidate/Track Two.app"
        stage_bundle "$app" "$bin" "$work/Intercom.iconset"
        plist="$app/Contents/Info.plist"
        /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier com.bitaru.tracktwo' "$plist"
        /usr/libexec/PlistBuddy -c 'Set :LSMinimumSystemVersion 14.2' "$plist"
        /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $build" "$plist"
        /usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string $version" "$plist"
        codesign --force --timestamp --options runtime --sign "$identity" --entitlements Packaging/IntercomLab.entitlements "$app"
        verify_app "$app"
        [ "$(plist_value "$plist" CFBundleShortVersionString)" = "$version" ] && [ "$(plist_value "$plist" CFBundleVersion)" = "$build" ] || fail 'version mismatch'
        mkdir "$work/image"
        cp -R "$app" "$work/image/Track Two.app"
        ln -s /Applications "$work/image/Applications"
        image="$candidate/Track-Two-$version-$build.dmg"
        hdiutil create -quiet -format UDZO -volname 'Track Two' -srcfolder "$work/image" "$image"
        codesign --force --timestamp -s "$identity" -i com.bitaru.tracktwo.dmg "$image"
        verify_image "$image"
        complete=1
        printf '%s\n' "$image"
        ;;
    notarize)
        [ "$#" -eq 2 ] || usage
        profile=${INTERCOM_NOTARY_PROFILE:-}
        [ -n "$profile" ] || fail 'INTERCOM_NOTARY_PROFILE is required'
        image=$2
        verify_image "$image"
        xcrun notarytool submit "$image" --keychain-profile "$profile" --wait --output-format json > "$work/notary.json"
        status=$(plutil -extract status raw -o - "$work/notary.json")
        [ "$status" = Accepted ] || fail "notarization was not accepted: $status"
        xcrun stapler staple "$image"
        xcrun stapler validate "$image"
        verify_image "$image"
        spctl --assess --type open --context context:primary-signature --verbose=2 "$image"
        shasum -a 256 "$image"
        ;;
    *) usage ;;
esac
