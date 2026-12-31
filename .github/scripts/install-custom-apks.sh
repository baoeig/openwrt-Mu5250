#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# ==============================================================================
# Fork-only CI helper (baoeig/openwrt-Mu5250): install the checksum-verified
# baoeig/openwrt-mitmcap-u60pro .apk packages (staged in build/custom-apks/ by
# .github/scripts/prepare-custom-build.sh) into the freshly built raw OpenWrt
# rootfs, then re-run scripts/package-installer.py so dist/ ships them.
#
# This runs AFTER ./scripts/build-from-source.sh and mirrors exactly what
# OpenWrt 25.12's include/rootfs.mk does when assembling an apk-based rootfs:
#   - install with the build's own host apk tool: staging_dir/host/bin/apk
#     --root <rootfs> add --no-scripts (package scripts never run on the host;
#     luci-app-mitmcap's post-install is replicated by a first-boot
#     uci-defaults script staged into rootfs-overlay/),
#   - enable the new init scripts via `bash ./etc/rc.common <script> enable`
#     with IPKG_INSTROOT set, like rootfs.mk's "Enabling boot services" loop.
#
# apk resolves the packages' declared dependencies (libgcc1, python3,
# firewall4, luci-base) against the rootfs package database offline
# (--no-network), so the build fails loudly if a dependency is ever missing
# from configs/u60-b31-stage5.config.
#
# Before repacking, the raw rootfs is also checked for the LuCI VPN apps that
# prepare-custom-build.sh enabled in the OpenWrt config (luci-app-zerotier and
# luci-app-tailscale-community, plus their zh_Hans translations). Those
# packages are compiled into the image by build-from-source.sh; this step
# only verifies they landed in the rootfs.
#
# Requires passwordless sudo (GitHub Actions runner) to preserve root
# ownership and permissions inside the rootfs tarball.
#
# Set VERIFY_DIST_ONLY=1 to skip apk install and only check an already-built
# dist tarball. Used by local/CI verification of the path-matching helpers.
# ==============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

DIST_LIST_FILE=""
SYSUPGRADE_TMP=""
ROOTFS_WORK=""

cleanup() {
    if [ -n "${DIST_LIST_FILE}" ]; then
        rm -f "$DIST_LIST_FILE"
    fi
    if [ -n "${SYSUPGRADE_TMP}" ]; then
        rm -f "$SYSUPGRADE_TMP"
    fi
    if [ -n "${ROOTFS_WORK}" ]; then
        sudo rm -rf "$ROOTFS_WORK"
    fi
}
trap cleanup EXIT

# scripts/package-installer.py writes universal-tarball members as
# ./boot/..., ./bin/..., and ./rootfs/<rootfs-relative-path>. Accept an
# optional leading ./ and an optional rootfs/ prefix so verification matches
# that layout (and still works if a future packager drops either prefix).
#
# Lookups MUST be file-backed. `printf '%s\n' "$DIST_LIST" | grep -qxF` under
# `set -o pipefail` dies with SIGPIPE when grep -q exits early on a real
# firmware listing (>64 KB). Run #8 failed exactly that way after 85 minutes:
# grep matched ./rootfs/usr/bin/zerotier-one, printf got EPIPE, pipefail
# treated the pipeline as failure, and the script reported the file missing.
find_dist_member() {
    local rel="${1#/}"
    rel="${rel#./}"
    local cand
    for cand in "./rootfs/${rel}" "rootfs/${rel}" "./${rel}" "${rel}"; do
        if grep -qxF -- "$cand" "$DIST_LIST_FILE"; then
            printf '%s\n' "$cand"
            return 0
        fi
    done
    return 1
}

require_dist_path() {
    local rel="$1"
    if ! find_dist_member "$rel" >/dev/null; then
        echo "ERROR: dist tarball is missing $rel" >&2
        exit 1
    fi
}

