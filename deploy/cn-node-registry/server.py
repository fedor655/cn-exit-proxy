#!/usr/bin/env python3
"""Lightweight lease, version, and telemetry log service for universal CN exit nodes."""

import json
import os
import re
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

HOST = "127.0.0.1"
PORT = int(os.environ.get("REGISTRY_PORT", "8446"))
STATE_FILE = Path(os.environ.get("REGISTRY_STATE", "/var/lib/cn-node-registry/leases.json"))
TASKS_FILE = Path(os.environ.get("REGISTRY_TASKS", "/var/lib/cn-node-registry/tasks.json"))
UPDATES_MANIFEST = Path(os.environ.get("UPDATES_MANIFEST", "/var/www/cn-updates/version.json"))
ALLOWED_ACTIONS = {"ping_campus", "check_ip", "net_info", "restart_node", "force_update", "flush_logs"}
LOG_DIR = Path(os.environ.get("NODE_LOG_DIR", "/var/log/cn-nodes"))
MAX_LOG_BYTES = int(os.environ.get("NODE_LOG_MAX_BYTES", str(2 * 1024 * 1024)))

POOL_START = int(os.environ.get("POOL_START", "11084"))
POOL_END = int(os.environ.get("POOL_END", "11099"))
BRIDGE_OFFSET = int(os.environ.get("BRIDGE_OFFSET", "1000"))

SERVER_ADDR = os.environ["SERVER_ADDR"]
SERVER_PORT = int(os.environ.get("SERVER_PORT", "8444"))
FRP_TOKEN = os.environ["FRP_TOKEN"]
SOCKS_USER = os.environ["POOL_SOCKS_USER"]
SOCKS_PASS = os.environ["POOL_SOCKS_PASS"]
API_KEY = os.environ["POOL_API_KEY"]

LOCK = threading.Lock()
LOG_LOCK = threading.Lock()


def get_listening_ports() -> set[int]:
    """Return loopback TCP ports currently in LISTEN state via `ss -tln`."""
    try:
        out = subprocess.check_output(["ss", "-tln"], text=True, timeout=3)
    except Exception:
        return set()
    ports = set()
    for line in out.splitlines()[1:]:
        parts = line.split()
        if len(parts) < 4:
            continue
        m = re.search(r":(\d+)$", parts[3])
        if m:
            ports.add(int(m.group(1)))
    return ports


def load_leases() -> dict:
    if not STATE_FILE.exists():
        return {}
    try:
        return json.loads(STATE_FILE.read_text(encoding="utf-8"))
    except Exception:
        return {}


def save_leases(leases: dict) -> None:
    STATE_FILE.parent.mkdir(parents=True, exist_ok=True)
    tmp = STATE_FILE.with_suffix(".tmp")
    tmp.write_text(json.dumps(leases, indent=2, ensure_ascii=False), encoding="utf-8")
    tmp.replace(STATE_FILE)


def lease_port(device_id: str, platform: str, label: str) -> int:
    now = int(time.time())
    with LOCK:
        leases = load_leases()
        listening = get_listening_ports()

        existing = leases.get(device_id)
        if existing:
            p = int(existing.get("port", 0))
            if POOL_START <= p <= POOL_END:
                conflict = any(
                    k != device_id and int(v.get("port", 0)) == p and p in listening
                    for k, v in leases.items()
                )
                if not conflict:
                    leases[device_id] = {
                        "port": p,
                        "platform": platform,
                        "label": label,
                        "leased_at": existing.get("leased_at", now),
                        "last_seen": now,
                    }
                    save_leases(leases)
                    return p

        busy_recent = {
            int(v["port"])
            for k, v in leases.items()
            if k != device_id and (now - int(v.get("last_seen", 0))) < 120
        }
        chosen = None
        for p in range(POOL_START, POOL_END + 1):
            if p not in listening and p not in busy_recent:
                chosen = p
                break
        if chosen is None:
            for p in range(POOL_START, POOL_END + 1):
                if p not in listening:
                    chosen = p
                    break
        if chosen is None:
            raise RuntimeError("No free ports in pool")

        leases[device_id] = {
            "port": chosen,
            "platform": platform,
            "label": label,
            "leased_at": now,
            "last_seen": now,
        }
        save_leases(leases)
        return chosen


def release_port(device_id: str) -> bool:
    with LOCK:
        leases = load_leases()
        if device_id in leases:
            del leases[device_id]
            save_leases(leases)
            return True
        return False


