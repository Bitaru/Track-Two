#!/bin/bash
# Sourced by the lab and release packaging scripts.
stage_bundle() {
    local app=$1 bin=$2 iconset=$3
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
    swift Packaging/IntercomIcon.swift "$iconset"
    iconutil -c icns "$iconset" -o "$app/Contents/Resources/Intercom.icns"
    cp Packaging/Info.plist "$app/Contents/"
    cp LICENSE "$app/Contents/Resources/Track-Two-LICENSE.txt"
    cp "$bin/intercom-lab" "$app/Contents/MacOS/"
}

# Both standalone builds must be safe to copy off the build machine.
stage_track_two_metadata() {
    local app=$1 identifier=$2 version=$3 build=$4
    local binary="$app/Contents/MacOS/intercom-lab"
    /usr/libexec/PlistBuddy \
        -c "Set :CFBundleIdentifier $identifier" \
        -c 'Set :LSMinimumSystemVersion 14.2' \
        -c "Set :CFBundleVersion $build" \
        -c "Add :CFBundleShortVersionString string $version" "$app/Contents/Info.plist"
    # The linker can retain absolute object paths in the Mach-O debug map.
    xcrun strip -S "$binary"
    if LC_ALL=C grep -aFq -e '/Users/' -e "$PWD/" "$binary"; then
        printf '%s\n' 'The app still contains local build paths. Refusing to package it.' >&2
        return 1
    else
        [[ $? -eq 1 ]] || return 1
    fi
}
