#!/bin/bash
set -euo pipefail
tools="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
contents="${1:?Staging Contents required}"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/untitled-lx-source.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
sdk="$(xcrun --sdk macosx --show-sdk-path)"
read -r -a archs <<< "${UNTITLED_BUILD_ARCHS:-$(uname -m)}"
binaries=()
for arch in "${archs[@]}"; do
    xcrun swiftc -swift-version 6 -O -target "$arch-apple-macos14.0" -sdk "$sdk" \
        -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$tools/LXMusicSource-Info.plist" \
        "$tools/LXMusicSourceShim.swift" "$tools/LXMusicSourceHelper.swift" -o "$scratch/$arch"
    binaries+=("$scratch/$arch")
done
mkdir -p "$contents/Helpers"
helper="$contents/Helpers/UntitledLXMusicSource"
xcrun lipo -create "${binaries[@]}" -output "$helper"
signing="${UNTITLED_SIGNING_IDENTITY:--}"
args=(--force --sign "$signing" --identifier com.untitled.app.lx-music-source --options runtime
    --entitlements "$tools/LXMusicSource.entitlements")
if [[ "$signing" != "-" ]]; then
    args+=(--timestamp)
fi
/usr/bin/codesign "${args[@]}" "$helper"
/usr/bin/codesign --verify --strict "$helper"