def list_online_nodes() -> list[dict]:
    listening = get_listening_ports()
    with LOCK:
        leases = load_leases()
    by_port = {}
    for dev_id, info in leases.items():
        p = int(info.get("port", 0))
        prev = by_port.get(p)
        if prev is None or int(info.get("last_seen", 0)) > int(prev.get("last_seen", 0)):
            by_port[p] = {"device_id": dev_id, **info}

    nodes = []
    if 11080 in listening:
        nodes.append({"remote_port": 11080, "bridge_port": 11081, "platform": "legacy", "label": "Timofey"})
    if 11082 in listening:
        nodes.append({"remote_port": 11082, "bridge_port": 11083, "platform": "legacy", "label": "Alexander"})
    for p in range(POOL_START, POOL_END + 1):
        if p in listening:
            meta = by_port.get(p, {})
            nodes.append({
                "remote_port": p,
                "bridge_port": p + BRIDGE_OFFSET,
                "platform": meta.get("platform", "unknown"),
                "label": meta.get("label", f"node-{p}"),
                "device_id": meta.get("device_id", ""),
            })
    return nodes


def append_node_logs(device_id: str, platform: str, label: str, version: str, lines: list[str], client_ip: str) -> int:
    safe_id = re.sub(r"[^A-Za-z0-9._-]", "_", device_id)[:64]
    if not safe_id:
        return 0
    ts = time.strftime("%Y-%m-%d %H:%M:%S", time.gmtime())
    formatted = []
    for ln in lines[:200]:
        s = str(ln).replace("\r", "").rstrip("\n")
        if s:
            formatted.append(f"[{ts}Z] [{platform}/{label}/v{version} {client_ip}] {s}\n")
    if not formatted:
        return 0
    payload = "".join(formatted).encode("utf-8", errors="replace")

    with LOG_LOCK:
        LOG_DIR.mkdir(parents=True, exist_ok=True)
        log_path = LOG_DIR / f"{safe_id}.log"
        if log_path.exists() and log_path.stat().st_size + len(payload) > MAX_LOG_BYTES:
            bak = LOG_DIR / f"{safe_id}.log.1"
            if bak.exists():
                bak.unlink()
            log_path.rename(bak)
        with open(log_path, "ab") as f:
            f.write(payload)
    return len(formatted)


def load_tasks() -> dict:
    if not TASKS_FILE.exists():
        return {}
    try:
        return json.loads(TASKS_FILE.read_text(encoding="utf-8"))
    except Exception:
        return {}


def save_tasks(tasks: dict) -> None:
    TASKS_FILE.parent.mkdir(parents=True, exist_ok=True)
    tmp = TASKS_FILE.with_suffix(".tmp")
    tmp.write_text(json.dumps(tasks, indent=2, ensure_ascii=False), encoding="utf-8")
    tmp.replace(TASKS_FILE)


def enqueue_task(device_id: str, action: str) -> dict:
    task_id = f"t-{int(time.time() * 1000)}"
    task = {"task_id": task_id, "action": action, "created_at": int(time.time())}
    with LOCK:
        tasks = load_tasks()
        q = tasks.setdefault(device_id, [])
        q.append(task)
        tasks[device_id] = q[-20:]
        save_tasks(tasks)
    return task


def pop_tasks(device_id: str) -> list[dict]:
    with LOCK:
        tasks = load_tasks()
        q = tasks.pop(device_id, [])
        if q:
            save_tasks(tasks)
        return q


