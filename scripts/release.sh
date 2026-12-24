#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077

fail() { printf 'release: %s\n' "$*" >&2; exit 1; }
usage() { fail 'usage: bash scripts/release.sh build <version> <build> | notarize <candidate.dmg> | appcast <stapled.dmg> | publish <version> [build]'; }
source scripts/sparkle.sh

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
    grep -q '^Authority=Developer ID Application:' <<< "$details" || fail "not signed with Developer ID Application: $path"
    grep -q '^Timestamp=' <<< "$details" || fail "missing secure timestamp: $path"
}
verify_app() {
    local app=$1 plist="$1/Contents/Info.plist" details entitlements
    [ -d "$app" ] && [ ! -L "$app" ] || fail 'missing application bundle'
    verify_signature "$app"
    verify_sparkle "$app"
    details=$(codesign -dv --verbose=4 "$app" 2>&1)
    grep -q 'flags=.*runtime' <<< "$details" || fail 'missing hardened runtime'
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
installer() {
    uv run --script Packaging/Installer.py "$@"
}
verify_image() {
    local image=$1
    [ -f "$image" ] && [ ! -L "$image" ] || fail 'candidate image not found'
    verify_signature "$image"
    hdiutil verify "$image" >/dev/null
    hdiutil imageinfo -plist "$image" > "$work/imageinfo.plist"
    [ "$(plist_value "$work/imageinfo.plist" Format)" = UDZO ] || fail 'image must be read-only compressed UDZO'
    mkdir -p "$mountpoint"
    hdiutil attach "$image" -readonly -nobrowse -mountpoint "$mountpoint" >/dev/null
    mounted=1
    [ -L "$mountpoint/Applications" ] && [ "$(readlink "$mountpoint/Applications")" = /Applications ] || fail 'invalid Applications link'
    [ "$(GetFileInfo -aC "$mountpoint")" = 1 ] || fail 'volume icon flag is missing'
    installer verify "$mountpoint"
    verify_app "$mountpoint/Track Two.app"
    local plist="$mountpoint/Track Two.app/Contents/Info.plist"
    version=$(plist_value "$plist" CFBundleShortVersionString)
    build=$(plist_value "$plist" CFBundleVersion)
    [ "${image##*/}" = "Track-Two-$version-$build.dmg" ] || fail 'disk image name does not match the signed app'
    hdiutil detach "$mountpoint" >/dev/null
    mounted=0
}

command -v uv >/dev/null || fail 'Install uv to build or verify the Finder disk image.'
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
        prepare_sparkle
        flags=(-c release --arch arm64 -Xswiftc -DTRACK_TWO_BETA -Xswiftc -DTRACK_TWO_UPDATES
               -Xswiftc "-F$sparkle_root" -Xlinker -rpath -Xlinker '@executable_path/../Frameworks')
        swift build "${flags[@]}" --product intercom-lab
        bin=$(swift build "${flags[@]}" --show-bin-path)
        source scripts/bundle.sh
        app="$candidate/Track Two.app"
        stage_bundle "$app" "$bin" "$work/Intercom.iconset"
        plist="$app/Contents/Info.plist"
        stage_track_two_metadata "$app" 'com.bitaru.tracktwo' "$version" "$build"
        embed_sparkle "$app" "$identity"
        codesign --force --timestamp --options runtime --sign "$identity" --entitlements Packaging/IntercomLab.entitlements "$app"
        verify_app "$app"
        [ "$(plist_value "$plist" CFBundleShortVersionString)" = "$version" ] && [ "$(plist_value "$plist" CFBundleVersion)" = "$build" ] || fail 'version mismatch'
        swift Packaging/InstallerBackground.swift "$work"
        image="$candidate/Track-Two-$version-$build.dmg"
        installer build "$app" "$work/background.png" "$image"
        codesign --force --timestamp -s "$identity" -i com.bitaru.tracktwo.dmg "$image"
        verify_image "$image"
        complete=1
        printf '%s\n' "$image"
        ;;
    notarize|appcast)
        [ "$#" -eq 2 ] || usage
        image=$2
        prepare_sparkle
        require_update_key
        if [ "$1" = notarize ]; then
            profile=${INTERCOM_NOTARY_PROFILE:-}
            [ -n "$profile" ] || fail 'INTERCOM_NOTARY_PROFILE is required'
            verify_image "$image"
            xcrun notarytool submit "$image" --keychain-profile "$profile" --wait --output-format json > "$work/notary.json"
            status=$(plutil -extract status raw -o - "$work/notary.json")
            [ "$status" = Accepted ] || fail "notarization was not accepted: $status"
            xcrun stapler staple "$image"
        fi
        xcrun stapler validate "$image"
        verify_image "$image"
        spctl --assess --type open --context context:primary-signature --verbose=2 "$image"
        generate_feed "$image" "$version" "$build" "https://github.com/$updates_repo/releases/download/v$version-$build/"
        shasum -a 256 "$image" "$(dirname "$image")/appcast.xml"
        ;;
    publish)
        [ "$#" -eq 2 ] || [ "$#" -eq 3 ] || usage
        source scripts/publish.sh
        publish_update "$2" "${3:-}"
        ;;
    *) usage ;;
esac
