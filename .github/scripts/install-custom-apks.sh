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
# Requires passwordless sudo (GitHub Actions runner) to preserve root
# ownership and permissions inside the rootfs tarball.
# ==============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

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
cleanup() { sudo rm -rf "$ROOTFS_WORK"; }
trap cleanup EXIT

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
if ! find "$ROOTFS_WORK/etc/rc.d" -maxdepth 1 -name 'S[0-9][0-9]mitmcap' | grep -q .; then
    echo "ERROR: /etc/rc.d start symlink for mitmcap was not created" >&2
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

echo "==> Custom apk packages installed and dist/ repackaged."
