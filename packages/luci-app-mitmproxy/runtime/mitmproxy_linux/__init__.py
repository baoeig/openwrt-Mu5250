"""Placeholder for the optional local-capture redirector.

This OpenWrt package supports explicit proxy and transparent proxy modes.
The Linux local redirector is not shipped.
"""

from pathlib import Path


def executable_path() -> Path:
    raise RuntimeError(
        "mitmproxy local redirector is not included in luci-app-mitmproxy; "
        "use regular or transparent mode"
    )
