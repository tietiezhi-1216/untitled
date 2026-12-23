#!/bin/bash
set -euo pipefail
project_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cache="${UNTITLED_HELPER_CACHE:-$project_root/dist/helpers}"
if [[ -n "${UNTITLED_HELPER_CACHE:-}" && ( "$cache" != /* || -L "$cache" ) ]]; then
    echo '辅助构建缓存路径必须是绝对路径且不能是符号链接。' >&2
    exit 1
fi
archive_cache="${UNTITLED_SOURCE_CACHE:-$cache}"
version=1.6.0
checksum=e4ab7009bf0629fd11982d4c2aa83964cf244cffba7347ecd39019a9e38c4564
arch="${2:-$(uname -m)}"
case "$arch" in arm64|x86_64) ;; *) echo "Unsupported tool architecture: $arch" >&2; exit 1 ;; esac
sdk="${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path)}"
sdk_build="$(/usr/libexec/PlistBuddy -c 'Print :ProductBuildVersion' "$sdk/System/Library/CoreServices/SystemVersion.plist")"
source_root="$cache/webp-source-$sdk_build-$arch"
source_directory="$source_root/libwebp-$version"
webp_prefix="$cache/webp-$version-macos14-$sdk_build-$arch"
archive="$archive_cache/libwebp-$version.tar.gz"
output="${1:-$cache/img2webp}"
verify_archive() {
    [[ -f "$archive" && ! -L "$archive" ]] || return 1
    local actual
    actual="$(shasum -a 256 "$archive" | awk '{print $1}')"
    [[ "$actual" == "$checksum" ]]
}
if [[ ! -f "$webp_prefix/lib/libwebpmux.a" ]]; then
    mkdir -p "$source_root" "$archive_cache"
    if ! verify_archive; then
        temporary="$(mktemp "$archive_cache/.libwebp-$version.XXXXXX")"
        if ! curl -fL --retry 2 "https://storage.googleapis.com/downloads.webmproject.org/releases/webp/libwebp-$version.tar.gz" -o "$temporary"; then
            rm -f "$temporary"
            echo 'libwebp 下载失败。' >&2
            exit 1
        fi
        actual="$(shasum -a 256 "$temporary" | awk '{print $1}')"
        if [[ "$actual" != "$checksum" ]]; then
            rm -f "$temporary"
            echo 'libwebp 下载校验失败。' >&2
            exit 1
        fi
        mv -f "$temporary" "$archive"
    fi
    tar -xzf "$archive" -C "$source_root"
    (
        cd "$source_directory"
        # Build with the app's minimum deployment target; Homebrew libraries may target a newer OS.
        export MACOSX_DEPLOYMENT_TARGET=14.0
        host=()
        if [[ "$arch" != "$(uname -m)" ]]; then
            target="$arch"
            if [[ "$target" == arm64 ]]; then target=aarch64; fi
            host=(--host="$target-apple-darwin")
        fi
        SDKROOT="$sdk" CC="$(xcrun --find clang)" CFLAGS="-O2 -arch $arch -mmacosx-version-min=14.0" LDFLAGS="-arch $arch -mmacosx-version-min=14.0" \
            ./configure ${host[@]+"${host[@]}"} --prefix="$webp_prefix" --disable-shared --enable-static \
                --enable-libwebpmux --disable-libwebpdemux --disable-libwebpextras \
                --disable-sdl --disable-png --disable-jpeg --disable-tiff --disable-gif > "$cache/webp-configure.log" 2>&1
        make -j4 > "$cache/webp-make.log" 2>&1
        make install > "$cache/webp-install.log" 2>&1
    )
fi
mkdir -p "$(dirname "$output")"
xcrun --sdk macosx clang -isysroot "$sdk" -arch "$arch" -O2 -mmacosx-version-min=14.0 -I "$webp_prefix/include" \
    "$project_root/Features/Screenshot/Tools/WebPEncoder/main.c" \
    "$webp_prefix/lib/libwebpmux.a" "$webp_prefix/lib/libwebp.a" "$webp_prefix/lib/libsharpyuv.a" \
    -framework CoreFoundation -framework CoreGraphics -framework ImageIO -o "$output"
