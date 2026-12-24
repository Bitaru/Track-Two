#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
if [[ $# -eq 0 ]]; then
    name=IntercomLab.app
    flags=(-c debug)
    identity=${INTERCOM_SIGN_IDENTITY:--}
elif [[ $# -eq 1 && $1 == --local ]]; then
    name='Track Two.app'
    flags=(-c release --arch arm64 -Xswiftc -DTRACK_TWO_BETA -Xswiftc -DTRACK_TWO_LOCAL)
    identity=-
    if [[ -e ".local/$name" || -L ".local/$name" ]]; then
        printf '%s\n' 'Quit Track Two and move .local/Track Two.app before rebuilding.' >&2
        exit 1
    fi
else
    printf '%s\n' 'Usage: bash scripts/package.sh [--local]' >&2
    exit 2
fi
swift build "${flags[@]}" --product intercom-lab
bin=$(swift build "${flags[@]}" --show-bin-path)
mkdir -p .local
stage=$(mktemp -d .local/package.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
app="$stage/$name"
source scripts/bundle.sh
stage_bundle "$app" "$bin" "$stage/Intercom.iconset"
if [[ $# -eq 1 ]]; then
    stage_track_two_metadata "$app" local.tracktwo.app 0.0.0 1
fi
codesign --force --options runtime --sign "$identity" \
    --entitlements Packaging/IntercomLab.entitlements "$app"
codesign --verify --strict "$app"
if [[ $# -eq 1 ]]; then
    mv -n "$app" .local/
    [[ ! -e "$app" ]] || { printf '%s\n' 'Track Two already exists. Nothing was replaced.' >&2; exit 1; }
else
    "$bin/intercom-lab" --install-bundle "$PWD/$app" "$PWD/.local/$name"
fi
printf '%s\n' "$PWD/.local/$name"
