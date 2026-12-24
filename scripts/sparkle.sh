#!/bin/bash
# Sourced by the release script; the lab build does not use Sparkle.
sparkle_root="$PWD/.build/third-party/Sparkle-2.11.1"
sparkle_account='com.bitaru.tracktwo'
sparkle_public_key='J+B1ZO7ZQsKA5uq6GjwQZAgUFkeWszmf9CbP59KJfAA='
updates_repo='Bitaru/track-two'
update_feed="https://github.com/$updates_repo/releases/latest/download/appcast.xml"

prepare_sparkle() {
    local archive="$sparkle_root/Sparkle.tar.xz" digest
    mkdir -p "$sparkle_root"
    if [ ! -f "$archive" ]; then
        curl --fail --location --proto '=https' --proto-redir '=https' \
            'https://github.com/sparkle-project/Sparkle/releases/download/2.11.1/Sparkle-2.11.1.tar.xz' \
            -o "$work/Sparkle.tar.xz"
        archive="$work/Sparkle.tar.xz"
    fi
    digest=$(shasum -a 256 "$archive")
    [ "${digest%% *}" = 'd1ab0b72bb04127d1bc3c530a65521a69399149c772d18937e4b5a18a73ade98' ] || fail 'Sparkle archive checksum mismatch'
    if [ "$archive" = "$work/Sparkle.tar.xz" ]; then cp "$archive" "$sparkle_root/"; fi
    # Only use the verified archive. Parallel builds never modify each other's tools.
    sparkle_root="$work/sparkle"
    mkdir "$sparkle_root"
    tar -xJf "$archive" -C "$sparkle_root" './Sparkle.framework' './bin' './LICENSE'
}

require_update_key() {
    [ "$("$sparkle_root/bin/generate_keys" --account "$sparkle_account" -p)" = "$sparkle_public_key" ] ||
        fail 'The Track Two update signing key is missing or does not match the app.'
}

