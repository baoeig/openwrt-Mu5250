#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# ==============================================================================
# Fork-only CI helper (baoeig/openwrt-Mu5250): stage ephemeral build-time
# customizations in the GitHub Actions runner workspace BEFORE
# ./scripts/build-from-source.sh runs. Nothing staged here is ever committed,
# so the daily `git merge upstream/main` stays conflict-free.
#
# What it does:
#   1. Overlays https://github.com/baoeig/luci-app-u60-updater rootfs-overlay/.
#   2. Writes rootfs-overlay/etc/u60-updater-version build metadata.
#   3. Ensures ZeroTier/Tailscale state dirs are listed in
#      rootfs-overlay/etc/sysupgrade.conf (deduplicated) so u60-install.sh
#      preserves node identities across upgrades.
#   4. Stages a first-boot uci-defaults script replicating luci-app-mitmcap's
#      on-device post-install (user/group + UCI defaults), which the package
#      itself skips when installed offline into an image rootfs.
#   5. Downloads and checksum-verifies the latest baoeig/openwrt-mitmcap-u60pro
#      release .apk files into build/custom-apks/ (fail fast, before the long
#      OpenWrt compile). They are installed into the rootfs afterwards by
#      .github/scripts/install-custom-apks.sh.
#   6. Enables extra official OpenWrt 25.12 packages in the workspace copy of
#      configs/u60-b31-stage5.config: zerotier, tailscale, and python3 (the
#      feed dependency declared by mitmcap-runtime.apk; its other dependency
#      libgcc1 plus luci-app-mitmcap's firewall4/luci-base are already =y).
#
# Required environment: UPSTREAM_SHA, SHORT_SHA, RELEASE_TAG.
# ==============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

: "${UPSTREAM_SHA:?UPSTREAM_SHA is required (full upstream commit sha)}"
: "${SHORT_SHA:?SHORT_SHA is required (7-char upstream sha)}"
: "${RELEASE_TAG:?RELEASE_TAG is required (e.g. u60-abcdef0)}"

U60_UPDATER_REPO="${U60_UPDATER_REPO:-https://github.com/baoeig/luci-app-u60-updater.git}"
MITMCAP_REPO="${MITMCAP_REPO:-baoeig/openwrt-mitmcap-u60pro}"
MITMCAP_DL_BASE="https://github.com/$MITMCAP_REPO/releases/latest/download"
APK_DIR="$REPO_ROOT/build/custom-apks"
CONFIG_FILE="$REPO_ROOT/configs/u60-b31-stage5.config"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# ------------------------------------------------------------------------------
# 1. Overlay baoeig/luci-app-u60-updater rootfs-overlay/. (cp -a keeps modes,
#    executable bits and symlinks).
# ------------------------------------------------------------------------------
echo "==> [1/6] Injecting luci-app-u60-updater rootfs overlay"
git clone --depth 1 "$U60_UPDATER_REPO" "$TMP_DIR/u60-updater"
if [ -d "$TMP_DIR/u60-updater/rootfs-overlay" ]; then
    cp -a "$TMP_DIR/u60-updater/rootfs-overlay/." "$REPO_ROOT/rootfs-overlay/"
    echo "Overlayed files from $U60_UPDATER_REPO:"
    (cd "$TMP_DIR/u60-updater/rootfs-overlay" && find . -mindepth 1 | sort)
else
    echo "WARNING: $U60_UPDATER_REPO contains no rootfs-overlay/ yet; only" \
         "the /etc/u60-updater-version metadata file is injected." >&2
fi

# ------------------------------------------------------------------------------
# 2. Build metadata consumed by luci-app-u60-updater.
# ------------------------------------------------------------------------------
echo "==> [2/6] Writing rootfs-overlay/etc/u60-updater-version"
BUILD_TIME="$(TZ=Asia/Singapore date --iso-8601=seconds)"
{
    echo "UPSTREAM_SHA=$UPSTREAM_SHA"
    echo "UPSTREAM_SHORT=$SHORT_SHA"
    echo "RELEASE_TAG=$RELEASE_TAG"
    echo "BUILD_TIME=$BUILD_TIME"
} > "$REPO_ROOT/rootfs-overlay/etc/u60-updater-version"
cat "$REPO_ROOT/rootfs-overlay/etc/u60-updater-version"

