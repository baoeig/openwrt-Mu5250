#!/bin/sh
# Host-side checks for the mitmproxy plugin sources. Does not need the router.
set -eu

ROOT="$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)"
PKG="$ROOT/packages/luci-app-mitmproxy"
fail() { echo "FAIL: $*" >&2; exit 1; }

[ -f "$PKG/files/usr/sbin/mitmproxy-ctl" ] || fail "missing ctl"
[ -f "$PKG/files/www/luci-static/resources/view/mitmproxy/main.js" ] || fail "missing luci view"
[ -x "$ROOT/scripts/build-mitmproxy-apk.sh" ] || fail "build script is not executable"

python3 -m py_compile "$PKG/files/usr/sbin/mitmproxy-ctl" "$PKG/files/usr/lib/mitmproxy/addons/flowlog.py"
sh -n "$PKG/files/etc/init.d/mitmproxy"
sh -n "$PKG/files/usr/libexec/mitmproxy-run"
sh -n "$PKG/files/usr/libexec/mitmproxy-nft.sh"
sh -n "$PKG/files/usr/bin/mitmdump"
sh -n "$ROOT/scripts/build-mitmproxy-apk.sh"

python3 - "$PKG/files/usr/share/luci/menu.d/luci-app-mitmproxy.json" \
	"$PKG/files/usr/share/rpcd/acl.d/luci-app-mitmproxy.json" <<'PY'
import json, sys
for path in sys.argv[1:]:
    with open(path, encoding="utf-8") as handle:
        json.load(handle)
print("json ok")
PY

# The flow logger should clip bodies and keep a bounded index.
python3 - "$PKG/files/usr/lib/mitmproxy/addons/flowlog.py" <<'PY'
import importlib.util, json, os, sys, tempfile
from pathlib import Path

src = Path(sys.argv[1])
tmpdir = Path(tempfile.mkdtemp())
os.environ["MITMPROXY_FLOW_DIR"] = str(tmpdir)
os.environ["MITMPROXY_MAX_FLOWS"] = "20"

# flowlog imports mitmproxy only for type checks at runtime of the addon class.
# Provide a stub so the host test can load the module without mitmproxy installed.
import types
mitmproxy = types.ModuleType("mitmproxy")
http = types.ModuleType("mitmproxy.http")
class HTTPFlow: pass
http.HTTPFlow = HTTPFlow
sys.modules["mitmproxy"] = mitmproxy
sys.modules["mitmproxy.http"] = http

spec = importlib.util.spec_from_file_location("flowlog", src)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

class Headers(dict):
    def items(self, multi=False):
        return super().items()

class Msg:
    def __init__(self, body):
        self.method = "GET"
        self.scheme = "https"
        self.host = "example.com"
        self.path = "/"
        self.pretty_url = "https://example.com/"
        self.http_version = "HTTP/1.1"
        self.headers = Headers({"Host": "example.com"})
        self.raw_content = body
        self.status_code = 200
        self.reason = "OK"

class Conn:
    peername = ("192.168.1.20", 12345)

class Flow(HTTPFlow):
    def __init__(self, n):
        self.id = f"flow{n}"
        self.request = Msg(b"")
        self.response = Msg(b"hello-" + b"x" * 40000)
        self.client_conn = Conn()
        self.error = None

logger = mod.FlowLog()
logger.load(None)
for i in range(25):
    logger.response(Flow(i))

lines = (tmpdir / "index.jsonl").read_text(encoding="utf-8").splitlines()
assert len(lines) == 20, len(lines)
detail = json.loads((tmpdir / "flows" / "flow24.json").read_text(encoding="utf-8"))
assert detail["response_truncated"] is True
assert detail["host"] == "example.com"
assert not (tmpdir / "flows" / "flow0.json").exists()
print("flowlog ok")
PY

echo "PASS"
