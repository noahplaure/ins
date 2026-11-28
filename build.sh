#!/usr/bin/env bash

set -e

CMAKE_OSX_ARCHITECTURES="arm64e;arm64"
CMAKE_OSX_SYSROOT="iphoneos"

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"

# Sparkle version, read from the control file (single source of truth).
SPARKLE_VERSION="$(awk '/^Version:/ {print $2; exit}' "$ROOT_DIR/control")"

FFMPEG_MODULES_DIR="$ROOT_DIR/modules/ffmpegkit"
FFMPEG_FRAMEWORKS=(
    "$FFMPEG_MODULES_DIR/ffmpegkit.framework"
    "$FFMPEG_MODULES_DIR/libavcodec.framework"
    "$FFMPEG_MODULES_DIR/libavdevice.framework"
    "$FFMPEG_MODULES_DIR/libavfilter.framework"
    "$FFMPEG_MODULES_DIR/libavformat.framework"
    "$FFMPEG_MODULES_DIR/libavutil.framework"
    "$FFMPEG_MODULES_DIR/libswresample.framework"
    "$FFMPEG_MODULES_DIR/libswscale.framework"
)

ensure_ffmpeg_frameworks() {
    for framework in "${FFMPEG_FRAMEWORKS[@]}"; do
        if [ ! -d "$framework" ]; then
            echo -e "\033[1m\033[0;31mMissing FFmpeg framework: $framework\033[0m"
            echo "Run ./fetch-ffmpegkit.sh first."
            exit 1
        fi
    done
}

newest_sparkle_deb() {
    local newest
    newest="$(ls -t "$ROOT_DIR/packages/"com.sparkle.sparkle_*.deb 2>/dev/null | head -n 1)"
    if [ -z "$newest" ]; then
        return 1
    fi
    echo "$newest"
}

build_sideload_fix_library() {
    echo -e '\033[1m\033[32mBuilding SPKSideloadFix.dylib...\033[0m'
    make -C "$ROOT_DIR/modules/SPKSideloadFix" DEBUG=0 FINALPACKAGE=1
}

sideload_fix_dylib_path() {
    local path
    for path in \
        "$ROOT_DIR/modules/SPKSideloadFix/.theos/obj/SPKSideloadFix.dylib" \
        "$ROOT_DIR/modules/SPKSideloadFix/.theos/obj/debug/SPKSideloadFix.dylib"; do
        if [ -f "$path" ]; then
            echo "$path"
            return 0
        fi
    done
    return 1
}

# Cyan copies an injected .deb twice: the resource bundle lands in the app root
# with its contents intact, and every framework inside it is also hoisted into
# Frameworks/. Only the hoisted copies sit where a sideload signer will re-sign
# them, so the ones left in the bundle are dead weight that the loader must
# never reach for.
prune_bundled_ffmpeg_frameworks_from_ipa() {
    local input_ipa="$1"
    local output_ipa="$2"
    local temp_dir
    local app_dir
    temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/sparkle-ffmpeg-prune.XXXXXX")"

    unzip -q "$input_ipa" -d "$temp_dir"
    app_dir="$(find "$temp_dir/Payload" -maxdepth 1 -type d -name "*.app" | head -n 1)"
    if [ -z "$app_dir" ]; then
        echo -e '\033[1m\033[0;31mCould not find Payload/*.app in IPA.\033[0m'
        rm -rf "$temp_dir"
        exit 1
    fi

    find "$app_dir/Sparkle.bundle" -mindepth 1 -maxdepth 1 -type d -name 'spk.*.framework' -exec rm -rf {} + 2>/dev/null || true

    rm -f "$output_ipa"
    (
        cd "$temp_dir"
        zip -qry "$output_ipa" Payload
    )
    rm -rf "$temp_dir"
}

strip_appex_bundles() {
    local input_ipa="$1"
    local output_ipa="$2"
    local temp_dir
    local app_dir
    local appex_count
    temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/sparkle-strip-appex.XXXXXX")"

    unzip -q "$input_ipa" -d "$temp_dir"

    app_dir="$(find "$temp_dir/Payload" -maxdepth 1 -type d -name "*.app" | head -n 1)"
    if [ -z "$app_dir" ]; then
        echo -e '\033[1m\033[0;31mCould not find Payload/*.app in IPA.\033[0m'
        rm -rf "$temp_dir"
        exit 1
    fi

    appex_count="$(find "$app_dir" -type d -name "*.appex" | wc -l | tr -d ' ')"
    find "$app_dir" -type d -name "*.appex" -prune -exec rm -rf {} +
    echo -e "\033[1m\033[0;33mStripped ${appex_count} app extension bundle(s).\033[0m"

    rm -f "$output_ipa"
    (
        cd "$temp_dir"
        zip -qry "$output_ipa" Payload
    )
    rm -rf "$temp_dir"
}

