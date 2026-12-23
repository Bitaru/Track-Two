#!/bin/bash
# Sourced by the lab and release packaging scripts.
stage_bundle() {
    local app=$1 bin=$2 iconset=$3
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
    swift Packaging/IntercomIcon.swift "$iconset"
    iconutil -c icns "$iconset" -o "$app/Contents/Resources/Intercom.icns"
    cp Packaging/Info.plist "$app/Contents/"
    cp "$bin/intercom-lab" "$app/Contents/MacOS/"
}