generate_feed() {
    local image=$1 version=$2 build=$3 prefix=$4
    local stage="$work/feed" feed="$work/feed/appcast.xml" signature
    mkdir "$stage"
    cp "$image" "$stage/"
    "$sparkle_root/bin/generate_appcast" --account "$sparkle_account" --maximum-deltas 0 \
        --download-url-prefix "$prefix" "$stage"
    "$sparkle_root/bin/sign_update" --account "$sparkle_account" --verify "$feed"
    local item='/rss/channel/item'
    [ "$(xmllint --nonet --xpath "count($item)" "$feed")" = 1 ] &&
        [ "$(xmllint --nonet --xpath "string(/rss/channel/*[local-name()='bundleIdentifier'])" "$feed")" = "$sparkle_account" ] &&
        [ "$(xmllint --nonet --xpath "string($item/*[local-name()='version'])" "$feed")" = "$build" ] &&
        [ "$(xmllint --nonet --xpath "string($item/*[local-name()='shortVersionString'])" "$feed")" = "$version" ] &&
        [ "$(xmllint --nonet --xpath "string($item/enclosure/@url)" "$feed")" = "$prefix${image##*/}" ] &&
        [ "$(xmllint --nonet --xpath "string($item/enclosure/@length)" "$feed")" = "$(stat -f %z "$image")" ] ||
        fail 'The update feed does not match the disk image.'
    signature=$(xmllint --nonet --xpath "string($item/enclosure/@*[local-name()='edSignature'])" "$feed")
    "$sparkle_root/bin/sign_update" --account "$sparkle_account" --verify "$image" "$signature"
    mv "$feed" "$(dirname "$image")/appcast.xml"
}

embed_sparkle() {
    local app=$1 identity=$2 framework="$1/Contents/Frameworks/Sparkle.framework"
    local version="$1/Contents/Frameworks/Sparkle.framework/Versions/B" plist="$1/Contents/Info.plist"
    [ -f "$sparkle_root/LICENSE" ] && [ -d "$sparkle_root/Sparkle.framework" ] || fail 'prepare Sparkle first'
    [ ! -e "$framework" ] && [ ! -L "$framework" ] || fail 'Sparkle framework already exists in app'
    mkdir -p "$app/Contents/Frameworks" "$app/Contents/Resources"
    ditto "$sparkle_root/Sparkle.framework" "$framework"
    cp "$sparkle_root/LICENSE" "$app/Contents/Resources/Sparkle-LICENSE.txt"
    codesign --force --sign "$identity" --options runtime --timestamp "$version/XPCServices/Installer.xpc"
    codesign --force --sign "$identity" --options runtime --timestamp --preserve-metadata=entitlements "$version/XPCServices/Downloader.xpc"
    codesign --force --sign "$identity" --options runtime --timestamp "$version/Autoupdate"
    codesign --force --sign "$identity" --options runtime --timestamp "$version/Updater.app"
    codesign --force --sign "$identity" --options runtime --timestamp "$framework"
    /usr/libexec/PlistBuddy -c "Add :SUFeedURL string $update_feed" \
        -c "Add :SUPublicEDKey string $sparkle_public_key" \
        -c 'Add :SUEnableAutomaticChecks bool true' -c 'Add :SUScheduledCheckInterval integer 86400' \
        -c 'Add :SUAutomaticallyUpdate bool true' -c 'Add :SUVerifyUpdateBeforeExtraction bool true' \
        -c 'Add :SURequireSignedFeed bool true' -c 'Add :SURequireFeedBundleIdentifier bool true' \
        -c 'Add :SUSignedFeedFailureExpirationInterval integer 0' -c 'Add :SUAllowsPackageUpdates bool false' "$plist"
}

verify_sparkle() {
    local app=$1 plist="$1/Contents/Info.plist" framework="$1/Contents/Frameworks/Sparkle.framework"
    local version="$1/Contents/Frameworks/Sparkle.framework/Versions/B" executable key expected path details team current
    executable=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$plist")
    [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")" = "$sparkle_account" ] || fail 'incorrect update bundle identifier'
    [ "$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$plist")" = "$update_feed" ] || fail 'incorrect update feed'
    [ "$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$plist")" = "$sparkle_public_key" ] || fail 'incorrect Sparkle public key'
    for key in SUEnableAutomaticChecks SUAutomaticallyUpdate SUVerifyUpdateBeforeExtraction SURequireSignedFeed SURequireFeedBundleIdentifier; do
        [ "$(/usr/libexec/PlistBuddy -c "Print :$key" "$plist")" = true ] || fail "incorrect Sparkle setting: $key"
    done
    for key in SUScheduledCheckInterval SUSignedFeedFailureExpirationInterval SUAllowsPackageUpdates; do
        case "$key" in
            SUScheduledCheckInterval) expected=86400 ;;
            SUSignedFeedFailureExpirationInterval) expected=0 ;;
            SUAllowsPackageUpdates) expected=false ;;
        esac
        [ "$(/usr/libexec/PlistBuddy -c "Print :$key" "$plist")" = "$expected" ] || fail "incorrect Sparkle setting: $key"
    done
    [ -s "$app/Contents/Resources/Sparkle-LICENSE.txt" ] || fail 'missing Sparkle license'
    otool -L "$app/Contents/MacOS/$executable" | grep -F '@rpath/Sparkle.framework/Versions/B/Sparkle' >/dev/null || fail 'app does not link to embedded Sparkle'
    otool -l "$app/Contents/MacOS/$executable" | awk '$1 == "cmd" && $2 == "LC_RPATH" { rpath=1; next } rpath && $1 == "path" { if ($2 == "@executable_path/../Frameworks") found=1; rpath=0 } END { exit !found }' || fail 'missing framework runtime search path'
    team=$(codesign -dv --verbose=4 "$app" 2>&1 | sed -n 's/^TeamIdentifier=//p')
    for path in "$version/XPCServices/Installer.xpc" "$version/XPCServices/Downloader.xpc" "$version/Autoupdate" "$version/Updater.app" "$framework"; do
        codesign --verify --strict --verbose=2 "$path" || fail "invalid Sparkle signature: $path"
        details=$(codesign -dv --verbose=4 "$path" 2>&1) || fail "missing Sparkle signature: $path"
        grep -q '^Authority=Developer ID Application:' <<< "$details" || fail "Sparkle is not Developer ID signed: $path"
        grep -q '^Timestamp=' <<< "$details" || fail "Sparkle signature has no timestamp: $path"
        grep -q 'flags=.*runtime' <<< "$details" || fail "Sparkle lacks hardened runtime: $path"
        current=$(printf '%s\n' "$details" | sed -n 's/^TeamIdentifier=//p')
        [ -n "$current" ] && [ "$current" != 'not set' ] || fail "Sparkle signature has no team: $path"
        [ "$current" = "$team" ] || fail 'Sparkle signatures have different teams'
    done
}
