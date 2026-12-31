#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# ==============================================================================
# Fork-only CI helper (baoeig/openwrt-Mu5250): GitHub Actions cache keys,
# OpenWrt download/ccache directories, and stamp refresh so a restored
# toolchain is actually reused.
#
# OpenWrt 25.12.6 does not skip host-tool or toolchain rebuilds just because
# staging_dir/ exists. tools/Makefile and toolchain/Makefile use stampfile():
#
#   staging_dir/host/stamp/.tools_compile_<enabled-tools>
#   staging_dir/toolchain-*/stamp/.toolchain_compile
#   staging_dir/toolchain-*/stamp/.gcc_final_installed
#
# stampfile() runs scripts/timestamp.pl -n <stamp> <tools-or-toolchain-dir>.
# timestamp.pl exits 0 (skip rebuild) only when the stamp exists and is the
# newest path argument. A fresh `git clone` of OpenWrt gives tools/ and
# toolchain/ current mtimes, so a naive actions/cache restore of staging_dir
# with older stamp mtimes rebuilds the whole toolchain.
#
# Host package stamps are also mtime-sensitive:
#   HOST_STAMP_PREPARED includes find_md5(), which hashes "%p%T@" (path+mtime).
# OpenWrt's own scripts/ext-tools.sh therefore refreshes empty stamp files
# after installing prebuilt tools. This helper does the same after cache
# restore, and pins OpenWrt source mtimes to the v25.12.6 commit timestamp
# so find_md5() stays stable across runners.
#
# CONFIG_CCACHE is only visible to kconfig when CONFIG_DEVEL=y. Without
# DEVEL, `make defconfig` drops CONFIG_CCACHE=y (verified against v25.12.6).
#
# Usage:
#   openwrt-ci-cache.sh enable-config
#   openwrt-ci-cache.sh prepare-tree
#   openwrt-ci-cache.sh emit-keys
#   openwrt-ci-cache.sh refresh-stamps
#   openwrt-ci-cache.sh report
# ==============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

if [ -z "${WORK_DIR:-}" ]; then
    case "$REPO_ROOT" in
        *[[:space:]]*) WORK_DIR="${HOME:-/tmp}/.cache/u60-openwrt-work" ;;
        *) WORK_DIR="$REPO_ROOT/build/work" ;;
    esac
fi
OPENWRT_DIR="${OPENWRT_DIR:-$WORK_DIR/openwrt}"
OPENWRT_TAG="${OPENWRT_TAG:-v25.12.6}"
CONFIG_FILE="${CONFIG_FILE:-$REPO_ROOT/configs/u60-b31-stage5.config}"
DL_CACHE_DIR="${DL_CACHE_DIR:-$REPO_ROOT/build/cache/dl}"
CCACHE_CACHE_DIR="${CCACHE_CACHE_DIR:-$REPO_ROOT/build/cache/ccache}"
mkdir -p "$DL_CACHE_DIR" "$CCACHE_CACHE_DIR"
DL_CACHE_DIR="$(cd "$DL_CACHE_DIR" && pwd)"
CCACHE_CACHE_DIR="$(cd "$CCACHE_CACHE_DIR" && pwd)"

# Keep in sync with configs/u60-b31-stage5.config (armsr/armv8, aarch64_generic, musl).
TOOLCHAIN_DIR_NAME="${TOOLCHAIN_DIR_NAME:-toolchain-aarch64_generic_gcc-14.3.0_musl}"

usage() {
    echo "Usage: $0 {enable-config|prepare-tree|emit-keys|refresh-stamps|report}" >&2
    exit 1
}

set_config_y() {
    local sym="$1"
    if grep -qx "$sym=y" "$CONFIG_FILE"; then
        echo "$sym already enabled"
    elif grep -qx "# $sym is not set" "$CONFIG_FILE"; then
        sed -i "s/^# $sym is not set$/$sym=y/" "$CONFIG_FILE"
        echo "$sym enabled (replaced 'is not set' line)"
    else
        echo "$sym=y" >> "$CONFIG_FILE"
        echo "$sym enabled (appended)"
    fi
}

