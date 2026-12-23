#!/bin/bash
# Build only. Never installs drivers, requests administrator access, or restarts audio.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
output="${1:-$root/dist/SharingMicrophone}"
mkdir -p "$output"
output="$(cd "$output" && pwd)"
revision="633e0f70203edd87d320fc5a3cae901e1363aac5"
checksum="204fdbff5ebb02fb485479be905a00f2147c6a283f40ced50c4029c4acfe8baf"
cache="${UNTITLED_HELPER_CACHE:-$root/.build/sharing-microphone}"
if [[ -n "${UNTITLED_HELPER_CACHE:-}" && ( "$cache" != /* || -L "$cache" ) ]]; then
    echo '辅助构建缓存路径必须是绝对路径且不能是符号链接。' >&2
    exit 1
fi
archive_cache="${UNTITLED_SOURCE_CACHE:-$cache}"
mkdir -p "$cache" "$archive_cache"
archive="$archive_cache/libASPL-$revision.tar.gz"
verify_archive() {
    [[ -f "$archive" && ! -L "$archive" ]] || return 1
    local actual
    actual="$(shasum -a 256 "$archive" | awk '{print $1}')"
    [[ "$actual" == "$checksum" ]]
}
if ! verify_archive; then
    temporary="$(mktemp "$archive_cache/download.XXXXXX")"
    if ! curl --fail --location --retry 2 --connect-timeout 15 --max-time 120 \
        "https://api.github.com/repos/gavv/libASPL/tarball/$revision" -o "$temporary"; then
        rm -f "$temporary"
        echo 'libASPL 下载失败。' >&2
        exit 1
    fi
    if ! printf '%s  %s\n' "$checksum" "$temporary" | shasum -a 256 -c -; then
        rm -f "$temporary"
        exit 1
    fi
    mv -f "$temporary" "$archive"
fi
printf '%s  %s\n' "$checksum" "$archive" | shasum -a 256 -c -
source="$cache/source-$revision"
if [[ ! -d "$source" ]]; then
    mkdir -p "$source"
    tar -xzf "$archive" --strip-components=1 -C "$source"
fi
stage="$(mktemp -d "$output/.build.XXXXXX")"
trap 'rm -rf "$stage"; rm -f "${temporary:-}"' EXIT
bundle="$stage/UntitledMicrophone.driver"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources/Licenses"
cp "$root/Features/PeripheralSharing/Tools/SharingMicrophone/Info.plist" "$bundle/Contents/Info.plist"
cp "$root/LICENSE" "$bundle/Contents/Resources/Licenses/Untitled.txt"
cp "$source/LICENSE" "$source/LICENSE.apple2012" "$source/LICENSE.apple2020" "$bundle/Contents/Resources/Licenses/"
# No CMake, Homebrew, generated-code execution, or global dependency installation is needed.
architectures="${UNTITLED_AUDIO_ARCHS:-$(uname -m)}"
sdk_version="$(xcrun --sdk macosx --show-sdk-version)"
compile_key() {
    local arch="$1" source_digest clang_version
    clang_version="$(xcrun clang++ --version | head -1)"
    source_digest="$(
        find "$source/src" "$root/Features/PeripheralSharing/Tools/SharingMicrophone/Driver.cpp" \
            -type f \( -name '*.cpp' -o -name '*.h' -o -name '*.hpp' -o -name '*.c' \) -print |
            LC_ALL=C sort |
            while IFS= read -r file; do cat "$file"; done |
            shasum -a 256 | awk '{print $1}'
    )"
    printf '%s\n' "$revision|$arch|$sdk_version|$clang_version|$source_digest" | shasum -a 256 | awk '{print $1}'
}
for arch in $architectures; do
    case "$arch" in arm64|x86_64) ;; *) echo "Unsupported architecture: $arch" >&2; exit 1 ;; esac
    key="$(compile_key "$arch")"
    compiled="$cache/compiled/driver-$key"
    if [[ -f "$compiled" && ! -L "$compiled" && -x "$compiled" ]]; then
        cp "$compiled" "$stage/driver-$arch"
        chmod 755 "$stage/driver-$arch"
    else
        xcrun clang++ -std=c++17 -O2 -fPIC -fvisibility=hidden -Wno-reorder-init-list -mmacosx-version-min=14.0 -arch "$arch" \
            -bundle -framework CoreFoundation -framework CoreAudio -I "$source/include" \
            "$source"/src/*.cpp "$root/Features/PeripheralSharing/Tools/SharingMicrophone/Driver.cpp" -o "$stage/driver-$arch"
        mkdir -p "$cache/compiled"
        compiled_temporary="$(mktemp "$cache/compiled/.driver-XXXXXX")"
        if ! cp "$stage/driver-$arch" "$compiled_temporary" || ! chmod 755 "$compiled_temporary"; then
            rm -f "$compiled_temporary"
            exit 1
        fi
        mv -f "$compiled_temporary" "$compiled"
    fi
done
xcrun lipo -create "$stage"/driver-* -output "$bundle/Contents/MacOS/UntitledMicrophone"
identity="${UNTITLED_SIGNING_IDENTITY:-}"
if [[ -z "$identity" && -f "$root/.signing-identity" ]]; then identity="$(tr -d '\r\n' < "$root/.signing-identity")"; fi
identity="${identity:--}"
if [[ "$identity" == "-" ]]; then
    codesign --force --sign - "$bundle"
else
    codesign --force --sign "$identity" --options runtime --timestamp "$bundle"
fi
codesign --verify --strict "$bundle"
if [[ -e "$output/UntitledMicrophone.driver" ]]; then mv "$output/UntitledMicrophone.driver" "$stage/previous.driver"; fi
if ! mv "$bundle" "$output/UntitledMicrophone.driver"; then
    if [[ -e "$stage/previous.driver" ]]; then mv "$stage/previous.driver" "$output/UntitledMicrophone.driver"; fi
    exit 1
fi
cp "$root/Features/PeripheralSharing/Tools/SharingMicrophone/install.sh" "$output/install.sh"
cp "$root/Features/PeripheralSharing/Tools/SharingMicrophone/README.md" "$output/README.md"
echo "Built: $output/UntitledMicrophone.driver (not installed)"
