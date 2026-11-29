#!/bin/bash
set -euo pipefail
source_dir="$(cd "$(dirname "$0")" && pwd)"
stage="$1"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
history_sources=("$source_dir/History/HistoryService.swift" "$source_dir/History/TranscriptQueries.swift")
xcrun swiftc "${history_sources[@]}" "$source_dir/HistoryTests/main.swift" -o "$work/check"
"$work/check"
xcrun swiftc "$source_dir/Keys/RemoteKeyRules.swift" "$source_dir/KeysTests/main.swift" -o "$work/check-keys"
"$work/check-keys"
for arch in $UNTITLED_BUILD_ARCHS; do
    xcrun swiftc -O -target "$arch-apple-macos14.0" -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
        "${history_sources[@]}" "$source_dir/History/main.swift" -o "$work/history-$arch"
    xcrun swiftc -O -target "$arch-apple-macos14.0" -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
        "$source_dir/Setup/main.swift" -o "$work/setup-$arch"
    xcrun swiftc -O -target "$arch-apple-macos14.0" -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
        "$source_dir/Keys/RemoteKeyRules.swift" "$source_dir/Keys/main.swift" -o "$work/keys-$arch"
done
mkdir -p "$stage/Resources/WirelessMicrophone"
install -m 755 "$source_dir/InstallMicrophone.command" "$stage/Resources/WirelessMicrophone/InstallMicrophone.command"
build_helper() {
    local target="$1" prefix="$2" identifier="$3"
    local helper="$stage/Helpers/$target"
    xcrun lipo -create "$work"/"$prefix"-* -output "$helper"
    if [[ "$UNTITLED_SIGNING_IDENTITY" = "-" ]]; then
        codesign --force --options runtime --identifier "$identifier" --sign - "$helper"
    else
        codesign --force --options runtime --timestamp --identifier "$identifier" --sign "$UNTITLED_SIGNING_IDENTITY" "$helper"
    fi
}
build_helper UntitledWirelessHistory history com.untitled.app.wireless-history
build_helper UntitledWirelessSetup setup com.untitled.app.wireless-setup
build_helper UntitledWirelessKeys keys com.untitled.app.wireless-keys