# Read the Instagram marketing version (CFBundleShortVersionString) from an IPA.
# Falls back to a filename-derived guess, then to "unknown".
ig_app_version() {
    local ipa="$1"
    local tmp plist version
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/sparkle-igver.XXXXXX")"

    if unzip -o -q "$ipa" "Payload/*.app/Info.plist" -d "$tmp" >/dev/null 2>&1; then
        plist="$(find "$tmp/Payload" -maxdepth 2 -name Info.plist 2>/dev/null | head -n 1)"
        if [ -n "$plist" ]; then
            version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist" 2>/dev/null)"
        fi
    fi
    rm -rf "$tmp"

    if [ -z "$version" ]; then
        version="$(basename "$ipa" | sed -E 's/^[^0-9]*([0-9]+(\.[0-9]+)*).*/\1/')"
    fi
    [ -z "$version" ] && version="unknown"
    echo "$version"
}

if [ "${1:-}" == "ipa" ]; then
    shift
    if [ $# -gt 0 ]; then
        echo -e "\033[1m\033[0;31mUnknown ipa argument: $1\033[0m"
        echo "Use: ./build.sh ipa"
        exit 1
    fi

    INPUT_IPA="$ROOT_DIR/ipa/Instagram.ipa"
    if [ ! -f "$INPUT_IPA" ]; then
        echo -e '\033[1m\033[0;31mipa/Instagram.ipa not found.\nPlease put a decrypted Instagram IPA at ipa/Instagram.ipa.\033[0m'
        exit 1
    fi

    rm -rf "$ROOT_DIR/packages/cache"
    mkdir -p "$ROOT_DIR/packages"
    make clean
    rm -rf .theos

    echo -e '\033[1m\033[32mBuilding Sparkle IPA...\033[0m'
    ensure_ffmpeg_frameworks
    make package THEOS_PACKAGE_SCHEME=rootless DEBUG=0 FINALPACKAGE=1
    build_sideload_fix_library

    SPARKLE_DEB="$(newest_sparkle_deb)" || {
        echo -e '\033[1m\033[0;31mCould not find the built Sparkle deb.\033[0m'
        exit 1
    }
    SIDELOADFIXPATH="$(sideload_fix_dylib_path)" || {
        echo -e '\033[1m\033[0;31mCould not find built SPKSideloadFix.dylib.\033[0m'
        exit 1
    }

    IG_VERSION="$(ig_app_version "$INPUT_IPA")"
    OUTPUT_IPA="Sparkle_v${SPARKLE_VERSION}_IG_v${IG_VERSION}.ipa"
    ipa_out="$ROOT_DIR/packages/${OUTPUT_IPA}"
    ipa_stage_input="$ROOT_DIR/packages/.sparkle-build-stage-input.ipa"
    ipa_strip_tmp="$ROOT_DIR/packages/.sparkle-build-tmp-strip.ipa"
    ipa_ffmpeg_tmp="$ROOT_DIR/packages/.sparkle-build-tmp-ffmpeg.ipa"
    rm -f "$ipa_out" "$ipa_stage_input" "$ipa_strip_tmp" "$ipa_ffmpeg_tmp"

    cp "$INPUT_IPA" "$ipa_stage_input"

    echo -e '\033[1m\033[32mStripping app extensions...\033[0m'
    strip_appex_bundles "$ipa_stage_input" "$ipa_strip_tmp"
    mv -f "$ipa_strip_tmp" "$ipa_stage_input"

    echo -e '\033[1m\033[32mCreating the IPA file...\033[0m'
    cyan -i "$ipa_stage_input" -o "$ipa_out" -f "$SPARKLE_DEB" "$SIDELOADFIXPATH" -c 9 -m 15.0 -du

    echo -e '\033[1m\033[32mPruning duplicate FFmpeg frameworks...\033[0m'
    prune_bundled_ffmpeg_frameworks_from_ipa "$ipa_out" "$ipa_ffmpeg_tmp"
    mv -f "$ipa_ffmpeg_tmp" "$ipa_out"

    rm -f "$ipa_stage_input"

    echo -e "\033[1m\033[32mDone, we hope you enjoy Sparkle!\033[0m\n\nOutput IPA: $ipa_out"
else
    echo '+--------------------+'
    echo '|Sparkle Build Script|'
    echo '+--------------------+'
    echo
    echo 'Usage: ./build.sh ipa'
    echo
    echo 'Builds Sparkle + SPKSideloadFix + FFmpeg into ipa/Instagram.ipa (appex stripped).'
    echo 'Output: packages/Sparkle_v<version>_IG_v<ig version>.ipa'
    echo
    exit 1
fi