set_config_str() {
    local sym="$1"
    local val="$2"
    if grep -q "^${sym}=" "$CONFIG_FILE"; then
        sed -i "s|^${sym}=.*$|${sym}=\"${val}\"|" "$CONFIG_FILE"
    else
        echo "${sym}=\"${val}\"" >> "$CONFIG_FILE"
    fi
    echo "$sym=\"$val\""
}

require_openwrt_tree() {
    if [ ! -d "$OPENWRT_DIR/.git" ] && [ ! -f "$OPENWRT_DIR/Makefile" ]; then
        echo "ERROR: OpenWrt tree is missing at $OPENWRT_DIR" >&2
        exit 1
    fi
}

# Pin every OpenWrt source file (not restored build artifacts) to one stable
# mtime. Fresh clones otherwise get "now" timestamps and invalidate stamps.
normalize_openwrt_source_timestamps() {
    local epoch
    require_openwrt_tree
    if [ -d "$OPENWRT_DIR/.git" ]; then
        epoch="$(git -C "$OPENWRT_DIR" log -1 --format=%ct)"
    else
        epoch="1700000000"
    fi
    echo "Normalizing OpenWrt source timestamps to @$epoch"
    find -H "$OPENWRT_DIR" \
        \( -path "$OPENWRT_DIR/.git" \
        -o -path "$OPENWRT_DIR/staging_dir" \
        -o -path "$OPENWRT_DIR/build_dir" \
        -o -path "$OPENWRT_DIR/tmp" \
        -o -path "$OPENWRT_DIR/dl" \
        -o -path "$OPENWRT_DIR/.ccache" \
        -o -path "$OPENWRT_DIR/bin" \
        -o -path "$OPENWRT_DIR/feeds" \
        -o -path "$OPENWRT_DIR/logs" \) -prune \
        -o -print0 | xargs -0 -r touch -h -d "@${epoch}"
}

# OpenWrt stamp and .prepared/.built files are empty. Touching them to one
# shared "now" makes timestamp.pl treat restored tools/toolchain as current
# even though the runner just cloned fresh sources.
refresh_empty_stamps() {
    local now="$1"
    shift
    local dir
    for dir in "$@"; do
        if [ -d "$dir" ]; then
            find -H "$dir" -type f -empty -print0 | xargs -0 -r touch -t "$now"
        fi
    done
}

cmd_enable_config() {
    if [ ! -f "$CONFIG_FILE" ]; then
        echo "ERROR: missing $CONFIG_FILE" >&2
        exit 1
    fi
    mkdir -p "$DL_CACHE_DIR" "$CCACHE_CACHE_DIR"
    # CONFIG_CCACHE has no prompt unless DEVEL is enabled; defconfig drops it otherwise.
    set_config_y CONFIG_DEVEL
    set_config_y CONFIG_CCACHE
    set_config_str CONFIG_CCACHE_DIR "$CCACHE_CACHE_DIR"
    # OpenWrt rules.mk assigns DL_DIR from CONFIG_DOWNLOAD_FOLDER or $(TOPDIR)/dl
    # and ignores the environment DL_DIR exported by scripts/build-from-source.sh.
    # Point OpenWrt at the existing Actions download cache directory.
    set_config_str CONFIG_DOWNLOAD_FOLDER "$DL_CACHE_DIR"
}

cmd_prepare_tree() {
    mkdir -p "$DL_CACHE_DIR" "$CCACHE_CACHE_DIR"
    require_openwrt_tree
    normalize_openwrt_source_timestamps
}