# Create procd lock/run directories inside the extracted rootfs without
# following absolute host symlinks (OpenWrt often ships /var -> /tmp).
ensure_rootfs_runtime_dirs() {
    local root="$1"
    local var_path="$root/var"
    local resolved=""

    sudo mkdir -p "$root/tmp/lock" "$root/tmp/run" "$root/tmp/var"

    if [ -L "$var_path" ]; then
        resolved="$(sudo realpath -m "$var_path" 2>/dev/null || true)"
    elif [ -d "$var_path" ] || [ ! -e "$var_path" ]; then
        resolved="$var_path"
    fi

    # Keep created paths inside the extracted rootfs. An absolute /var -> /tmp
    # symlink would otherwise mkdir the runner's /tmp.
    case "$resolved" in
        "$root"|"$root"/*)
            sudo mkdir -p "$resolved/lock" "$resolved/run"
            ;;
        *)
            echo "NOTE: $var_path resolves outside the rootfs (${resolved:-unset}); using $root/tmp for procd locks"
            ;;
    esac
}

verify_dist_tarball() {
    DIST_TAR="${DIST_TAR:-$REPO_ROOT/dist/u60pro-openwrt-25.12.6-universal.tar.gz}"
    if [ ! -f "$DIST_TAR" ]; then
        echo "ERROR: dist packager did not produce $DIST_TAR" >&2
        exit 1
    fi
    echo "Verifying sysupgrade keep-list, first-boot restore script, and LuCI VPN apps in the dist tarball:"
    DIST_LIST_FILE="$(mktemp)"
    tar -tzf "$DIST_TAR" > "$DIST_LIST_FILE"
    grep -E 'etc/sysupgrade.conf|etc/uci-defaults/98-u60-vpn-sysupgrade-keep' "$DIST_LIST_FILE" || true

    local sysupgrade_member
    if ! sysupgrade_member="$(find_dist_member etc/sysupgrade.conf)"; then
        echo "ERROR: dist tarball is missing etc/sysupgrade.conf" >&2
        exit 1
    fi
    SYSUPGRADE_TMP="$(mktemp)"
    tar -xOzf "$DIST_TAR" "$sysupgrade_member" > "$SYSUPGRADE_TMP"
    local keep_path
    for keep_path in /etc/zerotier /etc/tailscale /var/lib/tailscale /etc/config/zerotier /etc/config/tailscale /etc/config/mitmcap /etc/mitmcap /etc/config/u60-updater; do
        if ! grep -qxF "$keep_path" "$SYSUPGRADE_TMP"; then
            echo "ERROR: dist /etc/sysupgrade.conf is missing $keep_path" >&2
            exit 1
        fi
    done
    require_dist_path etc/uci-defaults/98-u60-vpn-sysupgrade-keep

    # Same LuCI/VPN files already checked on the extracted raw rootfs; confirm
    # they survived packaging under the ./rootfs/ prefix.
    local rel
    for rel in \
        usr/bin/zerotier-one \
        usr/sbin/tailscale \
        etc/init.d/zerotier \
        etc/init.d/tailscale \
        etc/config/zerotier \
        etc/config/tailscale \
        www/luci-static/resources/view/zerotier/config.js \
        www/luci-static/resources/view/zerotier/interface.js \
        www/luci-static/resources/view/tailscale.js \
        usr/share/luci/menu.d/luci-app-zerotier.json \
        usr/share/luci/menu.d/luci-app-tailscale-community.json \
        usr/share/rpcd/acl.d/luci-app-zerotier.json \
        usr/share/rpcd/acl.d/luci-app-tailscale-community.json \
        usr/share/rpcd/ucode/tailscale.uc \
        usr/lib/lua/luci/i18n/zerotier.zh-cn.lmo \
        usr/lib/lua/luci/i18n/community.zh-cn.lmo
    do
        require_dist_path "$rel"
    done
}

if [ "${VERIFY_DIST_ONLY:-}" = "1" ]; then
    verify_dist_tarball
    echo "==> Dist tarball verification passed."
    exit 0
fi

RAW_ROOTFS="$REPO_ROOT/build/openwrt-25.12.6-stage5-raw-rootfs.tar.gz"
APK_DIR="$REPO_ROOT/build/custom-apks"
WORK_DIR="${WORK_DIR:-$REPO_ROOT/build/work}"       # same default as scripts/build-from-source.sh
OPENWRT_DIR="${OPENWRT_DIR:-$WORK_DIR/openwrt}"
APK_BIN="$OPENWRT_DIR/staging_dir/host/bin/apk"

for f in "$RAW_ROOTFS" "$APK_DIR/mitmcap-runtime.apk" "$APK_DIR/luci-app-mitmcap.apk"; do
    if [ ! -f "$f" ]; then
        echo "ERROR: missing $f (run build-from-source.sh and prepare-custom-build.sh first)" >&2
        exit 1
    fi
done
if [ ! -x "$APK_BIN" ]; then
    echo "ERROR: OpenWrt host apk tool not found at $APK_BIN" >&2
    exit 1
fi

ROOTFS_WORK="$(sudo mktemp -d /tmp/u60-rootfs.XXXXXX)"

echo "==> [1/4] Extracting raw rootfs ($(du -h "$RAW_ROOTFS" | cut -f1))"
sudo tar -xpzf "$RAW_ROOTFS" -C "$ROOTFS_WORK" --numeric-owner

echo "==> [2/4] Installing mitmcap .apk packages into the rootfs"
sudo env "IPKG_INSTROOT=$ROOTFS_WORK" "$APK_BIN" \
    --root "$ROOTFS_WORK" \
    --no-logfile \
    --preserve-env \
    add \
    --no-scripts \
    --no-network \
    --no-cache \
    --repositories-file /dev/null \
    --allow-untrusted \
    "$APK_DIR/mitmcap-runtime.apk" \
    "$APK_DIR/luci-app-mitmcap.apk"

echo "Verifying apk database registration:"
for pkg in mitmcap-runtime luci-app-mitmcap; do
    if ! sudo "$APK_BIN" --root "$ROOTFS_WORK" --no-logfile info --installed "$pkg"; then
        echo "ERROR: $pkg is not registered in the rootfs apk database" >&2
        exit 1
    fi
done

echo "==> [3/4] Enabling mitmcap init scripts (rootfs.mk-style rc.common enable)"
# Run #6/#8 logged:
#   procd.sh: line 54: .../var/lock/procd_mitmcap.lock: No such file or directory
#   flock: 1000: Bad file descriptor
# rc.common enable still created the rc.d symlinks, so those messages were
# non-fatal, but creating the lock dirs keeps enable quiet and deterministic.
ensure_rootfs_runtime_dirs "$ROOTFS_WORK"
(
    cd "$ROOTFS_WORK" || exit 1
    for name in mitmcap mitmcap-wifi; do
        script="./etc/init.d/$name"
        [ -f "$script" ] || continue
        grep -q '#!/bin/sh /etc/rc.common' "$script" || continue
        sudo env "IPKG_INSTROOT=$ROOTFS_WORK" bash ./etc/rc.common "$script" enable
        echo "Enabled $name"
    done
)
mitmcap_start_links=()
shopt -s nullglob
mitmcap_start_links=("$ROOTFS_WORK/etc/rc.d"/S[0-9][0-9]mitmcap)
shopt -u nullglob
if [ "${#mitmcap_start_links[@]}" -eq 0 ]; then
    echo "ERROR: /etc/rc.d start symlink for mitmcap was not created" >&2
    exit 1
fi

echo "==> [3b/4] Verifying LuCI ZeroTier/Tailscale apps in the built rootfs"
require_rootfs_path() {
    if [ ! -e "$ROOTFS_WORK/$1" ]; then
        echo "ERROR: expected rootfs path /$1 is missing" >&2
        exit 1
    fi
}
for pkg in zerotier tailscale luci-app-zerotier luci-app-tailscale-community \
           luci-i18n-zerotier-zh-cn luci-i18n-tailscale-community-zh-cn; do
    if ! sudo "$APK_BIN" --root "$ROOTFS_WORK" --no-logfile info --installed "$pkg" >/dev/null; then
        echo "ERROR: $pkg is not registered in the rootfs apk database" >&2
        exit 1
    fi
    echo "installed: $pkg"
done
require_rootfs_path usr/bin/zerotier-one
require_rootfs_path usr/sbin/tailscale
require_rootfs_path etc/init.d/zerotier
require_rootfs_path etc/init.d/tailscale
require_rootfs_path etc/config/zerotier
require_rootfs_path etc/config/tailscale
require_rootfs_path www/luci-static/resources/view/zerotier/config.js
require_rootfs_path www/luci-static/resources/view/zerotier/interface.js
require_rootfs_path www/luci-static/resources/view/tailscale.js
require_rootfs_path usr/share/luci/menu.d/luci-app-zerotier.json
require_rootfs_path usr/share/luci/menu.d/luci-app-tailscale-community.json
require_rootfs_path usr/share/rpcd/acl.d/luci-app-zerotier.json
require_rootfs_path usr/share/rpcd/acl.d/luci-app-tailscale-community.json
require_rootfs_path usr/share/rpcd/ucode/tailscale.uc
require_rootfs_path usr/lib/lua/luci/i18n/zerotier.zh-cn.lmo
require_rootfs_path usr/lib/lua/luci/i18n/community.zh-cn.lmo
if sudo grep -q 'fw_allow_input' "$ROOTFS_WORK/www/luci-static/resources/view/zerotier/config.js"; then
    echo "ERROR: luci-app-zerotier still contains ImmortalWrt firewall options" >&2
    exit 1
fi

echo "==> [4/4] Repacking raw rootfs and re-running the dist packager"
sudo tar -czf "$RAW_ROOTFS.new" -C "$ROOTFS_WORK" --numeric-owner .
sudo mv -f "$RAW_ROOTFS.new" "$RAW_ROOTFS"
echo "Repacked rootfs: $(du -h "$RAW_ROOTFS" | cut -f1)"

# Re-run the packager exactly as build-from-source.sh does (same default
# --base-url), reusing the SDK-compiled signaling runtime when present.
if [ -f "$REPO_ROOT/build/pycrate-runtime.zip" ]; then
    export U60_SIGNALING_RUNTIME_ZIP="$REPO_ROOT/build/pycrate-runtime.zip"
fi
python3 "$REPO_ROOT/scripts/package-installer.py"

# Overlay files (sysupgrade keep-list + first-boot restore) are merged by the
# packager, so check the published tarball rather than the raw OpenWrt rootfs.
verify_dist_tarball

echo "==> Custom apk packages installed and dist/ repackaged."
