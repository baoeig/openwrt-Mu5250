#!/usr/bin/env bash
# Build luci-app-mitmproxy as an OpenWrt apk for aarch64_generic / musl.
# The LuCI page and service scripts live in this repository. The mitmproxy
# runtime is downloaded and, for mitmproxy-rs, cross-compiled for the target.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PKG_SRC="$REPO_ROOT/packages/luci-app-mitmproxy"
OPENWRT_DIR="${OPENWRT_DIR:-$REPO_ROOT/build/work/openwrt}"
APK_BIN="${APK_BIN:-$OPENWRT_DIR/staging_dir/host/bin/apk}"
TOOLCHAIN="${TOOLCHAIN:-$OPENWRT_DIR/staging_dir/toolchain-aarch64_generic_gcc-14.3.0_musl}"
WORK="${WORK:-$REPO_ROOT/build/mitmproxy-apk}"
OUT_DIR="${OUT_DIR:-$REPO_ROOT/dist}"
PKG_VERSION="${PKG_VERSION:-1.0.0-r1}"
MITM_RS_VERSION="0.12.16"
PY_VERSION="3.13"

if [ ! -x "$APK_BIN" ]; then
	echo "missing host apk tool: $APK_BIN" >&2
	echo "build OpenWrt once with ./scripts/build-from-source.sh, or set APK_BIN" >&2
	exit 1
fi
if [ ! -x "$TOOLCHAIN/bin/aarch64-openwrt-linux-musl-gcc" ]; then
	echo "missing OpenWrt musl toolchain: $TOOLCHAIN" >&2
	exit 1
fi

need_cmd() {
	command -v "$1" >/dev/null 2>&1 || {
		echo "missing command: $1" >&2
		exit 1
	}
}
need_cmd python3
need_cmd curl
need_cmd tar

if ! python3 -c 'import pip' >/dev/null 2>&1; then
	echo "host python3 pip is required to download wheels" >&2
	exit 1
fi

RUST_TOOLCHAIN="${RUST_TOOLCHAIN:-1.95.0}"
if command -v rustup >/dev/null 2>&1; then
	rustup toolchain install "$RUST_TOOLCHAIN" --profile minimal >/dev/null
	rustup target add aarch64-unknown-linux-musl --toolchain "$RUST_TOOLCHAIN" >/dev/null
	export RUSTUP_TOOLCHAIN="$RUST_TOOLCHAIN"
fi
if ! command -v maturin >/dev/null 2>&1; then
	python3 -m pip install --user 'maturin>=1.7,<2'
	export PATH="$HOME/.local/bin:$PATH"
fi
need_cmd maturin
need_cmd cargo

rm -rf "$WORK"
mkdir -p "$WORK/root" "$WORK/wheels" "$WORK/src" "$OUT_DIR"

echo "==> download Python wheels for musl aarch64"
python3 -m pip download \
	--disable-pip-version-check \
	--dest "$WORK/wheels" \
	--platform musllinux_1_2_aarch64 \
	--platform musllinux_1_1_aarch64 \
	--python-version "$PY_VERSION" \
	--implementation cp \
	--abi cp313 \
	--abi abi3 \
	--abi none \
	--only-binary=:all: \
	--no-deps \
	mitmproxy==12.3.2
python3 -m pip download \
	--disable-pip-version-check \
	--dest "$WORK/wheels" \
	--platform musllinux_1_2_aarch64 \
	--platform musllinux_1_1_aarch64 \
	--python-version "$PY_VERSION" \
	--implementation cp \
	--abi cp313 \
	--abi abi3 \
	--abi none \
	--only-binary=:all: \
	-r "$PKG_SRC/requirements.txt"

echo "==> cross-compile mitmproxy-rs $MITM_RS_VERSION"
RS_TGZ="$WORK/src/mitmproxy_rs-${MITM_RS_VERSION}.tar.gz"
curl -fsSL -o "$RS_TGZ" \
	"https://files.pythonhosted.org/packages/68/97/28e88c4f4c2bc4cdc22696838de1c056d3834e69fa7e071fb60edd22bd7e/mitmproxy_rs-${MITM_RS_VERSION}.tar.gz"