cmd_emit_keys() {
    require_openwrt_tree
    local openwrt_sha tools_hash config_hash runner_os image_os image_ver
    openwrt_sha="$(git -C "$OPENWRT_DIR" rev-parse HEAD 2>/dev/null || echo unknown)"
    tools_hash="$(
        {
            printf 'tag=%s\n' "$OPENWRT_TAG"
            printf 'sha=%s\n' "$openwrt_sha"
            printf 'toolchain=%s\n' "$TOOLCHAIN_DIR_NAME"
            if [ -d "$OPENWRT_DIR/tools" ]; then
                find "$OPENWRT_DIR/tools" "$OPENWRT_DIR/toolchain" \
                    "$OPENWRT_DIR/include/host-build.mk" \
                    "$OPENWRT_DIR/include/subdir.mk" \
                    "$OPENWRT_DIR/scripts/timestamp.pl" \
                    "$OPENWRT_DIR/rules.mk" \
                    "$OPENWRT_DIR/Makefile" \
                    -type f 2>/dev/null | sort | xargs -r sha256sum
            fi
        } | sha256sum | awk '{print $1}'
    )"
    config_hash="$(
        grep -E '^CONFIG_(TARGET_BOARD|TARGET_SUBTARGET|TARGET_ARCH_PACKAGES|ARCH|CPU_TYPE|GCC_VERSION|BINUTILS_VERSION|LIBC|USE_MUSL|CCACHE|DEVEL)=' \
            "$CONFIG_FILE" | sha256sum | awk '{print $1}'
    )"
    runner_os="${RUNNER_OS:-linux}"
    image_os="${ImageOS:-ubuntu24}"
    image_ver="${ImageVersion:-local}"

    local toolchain_key ccache_restore dl_key
    toolchain_key="openwrt-toolchain-${OPENWRT_TAG}-${TOOLCHAIN_DIR_NAME}-${runner_os}-${image_os}-${tools_hash:0:16}-${config_hash:0:12}"
    ccache_restore="openwrt-ccache-${OPENWRT_TAG}-${TOOLCHAIN_DIR_NAME}-${runner_os}-"
    dl_key="openwrt-dl-${OPENWRT_TAG}-"

    echo "openwrt_sha=$openwrt_sha"
    echo "tools_hash=$tools_hash"
    echo "config_hash=$config_hash"
    echo "toolchain_key=$toolchain_key"
    echo "toolchain_restore_key=openwrt-toolchain-${OPENWRT_TAG}-${TOOLCHAIN_DIR_NAME}-${runner_os}-"
    echo "ccache_restore_key=$ccache_restore"
    echo "dl_restore_key=$dl_key"
    echo "image_version=$image_ver"

    if [ -n "${GITHUB_OUTPUT:-}" ]; then
        {
            echo "openwrt_sha=$openwrt_sha"
            echo "tools_hash=$tools_hash"
            echo "config_hash=$config_hash"
            echo "toolchain_key=$toolchain_key"
            echo "toolchain_restore_key=openwrt-toolchain-${OPENWRT_TAG}-${TOOLCHAIN_DIR_NAME}-${runner_os}-"
            echo "ccache_restore_key=$ccache_restore"
            echo "dl_restore_key=$dl_key"
        } >> "$GITHUB_OUTPUT"
    fi
}

