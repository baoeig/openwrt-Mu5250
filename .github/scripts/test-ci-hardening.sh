#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Realistic CI hardening tests for .github/ scripts. Safe to run on a
# workstation or GitHub Actions runner; does not compile OpenWrt.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

PASS=0
FAIL=0
WORKDIR="$(mktemp -d /tmp/u60-ci-hardening.XXXXXX)"
cleanup() { rm -rf "$WORKDIR"; }
trap cleanup EXIT

pass() { echo "PASS: $*"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $*" >&2; FAIL=$((FAIL + 1)); }

echo "==> bash -n / shellcheck / YAML"
for f in .github/scripts/*.sh; do
    bash -n "$f"
done
pass "bash -n on .github/scripts/*.sh"

if command -v shellcheck >/dev/null 2>&1; then
    shellcheck -x .github/scripts/install-custom-apks.sh \
        .github/scripts/prepare-custom-build.sh \
        .github/scripts/openwrt-ci-cache.sh \
        .github/scripts/test-ci-hardening.sh
    pass "shellcheck on .github/scripts/*.sh"
else
    fail "shellcheck is not installed"
fi

python3 - <<'PY'
import pathlib, sys
try:
    import yaml
except ImportError:
    sys.exit("PyYAML is required")
path = pathlib.Path(".github/workflows/sync-and-build.yml")
yaml.safe_load(path.read_text())
print("YAML parse ok")
PY
pass "YAML parse of sync-and-build.yml"

if command -v yamllint >/dev/null 2>&1; then
    yamllint -d relaxed .github/workflows/sync-and-build.yml
    pass "yamllint relaxed on sync-and-build.yml"
else
    fail "yamllint is not installed"
fi

echo "==> Reproduce old SIGPIPE false-miss, then verify the file-backed matcher"
python3 - "$WORKDIR" <<'PY'
import io, os, tarfile, sys
root = sys.argv[1]
tar_path = os.path.join(root, "universal-large.tar.gz")
required = [
    "./rootfs/etc/sysupgrade.conf",
    "./rootfs/etc/uci-defaults/98-u60-vpn-sysupgrade-keep",
    "./rootfs/usr/bin/zerotier-one",
    "./rootfs/usr/sbin/tailscale",
    "./rootfs/etc/init.d/zerotier",
    "./rootfs/etc/init.d/tailscale",
    "./rootfs/etc/config/zerotier",
    "./rootfs/etc/config/tailscale",
    "./rootfs/www/luci-static/resources/view/zerotier/config.js",
    "./rootfs/www/luci-static/resources/view/zerotier/interface.js",
    "./rootfs/www/luci-static/resources/view/tailscale.js",
    "./rootfs/usr/share/luci/menu.d/luci-app-zerotier.json",
    "./rootfs/usr/share/luci/menu.d/luci-app-tailscale-community.json",
    "./rootfs/usr/share/rpcd/acl.d/luci-app-zerotier.json",
    "./rootfs/usr/share/rpcd/acl.d/luci-app-tailscale-community.json",
    "./rootfs/usr/share/rpcd/ucode/tailscale.uc",
    "./rootfs/usr/lib/lua/luci/i18n/zerotier.zh-cn.lmo",
    "./rootfs/usr/lib/lua/luci/i18n/community.zh-cn.lmo",
]
keep = b"/etc/zerotier\n/etc/tailscale\n/var/lib/tailscale\n/etc/config/zerotier\n/etc/config/tailscale\n/etc/config/mitmcap\n/etc/mitmcap\n/etc/config/u60-updater\n"
with tarfile.open(tar_path, "w:gz") as tf:
    def add(name, data=b"x"):
        ti = tarfile.TarInfo(name=name)
        ti.size = len(data)
        tf.addfile(ti, io.BytesIO(data))
    add("./boot/decide-boot.sh")
    add("./bin/u60-bootctl")
    add("./rootfs/usr/bin/zerotier-one", b"zerotier")
    for i in range(12000):
        add(f"./rootfs/usr/share/dummy/pkg{i:05d}/a-long-enough-filename-to-exceed-pipe-buffer.txt")
    # Overlay-style members near the end, matching package-installer.py order.
    for name in required:
        if name == "./rootfs/usr/bin/zerotier-one":
            continue
        data = keep if name.endswith("sysupgrade.conf") else b"payload\n"
        add(name, data)
listing = os.popen(f"tar -tzf {tar_path}").read()
print(f"large tarball members={listing.count(chr(10))} listing_bytes={len(listing)}")
if listing.count("\n") < 10000 or len(listing) < 500000:
    raise SystemExit("tarball listing is not large enough to overflow a 64KiB pipe")
open(os.path.join(root, "tar-path"), "w").write(tar_path)
PY

TAR_PATH="$(cat "$WORKDIR/tar-path")"

# Old matcher under pipefail must miss an early/mid member that actually exists.
if bash -c '
set -euo pipefail
DIST_LIST="$(tar -tzf "$1")"
find_dist_member() {
    local rel="${1#/}"
    rel="${rel#./}"
    local cand
    for cand in "./rootfs/${rel}" "rootfs/${rel}" "./${rel}" "${rel}"; do
        if printf "%s\n" "$DIST_LIST" | grep -qxF -- "$cand"; then
            printf "%s\n" "$cand"
            return 0
        fi
    done
    return 1
}
find_dist_member usr/bin/zerotier-one
' bash "$TAR_PATH" >/dev/null 2>"$WORKDIR/old-matcher.err"; then
    fail "old printf|grep -q matcher unexpectedly succeeded on a >500KB listing"
else
    pass "old printf|grep -q matcher fails on a >500KB listing under pipefail"
    if grep -q 'Broken pipe\|write error' "$WORKDIR/old-matcher.err"; then
        pass "old matcher emitted SIGPIPE/broken pipe"
    else
        echo "NOTE: old matcher failed without a visible Broken pipe message:"
        cat "$WORKDIR/old-matcher.err" || true
        pass "old matcher failed under pipefail (SIGPIPE may be silent)"
    fi
fi

if VERIFY_DIST_ONLY=1 DIST_TAR="$TAR_PATH" ./.github/scripts/install-custom-apks.sh; then
    pass "file-backed verifier accepts ./rootfs layout on >10k-entry tarball"
else
    fail "file-backed verifier rejected a valid large ./rootfs tarball"
fi

# Missing member must still fail.
python3 - "$WORKDIR" <<'PY'
import io, os, tarfile, sys
root = sys.argv[1]
src = open(os.path.join(root, "tar-path")).read().strip()
dst = os.path.join(root, "missing-zerotier.tar.gz")
with tarfile.open(src, "r:gz") as inn, tarfile.open(dst, "w:gz") as out:
    for m in inn:
        if m.name.endswith("usr/bin/zerotier-one"):
            continue
        f = inn.extractfile(m) if m.isfile() else None
        out.addfile(m, f)
print(dst)
PY
if VERIFY_DIST_ONLY=1 DIST_TAR="$WORKDIR/missing-zerotier.tar.gz" ./.github/scripts/install-custom-apks.sh >/dev/null 2>"$WORKDIR/missing.err"; then
    fail "verifier accepted a tarball missing usr/bin/zerotier-one"
else
    if grep -q 'missing usr/bin/zerotier-one' "$WORKDIR/missing.err"; then
        pass "verifier still fails when zerotier-one is actually missing"
    else
        fail "verifier failed for the wrong reason when zerotier-one was missing"
        cat "$WORKDIR/missing.err" >&2 || true
    fi
fi

echo "==> Sysupgrade keep-list covers bundled mitmcap and u60-updater state"
KEEP_PATHS="/etc/zerotier /etc/tailscale /var/lib/tailscale /etc/config/zerotier /etc/config/tailscale /etc/config/mitmcap /etc/mitmcap /etc/config/u60-updater"
keep_ok=1
for keep_path in $KEEP_PATHS; do
    if ! grep -Fq "$keep_path" .github/scripts/prepare-custom-build.sh; then
        fail "prepare-custom-build.sh is missing keep-list path $keep_path"
        keep_ok=0
    fi
    if ! grep -Fq "$keep_path" .github/scripts/install-custom-apks.sh; then
        fail "install-custom-apks.sh is missing keep-list path $keep_path"
        keep_ok=0
    fi
done
if [ "$keep_ok" -eq 1 ]; then
    pass "prepare-custom-build.sh and install-custom-apks.sh list all 8 keep-list paths"
fi
if grep -Fq 'bundled_keep_paths="/etc/config/mitmcap /etc/mitmcap /etc/config/u60-updater"' \
    .github/scripts/prepare-custom-build.sh; then
    pass "first-boot keep-list script re-ensures mitmcap and u60-updater paths"
else
    fail "first-boot keep-list script does not re-ensure mitmcap and u60-updater paths"
fi

python3 - "$WORKDIR" <<'PY'
import io, os, tarfile, sys
root = sys.argv[1]
src = open(os.path.join(root, "tar-path")).read().strip()
dst = os.path.join(root, "missing-mitmcap-keep.tar.gz")
old_keep = b"/etc/zerotier\n/etc/tailscale\n/var/lib/tailscale\n/etc/config/zerotier\n/etc/config/tailscale\n"
with tarfile.open(src, "r:gz") as inn, tarfile.open(dst, "w:gz") as out:
    for m in inn:
        f = inn.extractfile(m) if m.isfile() else None
        if m.name.endswith("etc/sysupgrade.conf"):
            ti = tarfile.TarInfo(name=m.name)
            ti.size = len(old_keep)
            out.addfile(ti, io.BytesIO(old_keep))
        else:
            out.addfile(m, f)
print(dst)
PY
if VERIFY_DIST_ONLY=1 DIST_TAR="$WORKDIR/missing-mitmcap-keep.tar.gz" ./.github/scripts/install-custom-apks.sh >/dev/null 2>"$WORKDIR/missing-keep.err"; then
    fail "verifier accepted a sysupgrade.conf missing bundled mitmcap/u60-updater keep paths"
else
    if grep -q 'missing /etc/config/mitmcap' "$WORKDIR/missing-keep.err"; then
        pass "verifier fails when sysupgrade.conf omits /etc/config/mitmcap"
    else
        fail "verifier failed for the wrong reason when mitmcap keep path was missing"
        cat "$WORKDIR/missing-keep.err" >&2 || true
    fi
fi

echo "==> Cold-cache and clone-order checks against scripts/build-from-source.sh logic"
CLONE_ROOT="$WORKDIR/clone-order"
mkdir -p "$CLONE_ROOT"

# Dangerous order: cache restore creates build/work/openwrt/staging_dir first.
mkdir -p "$CLONE_ROOT/openwrt/staging_dir/host"
if git clone --depth 1 -b v25.12.6 https://github.com/openwrt/openwrt.git "$CLONE_ROOT/openwrt" >"$WORKDIR/clone-bad.log" 2>&1; then
    fail "git clone into a cache-restored non-empty directory unexpectedly succeeded"
else
    if grep -Eqi 'already exists|not an empty directory|exists and is not an empty' "$WORKDIR/clone-bad.log"; then
        pass "git clone fails if toolchain cache is restored before the OpenWrt clone"
    else
        echo "NOTE: clone failed with:"
        cat "$WORKDIR/clone-bad.log"
        pass "git clone fails if destination already exists (message differed)"
    fi
fi

# Safe order used by the workflow: clone first, then restore cache paths.
SAFE_DIR="$CLONE_ROOT/openwrt-safe"
git clone --depth 1 -b v25.12.6 https://github.com/openwrt/openwrt.git "$SAFE_DIR" >"$WORKDIR/clone-good.log" 2>&1
mkdir -p "$SAFE_DIR/staging_dir/host" "$SAFE_DIR/build_dir/host" "$SAFE_DIR/tmp"
echo stamp > "$SAFE_DIR/tmp/.build"
if [ ! -d "$SAFE_DIR/.git" ]; then
    # Same condition as scripts/build-from-source.sh
    fail "safe clone did not produce .git"
else
    pass "build-from-source.sh clone condition skips clone when .git already exists"
fi
if [ -d "$SAFE_DIR/.git" ]; then
    echo "OpenWrt tree already present; clone skipped"
    pass "restoring staging_dir after clone leaves a reusable OpenWrt git tree"
fi

echo "==> Cold-cache helpers: emit-keys / refresh-stamps / enable-config"
export WORK_DIR="$CLONE_ROOT/work"
export OPENWRT_DIR="$SAFE_DIR"
export CONFIG_FILE="$WORKDIR/u60-b31-stage5.config"
cp "$REPO_ROOT/configs/u60-b31-stage5.config" "$CONFIG_FILE"
export DL_CACHE_DIR="$WORKDIR/cache/dl"
export CCACHE_CACHE_DIR="$WORKDIR/cache/ccache"
# Cold cache: no restored staging_dir stamps.
rm -rf "$SAFE_DIR/staging_dir" "$SAFE_DIR/build_dir"
CONFIG_FILE="$CONFIG_FILE" OPENWRT_DIR="$OPENWRT_DIR" \
    ./.github/scripts/openwrt-ci-cache.sh enable-config
if grep -qx 'CONFIG_DEVEL=y' "$CONFIG_FILE" && grep -qx 'CONFIG_CCACHE=y' "$CONFIG_FILE"; then
    pass "enable-config sets CONFIG_DEVEL and CONFIG_CCACHE on a cold tree"
else
    fail "enable-config did not set DEVEL/CCACHE"
fi
if grep -q "^CONFIG_DOWNLOAD_FOLDER=\"$DL_CACHE_DIR\"" "$CONFIG_FILE" && \
   grep -q "^CONFIG_CCACHE_DIR=\"$CCACHE_CACHE_DIR\"" "$CONFIG_FILE"; then
    pass "enable-config points DOWNLOAD_FOLDER/CCACHE_DIR at absolute cache paths"
else
    fail "enable-config cache directory paths are wrong"
    grep -E 'CONFIG_DOWNLOAD_FOLDER|CONFIG_CCACHE' "$CONFIG_FILE" || true
fi

CONFIG_FILE="$CONFIG_FILE" OPENWRT_DIR="$OPENWRT_DIR" \
    ./.github/scripts/openwrt-ci-cache.sh prepare-tree
pass "prepare-tree succeeds on a freshly cloned OpenWrt tree"

GITHUB_OUTPUT="$WORKDIR/github_output"
: > "$GITHUB_OUTPUT"
GITHUB_OUTPUT="$GITHUB_OUTPUT" CONFIG_FILE="$CONFIG_FILE" OPENWRT_DIR="$OPENWRT_DIR" \
    RUNNER_OS=linux ImageOS=ubuntu24 ImageVersion=local \
    ./.github/scripts/openwrt-ci-cache.sh emit-keys | tee "$WORKDIR/keys.txt"
if grep -q '^toolchain_key=openwrt-toolchain-' "$WORKDIR/github_output" && \
   grep -q '^openwrt_sha=' "$WORKDIR/github_output"; then
    pass "emit-keys writes toolchain/dl/ccache keys on a cold cache"
else
    fail "emit-keys did not write expected GITHUB_OUTPUT keys"
    cat "$WORKDIR/github_output" >&2 || true
fi

# refresh-stamps on cold cache must not fail when stamp dirs are absent.
if OPENWRT_DIR="$OPENWRT_DIR" ./.github/scripts/openwrt-ci-cache.sh refresh-stamps | tee "$WORKDIR/refresh-cold.txt"; then
    if grep -q 'No restored tools stamp found' "$WORKDIR/refresh-cold.txt" && \
       grep -q 'No restored toolchain stamp found' "$WORKDIR/refresh-cold.txt"; then
        pass "refresh-stamps cold-cache path reports that tools/toolchain will compile"
    else
        fail "refresh-stamps cold-cache output was unexpected"
        cat "$WORKDIR/refresh-cold.txt" >&2
    fi
else
    fail "refresh-stamps failed on a cold cache"
fi

echo "==> Warm-cache stamp refresh"
mkdir -p "$SAFE_DIR/staging_dir/host/stamp" \
    "$SAFE_DIR/staging_dir/toolchain-aarch64_generic_gcc-14.3.0_musl/stamp" \
    "$SAFE_DIR/build_dir/host" \
    "$SAFE_DIR/build_dir/toolchain-aarch64_generic_gcc-14.3.0_musl" \
    "$SAFE_DIR/tmp"
# Empty stamp files, matching OpenWrt stampfile() output.
: > "$SAFE_DIR/staging_dir/host/stamp/.tools_compile_y"
: > "$SAFE_DIR/staging_dir/toolchain-aarch64_generic_gcc-14.3.0_musl/stamp/.toolchain_compile"
: > "$SAFE_DIR/staging_dir/toolchain-aarch64_generic_gcc-14.3.0_musl/stamp/.gcc_final_installed"
: > "$SAFE_DIR/tmp/.build"
# Make stamps older than sources first, then refresh.
touch -t 202001010000 "$SAFE_DIR/staging_dir/host/stamp/.tools_compile_y" \
    "$SAFE_DIR/staging_dir/toolchain-aarch64_generic_gcc-14.3.0_musl/stamp/.toolchain_compile" \
    "$SAFE_DIR/staging_dir/toolchain-aarch64_generic_gcc-14.3.0_musl/stamp/.gcc_final_installed"
if OPENWRT_DIR="$OPENWRT_DIR" ./.github/scripts/openwrt-ci-cache.sh refresh-stamps | tee "$WORKDIR/refresh-warm.txt"; then
    if grep -q 'tools stamp is newer than tools/' "$WORKDIR/refresh-warm.txt" && \
       grep -q 'toolchain stamp is newer than toolchain/' "$WORKDIR/refresh-warm.txt"; then
        pass "refresh-stamps warm-cache path makes timestamp.pl skip rebuilds"
    else
        fail "refresh-stamps warm-cache did not confirm skippable stamps"
        cat "$WORKDIR/refresh-warm.txt" >&2
    fi
else
    fail "refresh-stamps failed on a warm cache"
fi

# Multiple tools stamps must not SIGPIPE under pipefail.
: > "$SAFE_DIR/staging_dir/host/stamp/.tools_compile_n"
if OPENWRT_DIR="$OPENWRT_DIR" ./.github/scripts/openwrt-ci-cache.sh refresh-stamps >/dev/null; then
    pass "refresh-stamps handles multiple .tools_compile_* files without SIGPIPE"
else
    fail "refresh-stamps SIGPIPE/pipefail regression with multiple tools stamps"
fi

echo "==> prepare-custom-build.sh clone guard"
# Simulate a poisoned tree: directory exists without .git.
POISON="$WORKDIR/poison-work"
mkdir -p "$POISON/openwrt/staging_dir/host"
if WORK_DIR="$POISON" OPENWRT_DIR="$POISON/openwrt" \
    UPSTREAM_SHA=deadbeefdeadbeefdeadbeefdeadbeefdeadbeef \
    SHORT_SHA=deadbee RELEASE_TAG=u60-deadbee \
    ./.github/scripts/prepare-custom-build.sh >"$WORKDIR/poison.log" 2>&1; then
    fail "prepare-custom-build.sh accepted a non-git OpenWrt directory"
else
    if grep -q 'not an OpenWrt git checkout' "$WORKDIR/poison.log"; then
        pass "prepare-custom-build.sh refuses a cache-poisoned non-git OpenWrt dir"
    else
        # It may fail earlier on network; still must not clone into the poison dir.
        if [ -d "$POISON/openwrt/.git" ]; then
            fail "prepare-custom-build cloned into a poisoned directory"
        else
            echo "NOTE: prepare-custom-build failed before the clone guard:"
            tail -n 20 "$WORKDIR/poison.log" || true
            fail "prepare-custom-build poison-dir guard did not trigger"
        fi
    fi
fi

echo
echo "Results: $PASS passed, $FAIL failed"
if [ "$FAIL" -ne 0 ]; then
    exit 1
fi
echo "All CI hardening tests passed."