tar -xzf "$RS_TGZ" -C "$WORK/src"
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER="$TOOLCHAIN/bin/aarch64-openwrt-linux-musl-gcc"
export CC_aarch64_unknown_linux_musl="$TOOLCHAIN/bin/aarch64-openwrt-linux-musl-gcc"
export AR_aarch64_unknown_linux_musl="$TOOLCHAIN/bin/aarch64-openwrt-linux-musl-ar"
(
	cd "$WORK/src/mitmproxy_rs-${MITM_RS_VERSION}"
	# musl wheels only need the target libgcc, which OpenWrt already ships.
	# Maturin's auditwheel repair looks for a host copy and fails the cross build.
	maturin build --release --target aarch64-unknown-linux-musl --interpreter python3 \
		--auditwheel skip --out "$WORK/wheels"
)

echo "==> assemble package root"
cp -a "$PKG_SRC/files/." "$WORK/root/"
SITE="$WORK/root/usr/lib/mitmproxy/site-packages"
mkdir -p "$SITE"

python3 - "$WORK/wheels" "$SITE" <<'PY'
import sys, zipfile
from pathlib import Path

wheels = Path(sys.argv[1])
site = Path(sys.argv[2])
count = 0
for wheel in sorted(wheels.glob("*.whl")):
    with zipfile.ZipFile(wheel) as zf:
        for info in zf.infolist():
            name = info.filename
            if name.endswith("/"):
                continue
            # Skip wheel metadata and console scripts; the package ships its own launcher.
            if ".dist-info/" in name or name.endswith(".dist-info"):
                continue
            if ".data/" in name:
                # Keep only platlib/purelib payloads.
                parts = name.split(".data/", 1)[1].split("/", 1)
                if len(parts) != 2 or parts[0] not in ("purelib", "platlib"):
                    continue
                name = parts[1]
            target = site / name
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(zf.read(info))
            count += 1
print(f"extracted {count} files from wheels")
PY

mkdir -p "$SITE/mitmproxy_linux"
cp "$PKG_SRC/runtime/mitmproxy_linux/__init__.py" "$SITE/mitmproxy_linux/__init__.py"

# Drop host bytecode and keep the tree readable by the target interpreter.
find "$WORK/root" -name '__pycache__' -type d -prune -exec rm -rf {} +
find "$WORK/root" -type f -name '*.pyc' -delete
if [ "$(id -u)" -eq 0 ]; then
	chown -R 0:0 "$WORK/root"
else
	sudo chown -R 0:0 "$WORK/root"
fi

chmod 755 \
	"$WORK/root/etc/init.d/mitmproxy" \
	"$WORK/root/etc/uci-defaults/99-luci-app-mitmproxy" \
	"$WORK/root/usr/bin/mitmdump" \
	"$WORK/root/usr/sbin/mitmproxy-ctl" \
	"$WORK/root/usr/libexec/mitmproxy-run" \
	"$WORK/root/usr/libexec/mitmproxy-nft.sh"

# Verify the native extension is the musl aarch64 build, not a host library.
RS_SO="$(find "$SITE" -name 'mitmproxy_rs*.so' | head -1)"
if [ -z "$RS_SO" ]; then
	echo "mitmproxy_rs extension was not packaged" >&2
	exit 1
fi
file "$RS_SO" | grep -q 'ARM aarch64' || {
	echo "mitmproxy_rs is not an aarch64 library: $(file "$RS_SO")" >&2
	exit 1
}

DEPENDS="luci-base python3-light python3-openssl python3-ctypes python3-logging python3-asyncio python3-decimal python3-email python3-urllib python3-xml python3-uuid python3-codecs python3-multiprocessing python3-unittest libffi libopenssl3 ca-bundle nftables-json"

OUT_APK="$OUT_DIR/luci-app-mitmproxy-${PKG_VERSION}.apk"
rm -f "$OUT_APK"
"$APK_BIN" mkpkg \
	--info "name:luci-app-mitmproxy" \
	--info "version:${PKG_VERSION}" \
	--info "description:LuCI page and mitmproxy service for HTTPS capture on OpenWrt" \
	--info "arch:aarch64_generic" \
	--info "license:MIT GPL-3.0-or-later" \
	--info "origin:packages/luci-app-mitmproxy" \
	--info "url:https://mitmproxy.org/" \
	--info "maintainer:openwrt-Mu5250" \
	--info "depends:${DEPENDS}" \
	--files "$WORK/root" \
	--output "$OUT_APK"

echo "==> wrote $OUT_APK"
ls -lh "$OUT_APK"
"$APK_BIN" adbdump "$OUT_APK" | sed -n '1,25p'
