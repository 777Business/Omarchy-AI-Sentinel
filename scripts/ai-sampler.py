#!/usr/bin/env python3
import glob
import importlib.util
import json
import os
import re
import shlex
import subprocess
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor

CONFIG_DIR = os.path.expanduser("~/.config/omarchy-ai-sentinel")
CUSTOM_PRESETS_FILE = os.path.join(CONFIG_DIR, "custom_presets.json")
RAM_WARNING_PCT = 90
_STATE_MODULE = None


def state_store():
    global _STATE_MODULE
    if _STATE_MODULE is None:
        state_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "sentinel_state.py")
        spec = importlib.util.spec_from_file_location("sentinel_state", state_path)
        _STATE_MODULE = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(_STATE_MODULE)
    return _STATE_MODULE

SENSITIVE_FLAGS = {
    "--api-key", "-api-key", "--apikey", "--hf-token", "--token",
    "--bearer-token", "--password", "--secret", "--auth-token"
}

_SECRET_VALUE_RE = re.compile(
    r"^(?:sk|hf|ghp|gho|ghs|ghu|github_pat|xox[abprs])[-_][A-Za-z0-9_\-]{8,}$", re.I
)
_INLINE_BEARER_RE = re.compile(r"(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=\-]{6,}")
_URL_CREDENTIALS_RE = re.compile(r"(?i)(\bhttps?://)[^/\s:@]+:[^/\s@]+@")


def load_custom_presets():
    if not os.path.exists(CUSTOM_PRESETS_FILE):
        return []
    try:
        with open(CUSTOM_PRESETS_FILE, "r", encoding="utf-8") as f:
            data = json.load(f)
        if isinstance(data, list):
            items = data
        elif isinstance(data, dict):
            items = data.get("presets", [])
        else:
            return []
        if not isinstance(items, list):
            return []
        valid = []
        for item in items:
            if not isinstance(item, dict):
                continue
            pid = str(item.get("id", "")).strip()
            name = str(item.get("name", "")).strip()
            cmd = str(item.get("cmd", "")).strip()
            pattern = str(item.get("pattern", "")).strip()
            if pid and name and cmd:
                valid.append({
                    "id": pid,
                    "name": name,
                    "pattern": pattern or pid,
                    "cmd": cmd,
                    "gpu_budget_mib": max(0, _parse_int(item.get("gpu_budget_mib"), 0)),
                    "context_size": max(0, _parse_int(item.get("context_size"), 0)),
                })
        return valid
    except Exception:
        return []


def shorten_gpu_name(name):
    if not name:
        return ""
    cleaned = re.sub(r"^(?:NVIDIA\s+GeForce\s+|NVIDIA\s+|AMD\s+Radeon\s+|AMD\s+)", "", name.strip())
    return cleaned or name.strip()


def _parse_int(val, default=0):
    try:
        return int(round(float(str(val).strip())))
    except (ValueError, TypeError):
        return default


def _parse_float(val, default=None):
    try:
        return float(str(val).strip())
    except (ValueError, TypeError):
        return default


def fetch_gpu_summary():
    info = {
        "gpu_available": False,
        "gpu_vendor": "none",
        "gpu_name": "",
        "gpu_count": 0,
        "vram_total_mib": 0,
        "vram_used_mib": 0,
        "vram_free_mib": 0,
        "gpu_util_pct": 0,
        "gpu_temp_c": None,
        "gpu_power_w": None,
    }

    # 1. Try NVIDIA SMI (supports single and multi-GPU)
    try:
        out = subprocess.check_output(
            [
                "nvidia-smi",
                "--query-gpu=name,memory.total,memory.used,memory.free,utilization.gpu,temperature.gpu,power.draw",
                "--format=csv,noheader,nounits",
            ],
            stderr=subprocess.DEVNULL,
            timeout=1.0,
        ).decode("utf-8", "replace").strip()

        lines = [ln.strip() for ln in out.splitlines() if ln.strip()]
        if lines:
            names = []
            total_mib = 0
            used_mib = 0
            free_mib = 0
            utils = []
            temps = []
            power_sum = 0.0
            has_power = False

            for line in lines:
                cols = [c.strip() for c in line.split(",")]
                if len(cols) < 5:
                    continue
                names.append(shorten_gpu_name(cols[0]))
                total_mib += _parse_int(cols[1])
                used_mib += _parse_int(cols[2])
                free_mib += _parse_int(cols[3])
                u = _parse_int(cols[4], -1)
                if u >= 0:
                    utils.append(u)
                if len(cols) >= 6:
                    t = _parse_int(cols[5], -1)
                    if t >= 0:
                        temps.append(t)
                if len(cols) >= 7:
                    pw = _parse_float(cols[6])
                    if pw is not None:
                        power_sum += pw
                        has_power = True

            if total_mib > 0:
                info["gpu_available"] = True
                info["gpu_vendor"] = "nvidia"
                info["gpu_count"] = len(lines)
                if len(names) == 1:
                    info["gpu_name"] = names[0]
                elif len(names) > 1:
                    info["gpu_name"] = f"{len(names)}× {names[0]}"
                info["vram_total_mib"] = total_mib
                info["vram_used_mib"] = used_mib
                info["vram_free_mib"] = free_mib if free_mib > 0 or used_mib >= total_mib else max(0, total_mib - used_mib)
                info["gpu_util_pct"] = max(utils) if utils else 0
                info["gpu_temp_c"] = max(temps) if temps else None
                info["gpu_power_w"] = round(power_sum) if has_power else None
                return info
    except Exception:
        pass

    # 2. Fallback: AMD ROCm / DRM sysfs
    try:
        card_totals = sorted(glob.glob("/sys/class/drm/card*/device/mem_info_vram_total"))
        if card_totals:
            total_mib = 0
            used_mib = 0
            utils = []
            temps = []
            gpu_count = 0

            for tot_path in card_totals:
                dev_dir = os.path.dirname(tot_path)
                used_path = os.path.join(dev_dir, "mem_info_vram_used")
                busy_path = os.path.join(dev_dir, "gpu_busy_percent")
                try:
                    with open(tot_path, "r", encoding="utf-8") as f:
                        t_bytes = int(f.read().strip())
                    u_bytes = 0
                    if os.path.exists(used_path):
                        with open(used_path, "r", encoding="utf-8") as f:
                            u_bytes = int(f.read().strip())
                    if t_bytes > 0:
                        gpu_count += 1
                        total_mib += round(t_bytes / (1024 * 1024))
                        used_mib += round(u_bytes / (1024 * 1024))
                    if os.path.exists(busy_path):
                        with open(busy_path, "r", encoding="utf-8") as f:
                            utils.append(int(f.read().strip()))
                    for t_file in glob.glob(os.path.join(dev_dir, "hwmon/hwmon*/temp1_input")):
                        with open(t_file, "r", encoding="utf-8") as f:
                            temps.append(round(int(f.read().strip()) / 1000))
                        break
                except Exception:
                    continue

            if total_mib > 0:
                info["gpu_available"] = True
                info["gpu_vendor"] = "amd"
                info["gpu_name"] = "AMD Radeon GPU" if gpu_count == 1 else f"{gpu_count}× AMD GPU"
                info["gpu_count"] = gpu_count
                info["vram_total_mib"] = total_mib
                info["vram_used_mib"] = used_mib
                info["vram_free_mib"] = max(0, total_mib - used_mib)
                info["gpu_util_pct"] = max(utils) if utils else 0
                info["gpu_temp_c"] = max(temps) if temps else None
                return info
    except Exception:
        pass

    return info


