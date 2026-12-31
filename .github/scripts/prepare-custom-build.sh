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
#   3. Ensures ZeroTier/Tailscale state paths plus bundled mitmcap and
#      u60-updater config paths are listed in rootfs-overlay/etc/sysupgrade.conf
#      (deduplicated) so a fresh install records them for later upgrades.
#   4. Stages first-boot uci-defaults scripts:
#        - luci-app-mitmcap on-device post-install replica
#        - durable re-apply of the keep-list, plus a one-shot restore of
#          VPN identity files and bundled mitmcap/u60-updater state from the
#          U60 A/B rollback slot when u60-install.sh copied an older
#          /etc/sysupgrade.conf over the image
#   5. Downloads and checksum-verifies the latest baoeig/openwrt-mitmcap-u60pro
#      release .apk files into build/custom-apks/ (fail fast, before the long
#      OpenWrt compile). They are installed into the rootfs afterwards by
#      .github/scripts/install-custom-apks.sh.
#   6. Pre-seeds the OpenWrt tree that build-from-source.sh will reuse, and
#      drops a pinned, patched ImmortalWrt luci-app-zerotier into package/.
#      Official OpenWrt 25.12 LuCI already ships luci-app-tailscale-community.
#   7. Enables extra packages in the workspace copy of
#      configs/u60-b31-stage5.config: zerotier, tailscale, python3,
#      luci-app-zerotier, luci-i18n-zerotier-zh-cn,
#      luci-app-tailscale-community, luci-i18n-tailscale-community-zh-cn.
#   8. Enables CONFIG_DEVEL + CONFIG_CCACHE, points OpenWrt downloads and
#      ccache at build/cache/{dl,ccache}, and pins OpenWrt source mtimes so
#      a restored host-tools/toolchain cache is reused. See
#      .github/scripts/openwrt-ci-cache.sh.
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

# Same defaults as scripts/build-from-source.sh so the pre-seeded tree is reused.
if [ -z "${WORK_DIR:-}" ]; then
    case "$REPO_ROOT" in
        *[[:space:]]*) WORK_DIR="${HOME:-/tmp}/.cache/u60-openwrt-work" ;;
        *) WORK_DIR="$REPO_ROOT/build/work" ;;
    esac
fi
OPENWRT_DIR="${OPENWRT_DIR:-$WORK_DIR/openwrt}"
OPENWRT_TAG="${OPENWRT_TAG:-v25.12.6}"

# Fail before any network work if a previous cache restore created this path
# without a git checkout. git clone cannot reuse a non-empty non-repo dir.
if [ -d "$OPENWRT_DIR" ] && [ ! -d "$OPENWRT_DIR/.git" ]; then
    echo "ERROR: $OPENWRT_DIR exists but is not an OpenWrt git checkout." >&2
    echo "Refusing to continue: a cache restore into this path before clone" >&2
    echo "would make git clone fail with 'already exists and is not empty'." >&2
    exit 1
fi

# ImmortalWrt luci-app-zerotier, pinned to the commit inspected for this change.
# Official OpenWrt 25.12 LuCI has no luci-app-zerotier.
ZEROTIER_LUCI_REPO="${ZEROTIER_LUCI_REPO:-https://github.com/immortalwrt/luci.git}"
ZEROTIER_LUCI_COMMIT="d350e7c51abb1a82488bc9c90ba65e4c5604e8b9"
ZEROTIER_LUCI_PATCH="$REPO_ROOT/.github/patches/luci-app-zerotier-official-init-compat.patch"
ZEROTIER_LUCI_PATCH_SHA256="2b66d547ff353069410516fe5846dde933b30ef050f45a83aef7be24ccb71786"

# VPN identities plus firmware-bundled mitmcap / u60-updater state.
# u60-install.sh skips copying /etc/config/* files that the new image already
# ships (recorded under /usr/share/u60/firmware-configs/) unless the old
# slot's /etc/sysupgrade.conf lists them. /etc/mitmcap holds the capture CA.
SYSUPGRADE_KEEP_PATHS="/etc/zerotier /etc/tailscale /var/lib/tailscale /etc/config/zerotier /etc/config/tailscale /etc/config/mitmcap /etc/mitmcap /etc/config/u60-updater"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