# ------------------------------------------------------------------------------
# 3. Preserve ZeroTier/Tailscale node identities across sysupgrades:
#    u60-install.sh copies every path listed in the old root's
#    /etc/sysupgrade.conf into the new root.
# ------------------------------------------------------------------------------
echo "==> [3/6] Ensuring VPN state dirs are listed in etc/sysupgrade.conf"
SYSUPGRADE_CONF="$REPO_ROOT/rootfs-overlay/etc/sysupgrade.conf"
if [ ! -f "$SYSUPGRADE_CONF" ]; then
    {
        echo "## This file contains files and directories that should"
        echo "## be preserved during an upgrade."
    } > "$SYSUPGRADE_CONF"
fi
# Guarantee the file ends with a newline before appending.
[ -z "$(tail -c 1 "$SYSUPGRADE_CONF")" ] || echo >> "$SYSUPGRADE_CONF"
for keep_path in /etc/zerotier /etc/tailscale /var/lib/tailscale; do
    if ! grep -qxF "$keep_path" "$SYSUPGRADE_CONF"; then
        echo "$keep_path" >> "$SYSUPGRADE_CONF"
    fi
done
cat "$SYSUPGRADE_CONF"

# ------------------------------------------------------------------------------
# 4. First-boot replica of luci-app-mitmcap's on-device post-install script.
#    The packaged post-install starts with `[ -n "${IPKG_INSTROOT}" ] && exit 0`
#    so it intentionally does nothing when the .apk is installed offline into
#    an image rootfs; the service account and UCI defaults must therefore be
#    created on the device. /etc/init.d/boot sources and then deletes every
#    file in /etc/uci-defaults/ on first boot.
# ------------------------------------------------------------------------------
echo "==> [4/6] Staging first-boot uci-defaults for mitmcap"
mkdir -p "$REPO_ROOT/rootfs-overlay/etc/uci-defaults"
cat > "$REPO_ROOT/rootfs-overlay/etc/uci-defaults/99-u60-mitmcap-firstboot" <<'EOF'
#!/bin/sh
# Ephemeral fork customization (baoeig/openwrt-Mu5250 CI): replicates the
# on-device post-install of luci-app-mitmcap for image-preinstalled setups.
[ -f /etc/init.d/mitmcap ] || exit 0
# shellcheck source=/dev/null
. /lib/functions.sh
if [ -f /etc/config/mitmcap ] && ! uci -q get mitmcap.reloc >/dev/null; then
	uci set mitmcap.reloc=reloc
	uci set mitmcap.reloc.enabled='0'
	uci set mitmcap.reloc.accuracy='25'
	uci set mitmcap.reloc.random_radius='0'
	uci commit mitmcap
fi
group_exists mitmcap || group_add_next mitmcap >/dev/null
user_exists mitmcap || user_add mitmcap '' "$(grep '^mitmcap:' /etc/group | cut -d: -f3)" mitmcap /var/run/mitmcap /bin/false
exit 0
EOF

# ------------------------------------------------------------------------------
# 5. Download + verify the latest mitmcap release packages (fail fast).
# ------------------------------------------------------------------------------
echo "==> [5/6] Downloading latest $MITMCAP_REPO release .apk files"
mkdir -p "$APK_DIR"
for f in mitmcap-runtime.apk luci-app-mitmcap.apk SHA256SUMS; do
    curl --fail --location --silent --show-error \
        --retry 3 --retry-delay 2 --retry-all-errors \
        --proto '=https' --proto-redir '=https' \
        -o "$APK_DIR/$f" "$MITMCAP_DL_BASE/$f"
done
(cd "$APK_DIR" && sha256sum -c SHA256SUMS)

MITMCAP_TAG_URL="$(curl --fail --location --silent --show-error --head \
    --proto '=https' --proto-redir '=https' \
    -o /dev/null -w '%{url_effective}' \
    "https://github.com/$MITMCAP_REPO/releases/latest")"
MITMCAP_TAG="${MITMCAP_TAG_URL##*/}"
echo "$MITMCAP_TAG" > "$APK_DIR/mitmcap-release-tag"
echo "Verified $MITMCAP_REPO release: $MITMCAP_TAG"
if [ -n "${GITHUB_OUTPUT:-}" ]; then
    echo "mitmcap_tag=$MITMCAP_TAG" >> "$GITHUB_OUTPUT"
fi

# ------------------------------------------------------------------------------
# 6. Enable extra official OpenWrt 25.12 packages in the workspace config.
#    scripts/build-from-source.sh copies this file to .config and runs
#    `make defconfig`, which auto-selects their feed dependencies.
# ------------------------------------------------------------------------------
echo "==> [6/6] Enabling zerotier/tailscale/python3 in $(basename "$CONFIG_FILE")"
enable_pkg() {
    local sym="CONFIG_PACKAGE_$1"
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
enable_pkg zerotier
enable_pkg tailscale
enable_pkg python3

echo "==> Ephemeral fork customizations staged successfully."