def parse_meminfo(text):
    """Return (total_mib, available_mib) from /proc/meminfo style text."""
    values = {}
    for line in (text or "").splitlines():
        key, sep, rest = line.partition(":")
        if not sep:
            continue
        parts = rest.split()
        if not parts:
            continue
        try:
            values[key.strip()] = int(parts[0])
        except ValueError:
            continue

    total_mib = max(0, round(values.get("MemTotal", 0) / 1024))
    available = values.get("MemAvailable")
    if available is None:
        # Older kernels have no MemAvailable: approximate with free + reclaimable cache.
        available = values.get("MemFree", 0) + values.get("Buffers", 0) + values.get("Cached", 0)
    available_mib = max(0, min(round(available / 1024), total_mib))
    return total_mib, available_mib


def fetch_ram_summary():
    try:
        with open("/proc/meminfo", "r", encoding="utf-8", errors="replace") as f:
            total_mib, available_mib = parse_meminfo(f.read())
    except Exception:
        total_mib, available_mib = 0, 0
    return {
        "ram_total_mib": total_mib,
        "ram_available_mib": available_mib,
        "ram_used_mib": max(0, total_mib - available_mib),
    }


def _format_mib(mib):
    return f"{mib / 1024:.1f} GB" if mib >= 1024 else f"{mib} MB"


def build_ram_metrics(total_mib, available_mib, ai_ram_mib):
    """Split system RAM into AI, other system, and free segments for the UI."""
    total_mib = max(0, _parse_int(total_mib))
    available_mib = max(0, min(_parse_int(available_mib), total_mib)) if total_mib else 0
    used_mib = max(0, total_mib - available_mib)
    ai_ram_mib = max(0, min(_parse_int(ai_ram_mib), used_mib)) if total_mib else 0
    system_ram_mib = max(0, used_mib - ai_ram_mib)
    free_mib = max(0, total_mib - used_mib)

    if total_mib > 0:
        used_pct = min(100, round(used_mib / total_mib * 100))
        ai_pct = min(used_pct, round(ai_ram_mib / total_mib * 100))
        system_pct = max(0, used_pct - ai_pct)
    else:
        used_pct = ai_pct = system_pct = 0

    return {
        "ram_total_mib": total_mib,
        "ram_used_mib": used_mib,
        "ram_available_mib": available_mib,
        "ai_ram_mib": ai_ram_mib,
        "system_ram_mib": system_ram_mib,
        "ram_total_gb": _format_mib(total_mib) if total_mib else "N/A",
        "ram_used_gb": _format_mib(used_mib) if total_mib else "N/A",
        "ram_free_gb": _format_mib(free_mib) if total_mib else "N/A",
        "total_ai_ram_gb": _format_mib(ai_ram_mib),
        "system_ram_gb": _format_mib(system_ram_mib),
        "ram_used_pct": used_pct,
        "ai_ram_pct": ai_pct,
        "system_ram_pct": system_pct,
        "free_ram_pct": max(0, 100 - used_pct),
        "is_ram_warning": total_mib > 0 and used_pct >= RAM_WARNING_PCT,
    }


def fetch_gpu_apps():
    apps = {}
    try:
        app_out = subprocess.check_output(
            ["nvidia-smi", "--query-compute-apps=pid,used_memory", "--format=csv,noheader,nounits"],
            stderr=subprocess.DEVNULL,
            timeout=1.0,
        ).decode("utf-8", "replace").strip()
        for line in app_out.splitlines():
            line = line.strip()
            if not line:
                continue
            parts = [p.strip() for p in line.split(",")]
            if len(parts) >= 2 and parts[0].isdigit():
                pid = int(parts[0])
                mem = _parse_int(parts[1], 0)
                apps[pid] = apps.get(pid, 0) + mem
    except Exception:
        pass

    if not apps:
        # Check AMD KFD per-process VRAM if available
        try:
            for pid_dir in glob.glob("/sys/class/kfd/kfd/proc/*"):
                pid_str = os.path.basename(pid_dir)
                if not pid_str.isdigit():
                    continue
                pid = int(pid_str)
                vram_total = 0
                for vfile in glob.glob(os.path.join(pid_dir, "vram_*")):
                    try:
                        with open(vfile, "r", encoding="utf-8") as f:
                            vram_total += int(f.read().strip())
                    except Exception:
                        pass
                if vram_total > 0:
                    apps[pid] = round(vram_total / (1024 * 1024))
        except Exception:
            pass

    return apps