retry() {
    local attempts="$1"
    shift
    local n=1
    local delay=2
    until "$@"; do
        if [ "$n" -ge "$attempts" ]; then
            echo "ERROR: command failed after ${attempts} attempts: $*" >&2
            return 1
        fi
        echo "WARNING: attempt ${n}/${attempts} failed: $*; retrying in ${delay}s" >&2
        sleep "$delay"
        n=$((n + 1))
        delay=$((delay * 2))
    done
}

git_clone_retry() {
    local dest="${!#}"
    local n=1
    local delay=2
    local attempts=4
    while true; do
        if git clone "$@"; then
            return 0
        fi
        rm -rf "$dest"
        if [ "$n" -ge "$attempts" ]; then
            echo "ERROR: git clone failed after ${attempts} attempts: $*" >&2
            return 1
        fi
        echo "WARNING: git clone attempt ${n}/${attempts} failed; retrying in ${delay}s" >&2
        sleep "$delay"
        n=$((n + 1))
        delay=$((delay * 2))
    done
}

# ------------------------------------------------------------------------------
# 1. Overlay baoeig/luci-app-u60-updater rootfs-overlay/. (cp -a keeps modes,
#    executable bits and symlinks).
# ------------------------------------------------------------------------------
echo "==> [1/8] Injecting luci-app-u60-updater rootfs overlay"
git_clone_retry --depth 1 "$U60_UPDATER_REPO" "$TMP_DIR/u60-updater"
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
echo "==> [2/8] Writing rootfs-overlay/etc/u60-updater-version"
BUILD_TIME="$(TZ=Asia/Singapore date --iso-8601=seconds)"
{
    echo "UPSTREAM_SHA=$UPSTREAM_SHA"
    echo "UPSTREAM_SHORT=$SHORT_SHA"
    echo "RELEASE_TAG=$RELEASE_TAG"
    echo "BUILD_TIME=$BUILD_TIME"
} > "$REPO_ROOT/rootfs-overlay/etc/u60-updater-version"
cat "$REPO_ROOT/rootfs-overlay/etc/u60-updater-version"

# ------------------------------------------------------------------------------
# 3. Preserve ZeroTier/Tailscale node identities and bundled mitmcap /
#    u60-updater state across sysupgrades: u60-install.sh copies every path
#    listed in the old root's /etc/sysupgrade.conf into the new root.
#    Official zerotier stores the node secret in UCI (/etc/config/zerotier);
#    official tailscale stores node state in /etc/tailscale/tailscaled.state.
#    The extra UCI paths keep the enabled flag and network membership across
#    upgrades as well. mitmcap and luci-app-u60-updater are baked into the
#    image, so their /etc/config files are treated as firmware defaults and
#    would otherwise revert on upgrade unless listed here. /etc/mitmcap keeps
#    the capture CA so previously trusted clients keep working.
# ------------------------------------------------------------------------------
echo "==> [3/8] Ensuring sysupgrade keep-list paths are listed in etc/sysupgrade.conf"
SYSUPGRADE_CONF="$REPO_ROOT/rootfs-overlay/etc/sysupgrade.conf"
mkdir -p "$(dirname "$SYSUPGRADE_CONF")"
if [ ! -f "$SYSUPGRADE_CONF" ]; then
    {
        echo "## This file contains files and directories that should"
        echo "## be preserved during an upgrade."
    } > "$SYSUPGRADE_CONF"
fi
# Guarantee the file ends with a newline before appending.
[ -z "$(tail -c 1 "$SYSUPGRADE_CONF")" ] || echo >> "$SYSUPGRADE_CONF"
for keep_path in $SYSUPGRADE_KEEP_PATHS; do
    if ! grep -qxF "$keep_path" "$SYSUPGRADE_CONF"; then
        echo "$keep_path" >> "$SYSUPGRADE_CONF"
    fi
done
cat "$SYSUPGRADE_CONF"

