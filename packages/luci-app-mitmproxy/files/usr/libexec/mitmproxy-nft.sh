#!/bin/sh
# Redirect LAN TCP/80 and TCP/443 to the local mitmproxy listener.
# Only traffic entering br-lan is redirected, so the router itself is not intercepted.

set -eu

ACTION="${1:-setup}"
PORT="${2:-8088}"
TABLE="mitmproxy_redirect"

clean_rules() {
	nft delete table inet "$TABLE" 2>/dev/null || true
}

setup_rules() {
	case "$PORT" in
		''|*[!0-9]*) echo "invalid port" >&2; exit 1 ;;
	esac
	if [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then
		echo "invalid port" >&2
		exit 1
	fi

	clean_rules
	nft -f - <<EOF
table inet $TABLE {
	chain prerouting {
		type nat hook prerouting priority dstnat; policy accept;
		iifname "br-lan" tcp dport { 80, 443 } redirect to :$PORT
	}
}
EOF
}

case "$ACTION" in
	setup) setup_rules ;;
	clean) clean_rules ;;
	*) echo "usage: $0 setup|clean [port]" >&2; exit 1 ;;
esac