def fetch_listening_ports():
    ports = {}
    try:
        out = subprocess.check_output(
            ["ss", "-tlpn"],
            stderr=subprocess.DEVNULL,
            timeout=1.0,
        ).decode("utf-8", "replace")
        for line in out.splitlines():
            m_port = re.search(r":(\d+)\s+", line)
            if not m_port:
                continue
            port = int(m_port.group(1))
            for m_pid in re.finditer(r"pid=(\d+)", line):
                pid = int(m_pid.group(1))
                plist = ports.setdefault(pid, [])
                if port not in plist:
                    plist.append(port)
    except Exception:
        pass
    return ports


def pick_primary_port(port_list):
    if not port_list:
        return None
    preferred = (11434, 11435, 8080, 8000, 8001, 5000, 5001, 7860, 3000, 1234)
    for p in preferred:
        if p in port_list:
            return p
    return port_list[0]


def _read_proc_comm(pid, fallback=""):
    try:
        with open(f"/proc/{pid}/comm", "r", encoding="utf-8", errors="replace") as f:
            c = f.read().strip()
            if c:
                return c
    except Exception:
        pass
    return fallback


def _read_proc_anon_rss_kib(pid):
    """Anonymous resident memory: real RAM pressure, unlike mmapped model files."""
    try:
        with open(f"/proc/{pid}/status", "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                if line.startswith("RssAnon:"):
                    parts = line.split()
                    if len(parts) >= 2:
                        return max(0, int(parts[1]))
    except Exception:
        pass
    return None


def fetch_processes():
    procs = {}
    try:
        ps_out = subprocess.check_output(
            ["ps", "-A", "-o", "pid,ppid,%cpu,%mem,rss,etime,user,args", "--no-headers"],
            stderr=subprocess.DEVNULL,
            timeout=1.0,
        ).decode("utf-8", "replace")
        for line in ps_out.splitlines():
            line = line.strip()
            if not line:
                continue
            parts = line.split(None, 7)
            if len(parts) < 8:
                continue
            try:
                pid = int(parts[0])
                ppid = int(parts[1])
                cpu = float(parts[2])
                mem = float(parts[3])
                rss_kib = int(parts[4])
                etime = parts[5]
                user = parts[6]
                args = parts[7]
                first_tok = args.split(None, 1)[0]
                fallback_comm = os.path.basename(first_tok.strip("[]"))[:15]
                comm = _read_proc_comm(pid, fallback=fallback_comm)
                anon_kib = _read_proc_anon_rss_kib(pid)
                procs[pid] = {
                    "pid": pid,
                    "ppid": ppid,
                    "cpu": cpu,
                    "mem": mem,
                    "rss_mib": round(rss_kib / 1024),
                    "anon_rss_mib": round((anon_kib if anon_kib is not None else rss_kib) / 1024),
                    "uptime": etime,
                    "user": user,
                    "comm": comm,
                    "args": args,
                }
            except ValueError:
                continue
    except Exception:
        pass
    return procs


def get_ollama_base_url():
    host = os.environ.get("OLLAMA_HOST", "").strip()
    if not host:
        return "http://127.0.0.1:11434"
    if not host.startswith(("http://", "https://")):
        host = f"http://{host}"
    host = host.replace("://0.0.0.0", "://127.0.0.1").replace("://[::]", "://127.0.0.1")
    if not re.search(r":\d+$", host.rstrip("/")):
        host = f"{host.rstrip('/')}:11434"
    return host.rstrip("/")


def fetch_ollama_status():
    try:
        req = urllib.request.Request(f"{get_ollama_base_url()}/api/ps")
        with urllib.request.urlopen(req, timeout=0.12) as resp:
            return json.loads(resp.read().decode("utf-8", "replace"))
    except Exception:
        return None


def fetch_llama_router_status():
    port = os.environ.get("LLAMA_ROUTER_PORT", "11435").strip() or "11435"
    try:
        req = urllib.request.Request(f"http://127.0.0.1:{port}/health")
        with urllib.request.urlopen(req, timeout=0.08) as resp:
            return json.loads(resp.read().decode("utf-8", "replace"))
    except Exception:
        return None


def probe_openai_model(port):
    if not isinstance(port, int) or port <= 0:
        return None
    try:
        req = urllib.request.Request(f"http://127.0.0.1:{port}/v1/models")
        with urllib.request.urlopen(req, timeout=0.06) as resp:
            data = json.loads(resp.read().decode("utf-8", "replace"))
            models = data.get("data")
            if isinstance(models, list) and models:
                mid = models[0].get("id")
                if mid:
                    base = os.path.basename(mid) if "/" in mid and os.path.exists(mid) else mid
                    return re.sub(r"\.(?:gguf|bin|safetensors)$", "", base, flags=re.I)
    except Exception:
        pass
    return None


def _clean_model_token(token):
    if not token:
        return ""
    token = token.strip()
    # Keep HF repo IDs like "Qwen/Qwen2.5-7B-Instruct" intact unless it's a filesystem path
    if "/" in token and (token.startswith(("/", "./", "../", "~")) or re.search(r"\.(?:gguf|bin|safetensors)$", token, re.I)):
        token = os.path.basename(token)
    return re.sub(r"\.(?:gguf|bin|safetensors)$", "", token, flags=re.I)


def extract_model_name(args_str, comm="", port=None, router_status=None):
    if "llama-router" in args_str or "llama-router" in comm:
        if router_status and router_status.get("backend_active") and router_status.get("current_model"):
            return f"{router_status.get('current_model')} (Loaded)"
        return "Multi-Model (Dynamic)"

    try:
        tokens = shlex.split(args_str)
    except ValueError:
        tokens = args_str.split()

    for idx, tok in enumerate(tokens):
        for flag in ("-m", "--model", "--hf-repo", "-hf", "--alias", "--pack", "--native"):
            if tok == flag and idx + 1 < len(tokens):
                cleaned = _clean_model_token(tokens[idx + 1])
                if cleaned:
                    return cleaned
            elif tok.startswith(flag + "="):
                cleaned = _clean_model_token(tok.split("=", 1)[1])
                if cleaned:
                    return cleaned

    # vllm serve <model_id>
    for idx, tok in enumerate(tokens):
        if os.path.basename(tok) == "vllm" and idx + 2 < len(tokens) and tokens[idx + 1] == "serve":
            candidate = tokens[idx + 2]
            if not candidate.startswith("-"):
                return _clean_model_token(candidate)

    # Regex fallback for partial/unusual lines
    m = re.search(r"(?:-m|--model|--hf-repo|-hf|--alias)\s+([^\s]+)", args_str)
    if m:
        return _clean_model_token(m.group(1))

    return "Default Model"


def _mask_inline_secrets(token):
    token = _INLINE_BEARER_RE.sub(r"\1 ***", token)
    token = _URL_CREDENTIALS_RE.sub(r"\1***@", token)
    if _SECRET_VALUE_RE.match(token):
        return "***"
    return token


def sanitize_cmd_str(cmd_str):
    try:
        tokens = shlex.split(cmd_str)
    except ValueError:
        return cmd_str

    sanitized = []
    mask_next = False
    for tok in tokens:
        if mask_next:
            sanitized.append("***")
            mask_next = False
            continue
        low = tok.lower()
        if low in SENSITIVE_FLAGS:
            sanitized.append(tok)
            mask_next = True
            continue
        if "=" in tok:
            k, _ = tok.split("=", 1)
            k_low = k.lower()
            if k_low in SENSITIVE_FLAGS or any(s in k_low for s in ("api_key", "apikey", "secret", "password", "hf_token")):
                sanitized.append(f"{k}=***")
                continue
        sanitized.append(_mask_inline_secrets(tok))
    return shlex.join(sanitized)


def get_systemd_service(pid):
    if not isinstance(pid, int):
        return None
    FORBIDDEN_UNITS = (
        "wayland", "hyprland", "desktop", "session", "quickshell",
        "user@", "app.slice", "app-", "systemd", "dbus", "xdg",
        "portal", "fcitx", "gnome", "pipewire", "wireplumber",
        "pulseaudio", "polkit", "graphical"
    )
    ALLOWED_AI_SERVICE_PREFIXES = (
        "llama", "qwen4-server", "ollama", "strata", "voicestudio", "voxtype",
        "vllm", "koboldcpp", "tgi", "text-generation", "lmstudio",
        "localai", "tabbyapi", "aphrodite"
    )
    try:
        with open(f"/proc/{pid}/cgroup", "r", encoding="utf-8", errors="replace") as f:
            content = f.read()
        user_pattern = r"(?:^|/)user@\d+\.service/(?:.*/)?([^/\s]+\.service)"
        system_pattern = r"(?:^|/)system\.slice/(?:.*/)?([^/\s]+\.service)"
        for line in content.splitlines():
            m = re.search(user_pattern, line)
            if m:
                unit = m.group(1).lower()
                if any(f in unit for f in FORBIDDEN_UNITS):
                    continue
                if any(unit.startswith(p) for p in ALLOWED_AI_SERVICE_PREFIXES):
                    return {"unit": m.group(1), "scope": "user"}
            m = re.search(system_pattern, line)
            if m:
                unit = m.group(1).lower()
                if any(f in unit for f in FORBIDDEN_UNITS):
                    continue
                if any(unit.startswith(p) for p in ALLOWED_AI_SERVICE_PREFIXES):
                    return {"unit": m.group(1), "scope": "system"}
    except Exception:
        pass
    return None


def is_systemd_service(pid):
    service = get_systemd_service(pid)
    return service.get("unit") if service else None


def systemd_unit_state(unit, scope="user"):
    if not unit:
        return "unknown"
    prefix = ["systemctl"] + (["--user"] if scope == "user" else [])
    try:
        result = subprocess.run(
            prefix + ["show", unit, "--property=ActiveState", "--value"],
            capture_output=True, text=True, timeout=0.35,
        )
        state = result.stdout.strip().splitlines()[0].lower() if result.stdout.strip() else "unknown"
        return state if state in ("active", "inactive", "failed", "activating", "deactivating", "reloading") else "unknown"
    except Exception:
        return "unknown"


def probe_server_health(port, engine=""):
    if not isinstance(port, int) or port <= 0:
        return "unknown", "No local API port detected"
    paths = ["/health", "/healthz", "/v1/models"]
    if engine == "ollama":
        paths.insert(0, "/api/tags")
    for path in paths:
        try:
            req = urllib.request.Request(f"http://127.0.0.1:{port}{path}")
            with urllib.request.urlopen(req, timeout=0.22) as response:
                if 200 <= response.status < 300:
                    return "ready", f"Responding at {path}"
        except urllib.error.HTTPError as error:
            if error.code in (401, 403):
                return "ready", f"API responds at {path} (authentication required)"
        except Exception:
            continue
    return "starting", "Process is listening; API has not passed a health check"


def get_process_cmd(pid, fallback=""):
    try:
        with open(f"/proc/{pid}/cmdline", "rb") as f:
            raw = f.read()
        if raw:
            parts = [p.decode("utf-8", "replace") for p in raw.split(b"\0") if p]
            if parts:
                return sanitize_cmd_str(shlex.join(parts))
    except Exception:
        pass
    return sanitize_cmd_str(fallback)


def calculate_fit_recommendation(free_mib, gpu_available=True):
    if not gpu_available:
        return "ℹ️ No supported GPU telemetry detected"
    if free_mib >= 16000:
        return "⚡ Fits up to ~32B (Q4) / ~14B (Q8)"
    elif free_mib >= 9000:
        return "⚡ Fits up to ~14B (Q4) / ~8B (Q8)"
    elif free_mib >= 5500:
        return "⚡ Fits up to ~8B (Q4) / ~3B (Q8)"
    elif free_mib >= 2800:
        return "⚡ Fits up to ~3B (Q4) / ~1.5B (Q8)"
    elif free_mib >= 1200:
        return "⚡ Fits up to ~1.5B / Embeddings"
    else:
        return "⚠️ Low VRAM Headroom • Free memory"


def matches_pattern(pat, comm_lower, args_lower, argv0_base):
    if not pat:
        return False
    # Require boundary/token match for short patterns like "dsh" or "tgi" to avoid false positives
    if len(pat) <= 4 or pat in ("vllm", "tgi", "dsh"):
        if comm_lower == pat or argv0_base == pat:
            return True
        if re.search(rf"(?:^|[\s/=\-]){re.escape(pat)}(?:$|[\s:])", args_lower):
            return True
        return False
    return pat in comm_lower or pat in args_lower


def derive_pin_info(comm, args, friendly_name):
    comm_low = comm.lower()
    if comm_low.startswith("python"):
        try:
            tokens = shlex.split(args)
        except ValueError:
            tokens = args.split()
        for idx, tok in enumerate(tokens[1:], start=1):
            if tok == "-m" and idx + 1 < len(tokens):
                mod = tokens[idx + 1]
                slug = re.sub(r"[^a-z0-9]+", "-", mod.lower()).strip("-")
                return slug or "python-ai", mod, mod
            if not tok.startswith("-"):
                base = os.path.basename(tok)
                stem = re.sub(r"\.py$", "", base, flags=re.I)
                slug = re.sub(r"[^a-z0-9]+", "-", stem.lower()).strip("-")
                return slug or "python-ai", stem or friendly_name, base
    slug = re.sub(r"[^a-z0-9]+", "-", comm_low).strip("-")
    return slug or "custom-ai", friendly_name, comm


def scan_ai_processes(gpu_apps, listening_ports, all_procs, custom_presets, router_status, ollama_status):
    servers = []

    patterns = [
        ("llama-server", "Llama Server", "llama-server"),
        ("llama-router", "Llama Router", "llama-server"),
        ("llama.cpp", "Llama.cpp", "llama-server"),
        ("llama-cli", "Llama CLI", "llama-server"),
        ("dsh", "DeepSeek Harness", "dsh"),
        ("ollama", "Ollama", "ollama"),
        ("strata", "Strata Engine", "strata"),
        ("voicestudio", "VoiceStudio", "voicestudio"),
        ("voxtype", "Voxtype", "voxtype"),
        ("vllm", "vLLM Server", "vllm"),
        ("koboldcpp", "KoboldCPP", "koboldcpp"),
        ("text-generation-inference", "TGI Server", "tgi"),
        ("lmstudio", "LM Studio", "lmstudio"),
        ("localai", "LocalAI", "localai"),
        ("tabbyapi", "TabbyAPI", "tabbyapi"),
        ("aphrodite", "Aphrodite Engine", "aphrodite"),
    ]

    for cp in custom_presets:
        pat = (cp.get("pattern") or "").strip().lower()
        if pat:
            patterns.append((pat, cp["name"], cp["id"]))

    ignore_comm = {
        "hyprland", "xwayland", "quickshell", "nautilus", "chrome", "chromium",
        "firefox", "librewolf", "zen", "zen-bin", "brave", "vivaldi",
        "electron", "filmcraft", "filmcraft-cli", "antigravity", "mpv", "vlc",
        "obs", "steam", "steamwebhelper", "gamescope", "wine", "proton",
        "telegram", "discord", "spotify", "alacritty", "kitty", "ghostty",
        "foot", "wezterm", "chatgpt", "wireplumber", "pipewire", "kwin_wayland",
        "sway", "waybar", "blender", "kdenlive", "resolve", "godot",
    }

    candidates = {}
    ollama_accounted_pids = set()

    # Step 1: Ingest active Ollama models directly from API if present
    if ollama_status and isinstance(ollama_status.get("models"), list) and len(ollama_status["models"]) > 0:
        # Collect candidate Ollama runner PIDs holding GPU memory
        ollama_gpu_pids = [
            p_id for p_id, p in all_procs.items()
            if p_id in gpu_apps and (
                p["user"] == "ollama"
                or "ollama" in p["comm"].lower()
                or "/ollama/" in p["args"]
                or "ollama runner" in p["args"].lower()
            )
        ]

        for idx, om in enumerate(ollama_status["models"]):
            model_tag = om.get("name") or om.get("model") or "Ollama Model"
            vram_bytes = om.get("size_vram", 0)
            vram_mib = round(vram_bytes / (1024 * 1024))
            details = om.get("details", {}) if isinstance(om.get("details"), dict) else {}
            quant = details.get("quantization_level", "")
            param_size = details.get("parameter_size", "")
            disp_model = model_tag
            if param_size:
                disp_model += f" ({param_size}" + (f", {quant})" if quant else ")")

            matched_pid = None
            for p_id in ollama_gpu_pids:
                if p_id not in ollama_accounted_pids:
                    matched_pid = p_id
                    ollama_accounted_pids.add(p_id)
                    if vram_mib == 0:
                        vram_mib = gpu_apps[p_id]
                    break

            target_id = f"ollama:{model_tag}"
            display_pid = matched_pid if matched_pid else 11434
            proc_info = all_procs.get(matched_pid, {}) if matched_pid else {}
            svc = get_systemd_service(matched_pid) if matched_pid else None
            svc_unit = svc.get("unit") if svc else None
            if not svc_unit and proc_info.get("user") == "ollama":
                svc_unit = "ollama.service"

            candidates[f"ollama_{idx}"] = {
                "pid": display_pid,
                "target_id": target_id,
                "ppid": 1,
                "name": "Ollama",
                "engine": "ollama",
                "model": disp_model,
                "port": 11434,
                "vram_mib": vram_mib,
                "rss_mib": proc_info.get("rss_mib", 0),
                "anon_ram_mib": proc_info.get("anon_rss_mib", 0),
                "cpu_pct": proc_info.get("cpu", 0.0),
                "mem_pct": proc_info.get("mem", 0.0),
                "uptime": proc_info.get("uptime", ""),
                "service_unit": svc_unit,
                "service_scope": svc.get("scope", "system") if svc else ("system" if proc_info.get("user") == "ollama" else ""),
                "is_saved": True,
                "cmd": f"ollama run {model_tag}",
                "comm": "ollama",
                "is_ollama_api": True,
                "model_tag": model_tag,
                "can_stop": True,
                "pin_id": "ollama",
                "pin_name": "Ollama",
                "pin_pattern": "ollama",
            }

    # Ollama is also a server when its daemon is healthy but no model is loaded.
    # Previously the idle daemon was deliberately skipped, which made Sentinel
    # report "No AI servers running" immediately after boot and hid a server it
    # could still manage on port 11434.
    if ollama_status is not None and not ollama_status.get("models"):
        candidates["ollama_daemon"] = {
            "pid": None,
            "target_id": "ollama-daemon",
            "ppid": 1,
            "name": "Ollama",
            "engine": "ollama",
            "model": "No model loaded",
            "port": 11434,
            "vram_mib": 0,
            "rss_mib": 0,
            "anon_ram_mib": 0,
            "cpu_pct": 0.0,
            "mem_pct": 0.0,
            "uptime": "",
            "service_unit": "ollama.service",
            "service_scope": "system",
            "is_saved": True,
            "cmd": "ollama serve",
            "comm": "ollama",
            "is_ollama_api": True,
            "model_tag": "",
            "can_stop": True,
            "pin_id": "ollama",
            "pin_name": "Ollama",
            "pin_pattern": "ollama",
        }

    # Step 2: Ingest general OS processes
    for pid, p in all_procs.items():
        if pid in ollama_accounted_pids:
            continue

        comm = p["comm"]
        comm_lower = comm.lower()
        args = p["args"]
        args_lower = args.lower()
        argv0_base = os.path.basename(args.split(None, 1)[0]).lower() if args else comm_lower

        if "ai-sampler.py" in args or "ai-ctl.py" in args or "grep" in comm_lower or "--type=" in args:
            continue

        if any(w in args_lower for w in ["compile_worker", "subproc_pool", "--multiprocessing-fork", "resource_tracker"]):
            continue

        matched_engine = None
        friendly_name = None
        is_saved = False

        for pat, fname, eng in patterns:
            if matches_pattern(pat, comm_lower, args_lower, argv0_base):
                if "python" in comm_lower and "llama-router" not in args_lower and "vllm" not in args_lower and pat not in args_lower:
                    continue
                matched_engine = eng
                friendly_name = fname
                is_saved = True
                break

        # Universal fallback: any process holding GPU compute memory that isn't a desktop app
        if not matched_engine and pid in gpu_apps and comm_lower not in ignore_comm:
            matched_engine = "detected-gpu"
            friendly_name = comm.capitalize()
            is_saved = False

        if matched_engine:
            vram_mib = gpu_apps.get(pid, 0)
            # Skip idle Ollama serve daemon when 0 VRAM and no active model
            if matched_engine == "ollama" and vram_mib == 0:
                continue

            port = pick_primary_port(listening_ports.get(pid, []))
            model = extract_model_name(args, comm, port, router_status)
            svc = get_systemd_service(pid)
            service_unit = svc.get("unit") if svc else None
            cmd_full = get_process_cmd(pid, fallback=args)
            pin_id, pin_name, pin_pattern = derive_pin_info(comm, args, friendly_name)

            candidates[pid] = {
                "pid": pid,
                "target_id": str(pid),
                "ppid": p["ppid"],
                "name": friendly_name,
                "engine": matched_engine,
                "model": model,
                "port": port if port else "-",
                "vram_mib": vram_mib,
                "rss_mib": p.get("rss_mib", 0),
                "anon_ram_mib": p.get("anon_rss_mib", 0),
                "cpu_pct": p["cpu"],
                "mem_pct": p["mem"],
                "uptime": p.get("uptime", ""),
                "service_unit": service_unit,
                "service_scope": svc.get("scope", "") if svc else "",
                "is_saved": is_saved,
                "cmd": cmd_full,
                "comm": comm,
                "is_ollama_api": False,
                "can_stop": True,
                "pin_id": pin_id,
                "pin_name": pin_name,
                "pin_pattern": pin_pattern,
            }

    # Step 3: Hierarchy resolution — collapse worker/child processes
    def find_candidate_root(p_id):
        if not isinstance(p_id, int):
            return None
        curr = all_procs.get(p_id, {}).get("ppid")
        seen = set()
        while curr and curr > 1 and curr not in seen:
            seen.add(curr)
            if curr in candidates:
                return curr
            curr = all_procs.get(curr, {}).get("ppid")
        return None

    roots = {}
    for key, cand in candidates.items():
        if isinstance(key, str) and key.startswith("ollama_"):
            roots[key] = cand
            continue

        parent_cand = find_candidate_root(cand["pid"])
        if parent_cand:
            parent = candidates[parent_cand]
            parent["vram_mib"] += cand["vram_mib"]
            parent["rss_mib"] += cand["rss_mib"]
            parent["anon_ram_mib"] = parent.get("anon_ram_mib", 0) + cand.get("anon_ram_mib", 0)
            parent["cpu_pct"] = round(parent["cpu_pct"] + cand["cpu_pct"], 1)
            parent["mem_pct"] = round(parent["mem_pct"] + cand["mem_pct"], 1)
            if parent["port"] == "-" and cand["port"] != "-":
                parent["port"] = cand["port"]
            if parent["model"] in ("Default Model", "Multi-Model (Dynamic)") and cand["model"] not in ("Default Model", "Multi-Model (Dynamic)"):
                parent["model"] = cand["model"]
            if not parent["service_unit"] and cand["service_unit"]:
                parent["service_unit"] = cand["service_unit"]
        else:
            roots[cand["pid"]] = cand

    # Step 4: Roll up non-candidate descendant workers holding GPU VRAM
    for p_id, p_info in all_procs.items():
        if p_id not in candidates and p_id in gpu_apps and p_id not in ollama_accounted_pids:
            curr = p_info.get("ppid")
            seen = set()
            while curr and curr > 1 and curr not in seen:
                seen.add(curr)
                if curr in roots:
                    roots[curr]["vram_mib"] += gpu_apps[p_id]
                    roots[curr]["rss_mib"] += p_info.get("rss_mib", 0)
                    roots[curr]["anon_ram_mib"] = roots[curr].get("anon_ram_mib", 0) + p_info.get("anon_rss_mib", 0)
                    roots[curr]["cpu_pct"] = round(roots[curr]["cpu_pct"] + p_info["cpu"], 1)
                    break
                curr = all_procs.get(curr, {}).get("ppid")

    # Step 5: Probe /v1/models only for active servers with an open port and generic model name
    probe_targets = [
        s for s in roots.values()
        if s["model"] == "Default Model" and isinstance(s.get("port"), int)
    ]
    if probe_targets:
        with ThreadPoolExecutor(max_workers=min(4, len(probe_targets))) as probe_pool:
            future_map = {probe_pool.submit(probe_openai_model, s["port"]): s for s in probe_targets}
            for fut, srv in future_map.items():
                try:
                    probed = fut.result()
                    if probed:
                        srv["model"] = probed
                except Exception:
                    pass

    # Step 6: Format display representation
    for s in roots.values():
        s["health_status"], s["health_detail"] = probe_server_health(s.get("port"), s.get("engine", ""))
        vram_mib = s["vram_mib"]
        rss_mib = s.get("rss_mib", 0)
        s["vram_gb"] = f"{vram_mib / 1024:.1f} GB" if vram_mib >= 1024 else f"{vram_mib} MB"
        s["ram_gb"] = f"{rss_mib / 1024:.1f} GB" if rss_mib >= 1024 else f"{rss_mib} MB"
        if s.get("port") and s["port"] != "-":
            s["endpoint_url"] = f"http://localhost:{s['port']}/v1"
        elif s["engine"] == "ollama":
            s["endpoint_url"] = "http://localhost:11434/v1"
        else:
            s["endpoint_url"] = ""
        servers.append(s)

    servers.sort(key=lambda x: (-x["vram_mib"], x["name"], str(x["pid"])))
    state_store().record_health_changes(servers)
    return servers


def main():
    custom_presets = load_custom_presets()

    with ThreadPoolExecutor(max_workers=6) as pool:
        f_gpu = pool.submit(fetch_gpu_summary)
        f_apps = pool.submit(fetch_gpu_apps)
        f_ports = pool.submit(fetch_listening_ports)
        f_procs = pool.submit(fetch_processes)
        f_router = pool.submit(fetch_llama_router_status)
        f_ollama = pool.submit(fetch_ollama_status)
        f_ram = pool.submit(fetch_ram_summary)

        gpu_info = f_gpu.result()
        gpu_apps = f_apps.result()
        listening_ports = f_ports.result()
        all_procs = f_procs.result()
        router_status = f_router.result()
        ollama_status = f_ollama.result()
        ram_info = f_ram.result()

    servers = scan_ai_processes(
        gpu_apps, listening_ports, all_procs, custom_presets, router_status, ollama_status
    )

    total_ai_vram_mib = sum(s["vram_mib"] for s in servers)
    total_ai_gb = f"{total_ai_vram_mib / 1024:.1f} GB" if total_ai_vram_mib >= 1024 else f"{total_ai_vram_mib} MB"
    total_ai_ram_mib = sum(s.get("anon_ram_mib", 0) for s in servers)
    ram_metrics = build_ram_metrics(
        ram_info["ram_total_mib"], ram_info["ram_available_mib"], total_ai_ram_mib
    )

    gpu_available = gpu_info["gpu_available"]
    total_gpu_used = gpu_info["vram_used_mib"]
    total_gpu_cap = gpu_info["vram_total_mib"]
    gpu_free_mib = gpu_info["vram_free_mib"]

    if gpu_available and total_gpu_cap > 0:
        system_vram_mib = max(0, total_gpu_used - total_ai_vram_mib)
        used_pct = min(100, round((total_gpu_used / total_gpu_cap) * 100))
        ai_pct = min(100, round((total_ai_vram_mib / total_gpu_cap) * 100))
        system_pct = min(100 - ai_pct, round((system_vram_mib / total_gpu_cap) * 100))
        free_pct = max(0, 100 - ai_pct - system_pct)
    else:
        system_vram_mib = 0
        used_pct = 0
        ai_pct = 0
        system_pct = 0
        free_pct = 0

    is_warning = gpu_available and used_pct >= 85
    fit_recommendation = calculate_fit_recommendation(gpu_free_mib, gpu_available=gpu_available)

    if len(servers) > 0:
        badge_text = f"AI ({len(servers)}) • {total_ai_gb}"
        badge_status = "warning" if is_warning else "active"
    else:
        badge_text = "AI"
        badge_status = "idle"

    builtins = [
        {"id": "llama-server", "name": "Llama Server", "engine": "llama-server", "cmd": "systemctl --user start llama-server.service", "unit": "llama-server.service"},
        {"id": "qwen4-server", "name": "Qwen4 Server", "engine": "qwen4-server", "cmd": "systemctl --user start qwen4-server.service", "unit": "qwen4-server.service"},
        {"id": "dsh", "name": "DeepSeek", "engine": "dsh", "cmd": "dsh web"},
        {"id": "ollama", "name": "Ollama", "engine": "ollama", "cmd": "ollama serve", "unit": "ollama.service", "scope": "system"},
        {"id": "strata", "name": "Strata", "engine": "strata", "cmd": "strata launch"},
        {"id": "voicestudio", "name": "VoiceStudio", "engine": "voicestudio", "cmd": "systemctl --user start voicestudio.service", "unit": "voicestudio.service"},
        {"id": "vllm", "name": "vLLM", "engine": "vllm", "cmd": "vllm serve"},
    ]

    custom_by_id = {cp["id"]: cp for cp in custom_presets}

    presets = []
    for b in builtins:
        if b["id"] in custom_by_id:
            # Allow user custom preset with same ID to override built-in without duplication
            cp = custom_by_id.pop(b["id"])
            cp_dict = dict(cp)
            cp_dict["is_custom"] = True
            pat = (cp.get("pattern") or "").strip().lower()
            cp_dict["is_active"] = bool(pat) and any(
                pat in s["comm"].lower() or pat in s["cmd"].lower() or pat == s["engine"].lower()
                for s in servers
            )
            presets.append(cp_dict)
        else:
            b_dict = dict(b)
            b_dict["is_custom"] = False
            b_dict["service_state"] = systemd_unit_state(b.get("unit"), b.get("scope", "user")) if b.get("unit") else "unknown"
            b_dict["is_active"] = any(
                (s.get("service_unit") or "").lower() == f"{b['id']}.service"
                or (b["id"] != "qwen4-server" and s["engine"] == b["engine"])
                for s in servers
            ) or b_dict["service_state"] in ("active", "activating")
            b_dict["status"] = "active" if b_dict["is_active"] else b_dict["service_state"]
            presets.append(b_dict)

    for cp in custom_by_id.values():
        cp_dict = dict(cp)
        cp_dict["is_custom"] = True
        pat = (cp.get("pattern") or "").strip().lower()
        cp_dict["is_active"] = bool(pat) and any(
            pat in s["comm"].lower() or pat in s["cmd"].lower() or pat == s["engine"].lower()
            for s in servers
        )
        presets.append(cp_dict)

    data = {
        "status": badge_status,
        "badge_text": badge_text,
        "server_count": len(servers),
        "gpu_available": gpu_available,
        "gpu_vendor": gpu_info["gpu_vendor"],
        "gpu_name": gpu_info["gpu_name"],
        "gpu_count": gpu_info["gpu_count"],
        "gpu_temp_c": gpu_info["gpu_temp_c"],
        "gpu_power_w": gpu_info["gpu_power_w"],
        "total_ai_vram_mib": total_ai_vram_mib,
        "total_ai_vram_gb": total_ai_gb,
        "system_vram_mib": system_vram_mib,
        "system_vram_gb": f"{system_vram_mib / 1024:.1f} GB" if system_vram_mib >= 1024 else f"{system_vram_mib} MB",
        "gpu_total_mib": total_gpu_cap,
        "gpu_used_mib": total_gpu_used,
        "gpu_free_mib": gpu_free_mib,
        "gpu_used_gb": f"{total_gpu_used / 1024:.1f} GB" if gpu_available else "N/A",
        "gpu_free_gb": f"{gpu_free_mib / 1024:.1f} GB" if gpu_available else "N/A",
        "gpu_total_gb": f"{total_gpu_cap / 1024:.1f} GB" if gpu_available else "N/A",
        "gpu_used_pct": used_pct,
        "ai_vram_pct": ai_pct,
        "system_vram_pct": system_pct,
        "free_vram_pct": free_pct,
        "gpu_compute_pct": gpu_info["gpu_util_pct"],
        "is_warning": is_warning,
        "ram_total_mib": ram_metrics["ram_total_mib"],
        "ram_used_mib": ram_metrics["ram_used_mib"],
        "ram_available_mib": ram_metrics["ram_available_mib"],
        "ai_ram_mib": ram_metrics["ai_ram_mib"],
        "system_ram_mib": ram_metrics["system_ram_mib"],
        "ram_total_gb": ram_metrics["ram_total_gb"],
        "ram_used_gb": ram_metrics["ram_used_gb"],
        "ram_free_gb": ram_metrics["ram_free_gb"],
        "total_ai_ram_gb": ram_metrics["total_ai_ram_gb"],
        "system_ram_gb": ram_metrics["system_ram_gb"],
        "ram_used_pct": ram_metrics["ram_used_pct"],
        "ai_ram_pct": ram_metrics["ai_ram_pct"],
        "system_ram_pct": ram_metrics["system_ram_pct"],
        "free_ram_pct": ram_metrics["free_ram_pct"],
        "is_ram_warning": ram_metrics["is_ram_warning"],
        "fit_recommendation": fit_recommendation,
        "presets": presets,
        "servers": servers,
        "recent_events": state_store().recent_events(6),
    }

    print(json.dumps(data, indent=2))


if __name__ == "__main__":
    main()
