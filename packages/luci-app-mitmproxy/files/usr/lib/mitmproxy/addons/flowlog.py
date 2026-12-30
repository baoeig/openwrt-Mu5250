"""Record mitmproxy flows for the LuCI page.

Flows stay in RAM under /tmp/mitmproxy. Nothing is uploaded.
"""

from __future__ import annotations

import json
import os
import time
from pathlib import Path

from mitmproxy import http

FLOW_DIR = Path(os.environ.get("MITMPROXY_FLOW_DIR", "/tmp/mitmproxy"))
INDEX_PATH = FLOW_DIR / "index.jsonl"
DETAIL_DIR = FLOW_DIR / "flows"
MAX_BODY = 32768


def _max_flows() -> int:
    try:
        value = int(os.environ.get("MITMPROXY_MAX_FLOWS", "200"))
    except ValueError:
        value = 200
    return max(20, min(value, 1000))


def _clip(data: bytes | None) -> tuple[str, bool, int]:
    if not data:
        return "", False, 0
    raw = data[:MAX_BODY]
    truncated = len(data) > MAX_BODY
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        text = raw.decode("utf-8", "replace")
    return text, truncated, len(data)


def _headers(message) -> list[list[str]]:
    if message is None:
        return []
    return [[k, v] for k, v in message.headers.items(multi=True)]


class FlowLog:
    def load(self, loader):
        FLOW_DIR.mkdir(parents=True, exist_ok=True)
        DETAIL_DIR.mkdir(parents=True, exist_ok=True)

    def response(self, flow: http.HTTPFlow):
        self._record(flow)

    def error(self, flow: http.HTTPFlow):
        self._record(flow)

    def _record(self, flow: http.HTTPFlow):
        if not isinstance(flow, http.HTTPFlow) or flow.request is None:
            return
        DETAIL_DIR.mkdir(parents=True, exist_ok=True)
        req = flow.request
        resp = flow.response
        req_body, req_cut, req_len = _clip(req.raw_content)
        resp_body, resp_cut, resp_len = _clip(resp.raw_content if resp else None)
        flow_id = flow.id.replace("/", "_")
        client = ""
        if flow.client_conn and flow.client_conn.peername:
            client = str(flow.client_conn.peername[0])
        summary = {
            "id": flow_id,
            "time": int(time.time()),
            "client": client,
            "method": req.method,
            "scheme": req.scheme,
            "host": req.host,
            "path": req.path,
            "status": resp.status_code if resp else 0,
            "req_len": req_len,
            "resp_len": resp_len,
            "error": flow.error.msg if flow.error else "",
            "decrypted": req.scheme == "https",
        }
        detail = dict(summary)
        detail.update(
            {
                "url": req.pretty_url,
                "http_version": req.http_version,
                "request_headers": _headers(req),
                "response_headers": _headers(resp),
                "request_body": req_body,
                "response_body": resp_body,
                "request_truncated": req_cut,
                "response_truncated": resp_cut,
                "reason": resp.reason if resp else "",
            }
        )
        detail_path = DETAIL_DIR / f"{flow_id}.json"
        detail_path.write_text(json.dumps(detail, ensure_ascii=False), encoding="utf-8")
        with INDEX_PATH.open("a", encoding="utf-8") as handle:
            handle.write(json.dumps(summary, ensure_ascii=False) + "\n")
        self._trim()

    def _trim(self):
        if not INDEX_PATH.exists():
            return
        lines = INDEX_PATH.read_text(encoding="utf-8").splitlines()
        limit = _max_flows()
        if len(lines) <= limit:
            return
        keep = lines[-limit:]
        INDEX_PATH.write_text("\n".join(keep) + "\n", encoding="utf-8")
        keep_ids = set()
        for line in keep:
            try:
                keep_ids.add(json.loads(line)["id"])
            except (json.JSONDecodeError, KeyError):
                continue
        for path in DETAIL_DIR.glob("*.json"):
            if path.stem not in keep_ids:
                path.unlink(missing_ok=True)


addons = [FlowLog()]