cmd_refresh_stamps() {
    local now
    now="$(date +%Y%m%d%H%M.%S)"
    echo "Refreshing OpenWrt empty stamp files to $now"

    # Cold cache: prepare-custom-build.sh cloned the tree, but staging_dir /
    # build_dir / tmp do not exist yet. Create tmp so later OpenWrt steps and
    # cache-save paths have a place to land; missing stamp dirs are skipped.
    if [ ! -d "$OPENWRT_DIR/.git" ] && [ ! -f "$OPENWRT_DIR/Makefile" ]; then
        echo "ERROR: OpenWrt tree is missing at $OPENWRT_DIR; clone it before restoring caches." >&2
        exit 1
    fi
    mkdir -p "$OPENWRT_DIR/tmp"
    if [ -f "$OPENWRT_DIR/tmp/.build" ]; then
        touch -t "$now" "$OPENWRT_DIR/tmp/.build"
    fi

    refresh_empty_stamps "$now" \
        "$OPENWRT_DIR/staging_dir/host" \
        "$OPENWRT_DIR/staging_dir/$TOOLCHAIN_DIR_NAME" \
        "$OPENWRT_DIR/build_dir/host" \
        "$OPENWRT_DIR/build_dir/$TOOLCHAIN_DIR_NAME" \
        "$OPENWRT_DIR/tmp"

    # staging_dir/.prepared lives next to the host/toolchain dirs.
    if [ -d "$OPENWRT_DIR/staging_dir" ]; then
        find -H "$OPENWRT_DIR/staging_dir" -maxdepth 2 -type f -empty -print0 \
            | xargs -0 -r touch -t "$now"
    fi

    local tools_stamp toolchain_stamp gcc_stamp
    tools_stamp=""
    if [ -d "$OPENWRT_DIR/staging_dir/host/stamp" ]; then
        tools_stamp="$(find "$OPENWRT_DIR/staging_dir/host/stamp" -maxdepth 1 -type f -name '.tools_compile_*' -print -quit 2>/dev/null || true)"
    fi
    toolchain_stamp="$OPENWRT_DIR/staging_dir/$TOOLCHAIN_DIR_NAME/stamp/.toolchain_compile"
    gcc_stamp="$OPENWRT_DIR/staging_dir/$TOOLCHAIN_DIR_NAME/stamp/.gcc_final_installed"

    if [ -n "$tools_stamp" ] && [ -x "$OPENWRT_DIR/scripts/timestamp.pl" ]; then
        if perl "$OPENWRT_DIR/scripts/timestamp.pl" -n "$tools_stamp" "$OPENWRT_DIR/tools"; then
            echo "tools stamp is newer than tools/: make will skip host tools rebuild"
        else
            echo "WARNING: tools stamp is older than tools/; host tools may rebuild" >&2
        fi
    else
        echo "No restored tools stamp found; host tools will compile on this run"
    fi

    if [ -f "$toolchain_stamp" ] && [ -f "$gcc_stamp" ] && [ -x "$OPENWRT_DIR/scripts/timestamp.pl" ]; then
        if perl "$OPENWRT_DIR/scripts/timestamp.pl" -n "$toolchain_stamp" "$OPENWRT_DIR/toolchain" "$gcc_stamp"; then
            echo "toolchain stamp is newer than toolchain/: make will skip toolchain rebuild"
        else
            echo "WARNING: toolchain stamp is older than toolchain/; toolchain may rebuild" >&2
        fi
    else
        echo "No restored toolchain stamp found; toolchain will compile on this run"
    fi
}

cmd_report() {
    echo "==> OpenWrt CI cache report"
    du -sh "$DL_CACHE_DIR" "$CCACHE_CACHE_DIR" 2>/dev/null || true
    if [ -d "$OPENWRT_DIR/staging_dir" ]; then
        du -sh "$OPENWRT_DIR/staging_dir/host" \
            "$OPENWRT_DIR/staging_dir/$TOOLCHAIN_DIR_NAME" \
            "$OPENWRT_DIR/build_dir/host" \
            "$OPENWRT_DIR/build_dir/$TOOLCHAIN_DIR_NAME" 2>/dev/null || true
    fi
    if [ -x "$OPENWRT_DIR/staging_dir/host/bin/ccache" ]; then
        CCACHE_DIR="$CCACHE_CACHE_DIR" "$OPENWRT_DIR/staging_dir/host/bin/ccache" -s || true
    elif command -v ccache >/dev/null 2>&1; then
        CCACHE_DIR="$CCACHE_CACHE_DIR" ccache -s || true
    fi
}

[ "$#" -eq 1 ] || usage
case "$1" in
    enable-config) cmd_enable_config ;;
    prepare-tree) cmd_prepare_tree ;;
    emit-keys) cmd_emit_keys ;;
    refresh-stamps) cmd_refresh_stamps ;;
    report) cmd_report ;;
    *) usage ;;
esac
