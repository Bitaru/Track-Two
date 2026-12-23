#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
swift build --product intercom-lab
bin=$(swift build --show-bin-path)
mkdir -p .local
stage=$(mktemp -d .local/package.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
app="$stage/IntercomLab.app"
source scripts/bundle.sh
stage_bundle "$app" "$bin" "$stage/Intercom.iconset"
codesign --force --options runtime --sign "${INTERCOM_SIGN_IDENTITY:--}" \
    --entitlements Packaging/IntercomLab.entitlements "$app"
codesign --verify --strict "$app"
"$bin/intercom-lab" --install-bundle "$PWD/$app" "$PWD/.local/IntercomLab.app"
printf '%s\n' "$PWD/.local/IntercomLab.app"