# ------------------------------------------------------------------------------
# 4. First-boot uci-defaults. /etc/init.d/boot sources and then deletes every
#    file in /etc/uci-defaults/ on first boot (START=10, before tailscale 80
#    and zerotier 90).
# ------------------------------------------------------------------------------
echo "==> [4/8] Staging first-boot uci-defaults scripts"
mkdir -p "$REPO_ROOT/rootfs-overlay/etc/uci-defaults"

# 4a. Replica of luci-app-mitmcap's on-device post-install script.
#     The packaged post-install starts with `[ -n "${IPKG_INSTROOT}" ] && exit 0`
#     so it intentionally does nothing when the .apk is installed offline into
#     an image rootfs; the service account and UCI defaults must therefore be
#     created on the device.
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

# 4b. Durable keep-list + one-shot restore of VPN identities and bundled
#     mitmcap / u60-updater state.
#     u60-install.sh copies the OLD slot's /etc/sysupgrade.conf over the new
#     image, then preserves only the paths listed in that OLD file. After the
#     first boot of this firmware the keep-list is rewritten, so later
#     upgrades preserve state. If this boot is the upgrade that lost the
#     keep-list, the previous A/B slot is still mounted at
#     /data/openwrt-custom (previous_rootfs) and identities / bundled configs
#     are copied back. A --reset-config install keeps the image keep-list, so
#     this restore is skipped.
cat > "$REPO_ROOT/rootfs-overlay/etc/uci-defaults/98-u60-vpn-sysupgrade-keep" <<'EOF'
#!/bin/sh
# Ephemeral fork customization (baoeig/openwrt-Mu5250 CI): keep ZeroTier and
# Tailscale identities plus bundled mitmcap / u60-updater state across
# u60-install.sh upgrades. BusyBox ash compatible.

vpn_keep_paths="/etc/zerotier /etc/tailscale /var/lib/tailscale /etc/config/zerotier /etc/config/tailscale"
bundled_keep_paths="/etc/config/mitmcap /etc/mitmcap /etc/config/u60-updater"
keep_paths="$vpn_keep_paths $bundled_keep_paths"
conf="/etc/sysupgrade.conf"
prev_file="/data/openwrt-custom/state/previous_rootfs"

missing_vpn=0
missing_bundled=0
if [ ! -f "$conf" ]; then
	missing_vpn=1
	missing_bundled=1
else
	for keep_path in $vpn_keep_paths; do
		grep -qxF "$keep_path" "$conf" || missing_vpn=1
	done
	for keep_path in $bundled_keep_paths; do
		grep -qxF "$keep_path" "$conf" || missing_bundled=1
	done
fi