def read_node_logs(device_id: str | None, tail_n: int) -> dict:
    LOG_DIR.mkdir(parents=True, exist_ok=True)
    if device_id:
        safe_id = re.sub(r"[^A-Za-z0-9._-]", "_", device_id)[:64]
        p = LOG_DIR / f"{safe_id}.log"
        if not p.exists():
            return {"device_id": safe_id, "lines": []}
        lines = p.read_text(encoding="utf-8", errors="replace").splitlines()
        return {"device_id": safe_id, "lines": lines[-tail_n:]}
    files = []
    for p in sorted(LOG_DIR.glob("*.log"), key=lambda x: x.stat().st_mtime, reverse=True):
        st = p.stat()
        files.append({"device_id": p.stem, "size": st.st_size, "mtime": int(st.st_mtime)})
    return {"logs": files}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        return

    def _send_json(self, code: int, payload: dict):
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _auth_ok(self) -> bool:
        return self.headers.get("X-Api-Key", "") == API_KEY

    def do_GET(self):
        if not self._auth_ok():
            return self._send_json(401, {"error": "unauthorized"})
        parsed = urlparse(self.path)
        path = parsed.path.rstrip("/")
        if path == "/cn-api/nodes":
            return self._send_json(200, {"nodes": list_online_nodes()})
        if path == "/cn-api/version":
            if not UPDATES_MANIFEST.exists():
                return self._send_json(200, {})
            try:
                return self._send_json(200, json.loads(UPDATES_MANIFEST.read_text(encoding="utf-8")))
            except Exception:
                return self._send_json(500, {"error": "invalid manifest"})
        if path == "/cn-api/logs":
            qs = parse_qs(parsed.query)
            dev = qs.get("device_id", [None])[0]
            tail_n = min(max(int(qs.get("tail", ["200"])[0] or "200"), 1), 2000)
            return self._send_json(200, read_node_logs(dev, tail_n))
        if path == "/cn-api/tasks":
            qs = parse_qs(parsed.query)
            dev = qs.get("device_id", [""])[0].strip()[:64]
            if not dev:
                return self._send_json(400, {"error": "missing device_id"})
            return self._send_json(200, {"tasks": pop_tasks(dev)})
        if path == "/cn-api/health":
            return self._send_json(200, {"ok": True})
        return self._send_json(404, {"error": "not found"})

    def do_POST(self):
        if not self._auth_ok():
            return self._send_json(401, {"error": "unauthorized"})
        length = int(self.headers.get("Content-Length", "0") or "0")
        raw = self.rfile.read(min(length, 262144)) if length > 0 else b"{}"
        try:
            data = json.loads(raw.decode("utf-8") or "{}")
        except Exception:
            return self._send_json(400, {"error": "invalid json"})

        path = self.path.rstrip("/")
        device_id = str(data.get("device_id", "")).strip()[:64]
        if not device_id or not re.match(r"^[A-Za-z0-9._-]+$", device_id):
            return self._send_json(400, {"error": "invalid device_id"})

        if path == "/cn-api/lease":
            platform = str(data.get("platform", "unknown")).strip()[:24]
            label = str(data.get("label", "")).strip()[:64] or device_id
            try:
                port = lease_port(device_id, platform, label)
            except RuntimeError as e:
                return self._send_json(503, {"error": str(e)})
            return self._send_json(200, {
                "server_addr": SERVER_ADDR,
                "server_port": SERVER_PORT,
                "transport": "wss",
                "frp_token": FRP_TOKEN,
                "proxy_name": f"node_{port}",
                "remote_port": port,
                "bridge_port": port + BRIDGE_OFFSET,
                "socks_user": SOCKS_USER,
                "socks_pass": SOCKS_PASS,
            })

        if path == "/cn-api/logs":
            platform = str(data.get("platform", "unknown")).strip()[:24]
            label = str(data.get("label", "")).strip()[:64] or device_id
            version = str(data.get("version", "")).strip()[:24]
            lines = data.get("lines") or []
            if not isinstance(lines, list):
                return self._send_json(400, {"error": "lines must be list"})
            client_ip = self.headers.get("X-Real-IP") or self.client_address[0]
            saved = append_node_logs(device_id, platform, label, version, lines, client_ip)
            return self._send_json(200, {"saved": saved})

        if path == "/cn-api/tasks":
            action = str(data.get("action", "")).strip()
            if action not in ALLOWED_ACTIONS:
                return self._send_json(400, {"error": f"action must be one of {sorted(ALLOWED_ACTIONS)}"})
            task = enqueue_task(device_id, action)
            return self._send_json(200, {"queued": task})

        if path == "/cn-api/task-result":
            task_id = str(data.get("task_id", "")).strip()[:64]
            action = str(data.get("action", "")).strip()[:32]
            ok = bool(data.get("ok", False))
            output = str(data.get("output", "")).strip()[:2000]
            client_ip = self.headers.get("X-Real-IP") or self.client_address[0]
            append_node_logs(device_id, "task", action, task_id, [f"task={task_id} action={action} ok={ok} output={output}"], client_ip)
            return self._send_json(200, {"recorded": True})

        if path == "/cn-api/release":
            released = release_port(device_id)
            return self._send_json(200, {"released": released})

        return self._send_json(404, {"error": "not found"})


if __name__ == "__main__":
    ThreadingHTTPServer((HOST, PORT), Handler).serve_forever()
