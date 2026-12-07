#!/usr/bin/env python3
"""Small, bounded per-user state store for AI Sentinel history and health edges."""
import json
import os
import tempfile
from datetime import datetime, timezone

CONFIG_DIR = os.path.expanduser("~/.config/omarchy-ai-sentinel")
EVENTS_FILE = os.path.join(CONFIG_DIR, "events.json")
HEALTH_FILE = os.path.join(CONFIG_DIR, "health-state.json")
MAX_EVENTS = 100


def _read_json(path, fallback):
    try:
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
        return data
    except (OSError, ValueError, TypeError):
        return fallback


def _write_json(path, data):
    os.makedirs(CONFIG_DIR, mode=0o700, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".sentinel-", dir=CONFIG_DIR, text=True)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(data, f, ensure_ascii=False, separators=(",", ":"))
            f.write("\n")
        os.chmod(tmp_path, 0o600)
        os.replace(tmp_path, path)
    finally:
        try:
            os.unlink(tmp_path)
        except FileNotFoundError:
            pass


def record_event(kind, message, detail=""):
    events = _read_json(EVENTS_FILE, [])
    if not isinstance(events, list):
        events = []
    events.append({
        "time": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "kind": str(kind)[:24],
        "message": str(message)[:180],
        "detail": str(detail)[:240],
    })
    _write_json(EVENTS_FILE, events[-MAX_EVENTS:])


def recent_events(limit=8):
    events = _read_json(EVENTS_FILE, [])
    if not isinstance(events, list):
        return []
    valid = [e for e in events if isinstance(e, dict) and isinstance(e.get("message"), str)]
    return valid[-max(0, min(int(limit), 20)):][::-1]


def record_health_changes(servers):
    previous = _read_json(HEALTH_FILE, {})
    if not isinstance(previous, dict):
        previous = {}
    current = {}
    for server in servers:
        key = str(server.get("target_id") or server.get("pid") or "")[:120]
        status = str(server.get("health_status") or "unknown")[:24]
        if not key:
            continue
        current[key] = status
        if key in previous and previous[key] != status:
            record_event("health", f"{server.get('name', 'AI server')}: {status}", server.get("health_detail", ""))
    if current != previous:
        _write_json(HEALTH_FILE, current)