# Restore identities from the rollback slot only when the VPN keep-list was
# lost (upgrade from a firmware whose sysupgrade.conf lacked these paths) and
# the new root has not already received them.
if [ "$missing_vpn" -eq 1 ] && [ -f "$prev_file" ]; then
	prev="$(cat "$prev_file" 2>/dev/null || true)"
	case "$prev" in
		/data/openwrt-custom/versions/*)
			if [ -d "$prev" ] && [ "$prev" != "/" ]; then
				# ZeroTier node secret lives in UCI on official OpenWrt.
				if [ -f "$prev/etc/config/zerotier" ]; then
					new_secret="$(uci -q get zerotier.global.secret 2>/dev/null || true)"
					old_secret="$(uci -c "$prev/etc/config" -q get zerotier.global.secret 2>/dev/null || true)"
					if [ -z "$new_secret" ] && [ -n "$old_secret" ]; then
						cp -pf "$prev/etc/config/zerotier" /etc/config/zerotier
					fi
				fi
				if [ -d "$prev/etc/zerotier" ] && [ ! -d /etc/zerotier ]; then
					mkdir -p /etc/zerotier
					cp -prf "$prev/etc/zerotier/." /etc/zerotier/
				fi
				# Tailscale node state. Official default is /etc/tailscale/tailscaled.state.
				if [ -f "$prev/etc/config/tailscale" ] && [ ! -f /etc/tailscale/tailscaled.state ] && [ ! -f /var/lib/tailscale/tailscaled.state ]; then
					cp -pf "$prev/etc/config/tailscale" /etc/config/tailscale
				fi
				if [ -d "$prev/etc/tailscale" ] && [ ! -f /etc/tailscale/tailscaled.state ]; then
					mkdir -p /etc/tailscale
					cp -prf "$prev/etc/tailscale/." /etc/tailscale/
				fi
				if [ -d "$prev/var/lib/tailscale" ] && [ ! -d /var/lib/tailscale ]; then
					mkdir -p /var/lib/tailscale
					cp -prf "$prev/var/lib/tailscale/." /var/lib/tailscale/
				fi
			fi
			;;
	esac
fi

# mitmcap and luci-app-u60-updater ship in the image, so u60-install.sh treats
# their UCI files as firmware defaults and skips the old-slot copy unless the
# previous sysupgrade.conf listed them. Restore those files (and the mitmcap
# CA directory) from the rollback slot on the upgrade that first adds the
# keep-list entries. Overwrite the image defaults: they are not empty.
if [ "$missing_bundled" -eq 1 ] && [ -f "$prev_file" ]; then
	prev="$(cat "$prev_file" 2>/dev/null || true)"
	case "$prev" in
		/data/openwrt-custom/versions/*)
			if [ -d "$prev" ] && [ "$prev" != "/" ]; then
				if [ -f "$prev/etc/config/mitmcap" ]; then
					cp -pf "$prev/etc/config/mitmcap" /etc/config/mitmcap
				fi
				if [ -d "$prev/etc/mitmcap" ]; then
					mkdir -p /etc/mitmcap
					cp -prf "$prev/etc/mitmcap/." /etc/mitmcap/
				fi
				if [ -f "$prev/etc/config/u60-updater" ]; then
					cp -pf "$prev/etc/config/u60-updater" /etc/config/u60-updater
				fi
			fi
			;;
	esac
fi

if [ ! -f "$conf" ]; then
	{
		echo "## This file contains files and directories that should"
		echo "## be preserved during an upgrade."
	} > "$conf"
fi
# BusyBox command substitution strips trailing newlines, so an empty result
# from tail -c 1 means the file already ends with a newline (or is empty).
if [ -s "$conf" ] && [ -n "$(tail -c 1 "$conf")" ]; then
	echo >> "$conf"
fi
for keep_path in $keep_paths; do
	grep -qxF "$keep_path" "$conf" || echo "$keep_path" >> "$conf"
done

exit 0
EOF

# ------------------------------------------------------------------------------
# 5. Download + verify the latest mitmcap release packages (fail fast).
# ------------------------------------------------------------------------------
echo "==> [5/8] Downloading latest $MITMCAP_REPO release .apk files"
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
# 6. Pre-seed the OpenWrt tree and stage pinned luci-app-zerotier.
#    build-from-source.sh clones OpenWrt only when $OPENWRT_DIR/.git is absent,
#    then runs feeds update/install, copies the config, and runs make defconfig.
#    The LuCI app must already sit in package/ before defconfig, otherwise
#    CONFIG_PACKAGE_luci-app-zerotier is dropped as an unknown symbol.
# ------------------------------------------------------------------------------
echo "==> [6/8] Staging pinned luci-app-zerotier into the OpenWrt package tree"
if [ ! -f "$ZEROTIER_LUCI_PATCH" ]; then
    echo "ERROR: missing $ZEROTIER_LUCI_PATCH" >&2
    exit 1
fi
echo "$ZEROTIER_LUCI_PATCH_SHA256  $ZEROTIER_LUCI_PATCH" | sha256sum -c -

# Cache restore later writes staging_dir/build_dir into this tree. Clone NOW
# so those restored paths land inside an existing git checkout.
if [ ! -d "$OPENWRT_DIR/.git" ]; then
    mkdir -p "$(dirname "$OPENWRT_DIR")"
    git_clone_retry --depth 1 -b "$OPENWRT_TAG" https://github.com/openwrt/openwrt.git "$OPENWRT_DIR"
fi

git_clone_retry --filter=blob:none --sparse --no-checkout "$ZEROTIER_LUCI_REPO" "$TMP_DIR/immortalwrt-luci"
git -C "$TMP_DIR/immortalwrt-luci" sparse-checkout set applications/luci-app-zerotier
retry 4 git -C "$TMP_DIR/immortalwrt-luci" fetch --depth 1 origin "$ZEROTIER_LUCI_COMMIT"
git -C "$TMP_DIR/immortalwrt-luci" checkout --detach "$ZEROTIER_LUCI_COMMIT"
got_commit="$(git -C "$TMP_DIR/immortalwrt-luci" rev-parse HEAD)"
if [ "$got_commit" != "$ZEROTIER_LUCI_COMMIT" ]; then
    echo "ERROR: luci-app-zerotier commit mismatch: got $got_commit" >&2
    exit 1
fi

ZT_APP_SRC="$TMP_DIR/immortalwrt-luci/applications/luci-app-zerotier"
for req in \
    Makefile \
    htdocs/luci-static/resources/view/zerotier/config.js \
    htdocs/luci-static/resources/view/zerotier/interface.js \
    root/usr/share/luci/menu.d/luci-app-zerotier.json \
    root/usr/share/rpcd/acl.d/luci-app-zerotier.json \
    root/etc/uci-defaults/40_luci-zerotier \
    po/zh_Hans/zerotier.po
do
    if [ ! -f "$ZT_APP_SRC/$req" ]; then
        echo "ERROR: pinned luci-app-zerotier is missing $req" >&2
        exit 1
    fi
done

# Patch a copy: Makefile include path for package/, and drop ImmortalWrt-only
# firewall / per-network enable options that the official zerotier init ignores.
cp -a "$ZT_APP_SRC" "$TMP_DIR/luci-app-zerotier"
patch -p1 -d "$TMP_DIR/luci-app-zerotier" --fuzz=0 < "$ZEROTIER_LUCI_PATCH"
luci_mk_include="include \$(TOPDIR)/feeds/luci/luci.mk"
grep -Fq "$luci_mk_include" "$TMP_DIR/luci-app-zerotier/Makefile"
if grep -q 'fw_allow_input' "$TMP_DIR/luci-app-zerotier/htdocs/luci-static/resources/view/zerotier/config.js"; then
    echo "ERROR: luci-app-zerotier patch did not remove ImmortalWrt firewall options" >&2
    exit 1
fi

rm -rf "$OPENWRT_DIR/package/luci-app-zerotier"
mkdir -p "$OPENWRT_DIR/package"
cp -a "$TMP_DIR/luci-app-zerotier" "$OPENWRT_DIR/package/luci-app-zerotier"
echo "Staged luci-app-zerotier $ZEROTIER_LUCI_COMMIT into $OPENWRT_DIR/package/luci-app-zerotier"

# ------------------------------------------------------------------------------
# 7. Enable extra packages in the workspace config.
#    scripts/build-from-source.sh copies this file to .config and runs
#    `make defconfig`, which auto-selects feed dependencies (kmod-tun, ip, ...).
# ------------------------------------------------------------------------------
echo "==> [7/8] Enabling VPN daemons, LuCI apps, zh_Hans translations, and python3 in $(basename "$CONFIG_FILE")"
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
enable_pkg luci-app-zerotier
enable_pkg luci-i18n-zerotier-zh-cn
enable_pkg luci-app-tailscale-community
enable_pkg luci-i18n-tailscale-community-zh-cn

# ------------------------------------------------------------------------------
# 8. CI-only compiler cache + download folder. CONFIG_CCACHE is invisible to
#    kconfig unless CONFIG_DEVEL=y, and make defconfig drops it otherwise.
#    Source mtimes are pinned after every tree edit so restored OpenWrt
#    stamps can skip the host-tools/toolchain rebuild.
# ------------------------------------------------------------------------------
echo "==> [8/8] Enabling OpenWrt ccache and preparing download/ccache directories"
CONFIG_FILE="$CONFIG_FILE" OPENWRT_DIR="$OPENWRT_DIR" \
    "$REPO_ROOT/.github/scripts/openwrt-ci-cache.sh" enable-config
CONFIG_FILE="$CONFIG_FILE" OPENWRT_DIR="$OPENWRT_DIR" \
    "$REPO_ROOT/.github/scripts/openwrt-ci-cache.sh" prepare-tree

echo "==> Ephemeral fork customizations staged successfully."
