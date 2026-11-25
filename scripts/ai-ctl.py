#!/usr/bin/env python3
import importlib.util
import json
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.request

CONFIG_DIR = os.path.expanduser("~/.config/omarchy-ai-sentinel")
CUSTOM_PRESETS_FILE = os.path.join(CONFIG_DIR, "custom_presets.json")

# Core system, window manager, desktop compositor, and user session components
# that must NEVER be killed or signaled under any circumstances.
PROTECTED_COMMS = {
    "systemd", "init", "hyprland", "start-hyprland", "xwayland",
    "quickshell", "omarchy", "bash", "zsh", "sh", "fish",
    "pipewire", "wireplumber", "dbus", "dbus-broker", "dbus-daemon",
    "portal", "xdg-desktop-portal", "xdg-desktop-portal-hyprland",
    "xdg-desktop-portal-gtk", "fcitx5", "gnome-keyring-d", "polkit",
    "polkitd", "antigravity", "electron", "chrome", "firefox", "chromium",
    "librewolf", "zen", "zen-bin", "brave", "vivaldi",
    "alacritty", "kitty", "foot", "ghostty", "wezterm", "steam",
    "steamwebhelper", "gamescope", "discord", "telegram", "spotify",
    "filmcraft", "obs", "mpv", "vlc", "kdenlive", "blender", "resolve",
    "wayland-session", "uwsm", "owed", "kwin_wayland", "sway", "waybar",
}

FORBIDDEN_SERVICE_KEYWORDS = (
    "wayland", "hyprland", "desktop", "session", "quickshell",
    "user@", "app.slice", "app-", "systemd", "dbus", "xdg",
    "portal", "fcitx", "gnome", "pipewire", "wireplumber",
    "pulseaudio", "polkit", "graphical",
)

ALLOWED_AI_SERVICE_PREFIXES = (
    "llama-server", "llama-router", "ollama", "strata", "voicestudio",
    "voxtype", "vllm", "koboldcpp", "tgi", "text-generation", "lmstudio",
    "localai", "tabbyapi", "aphrodite",
)


def _load_sampler_module():
    sampler_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "ai-sampler.py")
    spec = importlib.util.spec_from_file_location("ai_sampler", sampler_path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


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
        return [
            {
                "id": str(item.get("id", "")).strip(),
                "name": str(item.get("name", "")).strip(),
                "pattern": str(item.get("pattern", "")).strip(),
                "cmd": str(item.get("cmd", "")).strip(),
            }
            for item in items
            if isinstance(item, dict) and item.get("id") and item.get("name") and item.get("cmd")
        ]
    except Exception:
        return []


def save_custom_presets(presets):
    os.makedirs(CONFIG_DIR, exist_ok=True)
    tmp_path = f"{CUSTOM_PRESETS_FILE}.tmp.{os.getpid()}"
    with open(tmp_path, "w", encoding="utf-8") as f:
        json.dump({"presets": presets}, f, indent=2)
    os.replace(tmp_path, CUSTOM_PRESETS_FILE)


def _derive_pattern_from_cmd(argv, fallback_id):
    for tok in argv:
        if "=" in tok and not tok.startswith("-"):
            # Skip leading ENV=VAL
            continue
        base = os.path.basename(tok)
        if base in ("env", "bash", "sh", "zsh", "python", "python3"):
            continue
        return base[:64]
    return fallback_id[:64]


def add_preset(preset_id, name, pattern, cmd):
    preset_id = re.sub(r"[^a-zA-Z0-9_\-.]", "", preset_id.strip().lower()).strip("-.")
    if not preset_id:
        print("[AI Sentinel] Invalid preset ID")
        return False

    name = name.strip()[:64]
    if not name:
        print("[AI Sentinel] Preset name cannot be empty")
        return False

    try:
        argv = shlex.split(cmd)
        if not argv:
            print("[AI Sentinel] Command cannot be empty")
            return False
        clean_cmd = shlex.join(argv)
    except ValueError as e:
        print(f"[AI Sentinel] Malformed command syntax: {e}")
        return False

    clean_pattern = pattern.strip()[:64] if pattern and pattern.strip() else _derive_pattern_from_cmd(argv, preset_id)

    presets = load_custom_presets()
    for p in presets:
        if p["id"] == preset_id:
            p["name"] = name
            p["pattern"] = clean_pattern
            p["cmd"] = clean_cmd
            save_custom_presets(presets)
            print(f"Updated preset: {name}")
            return True

    presets.append({
        "id": preset_id,
        "name": name,
        "pattern": clean_pattern,
        "cmd": clean_cmd,
    })
    save_custom_presets(presets)
    print(f"Added preset: {name}")
    return True


def remove_preset(preset_id):
    presets = load_custom_presets()
    new_presets = [p for p in presets if p["id"] != preset_id]
    if len(new_presets) == len(presets):
        print(f"Preset not found: {preset_id}")
        return False
    save_custom_presets(new_presets)
    print(f"Removed preset: {preset_id}")
    return True


def _get_ollama_base_url():
    host = os.environ.get("OLLAMA_HOST", "").strip()
    if not host:
        return "http://127.0.0.1:11434"
    if not host.startswith(("http://", "https://")):
        host = f"http://{host}"
    host = host.replace("://0.0.0.0", "://127.0.0.1").replace("://[::]", "://127.0.0.1")
    if not re.search(r":\d+$", host.rstrip("/")):
        host = f"{host.rstrip('/')}:11434"
    return host.rstrip("/")


def unload_ollama_model(model_tag):
    try:
        req = urllib.request.Request(
            f"{_get_ollama_base_url()}/api/generate",
            data=json.dumps({"model": model_tag, "keep_alive": 0}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
        )
        with urllib.request.urlopen(req, timeout=1.5):
            print(f"Unloaded Ollama model: {model_tag}")
            return True
    except Exception as e:
        print(f"Ollama unload error for {model_tag}: {e}")
        return False


def unload_all_ollama_models():
    unloaded = 0
    try:
        req = urllib.request.Request(f"{_get_ollama_base_url()}/api/ps")
        with urllib.request.urlopen(req, timeout=0.4) as resp:
            data = json.loads(resp.read().decode("utf-8", "replace"))
            for m in data.get("models", []):
                tag = m.get("name") or m.get("model")
                if tag and unload_ollama_model(tag):
                    unloaded += 1
    except Exception:
        pass
    return unloaded


def unload_llama_router():
    port = os.environ.get("LLAMA_ROUTER_PORT", "11435").strip() or "11435"
    try:
        req = urllib.request.Request(f"http://127.0.0.1:{port}/unload", data=b"{}")
        with urllib.request.urlopen(req, timeout=1.0):
            print("Unloaded Llama Router model")
            return True
    except Exception:
        return False


def get_systemd_unit(pid):
    try:
        with open(f"/proc/{pid}/cgroup", "r", encoding="utf-8", errors="replace") as f:
            content = f.read()
        user_pattern = r"(?:^|/)user@\d+\.service/(?:.*/)?([^/\s]+\.service)"
        for line in content.splitlines():
            m = re.search(user_pattern, line)
            if m:
                unit = m.group(1).lower()
                if any(k in unit for k in FORBIDDEN_SERVICE_KEYWORDS):
                    continue
                if any(unit.startswith(p) for p in ALLOWED_AI_SERVICE_PREFIXES):
                    return m.group(1)
    except Exception:
        pass
    return None


def is_safe_to_kill(pid):
    """
    Strict safety verification to prevent killing desktop session,
    compositor, shell, or core system processes.
    """
    if not isinstance(pid, int) or pid <= 1:
        return False
    if pid in (os.getpid(), os.getppid()):
        return False

    current_uid = os.getuid()
    try:
        stat_info = os.stat(f"/proc/{pid}")
        if stat_info.st_uid != current_uid:
            return False

        with open(f"/proc/{pid}/comm", "r", encoding="utf-8", errors="replace") as f:
            comm = f.read().strip().lower()
        if comm in PROTECTED_COMMS:
            return False

        with open(f"/proc/{pid}/cmdline", "rb") as f:
            raw = f.read().lower()

        for kw in (b"hyprland", b"quickshell", b"antigravity", b"electron", b"uwsm", b"systemd"):
            if kw in raw:
                return False

        return True
    except Exception:
        return False


def get_direct_children(parent_pid):
    """Safely retrieves only immediate children of a specific process."""
    children = []
    try:
        out = subprocess.check_output(
            ["pgrep", "-P", str(parent_pid)],
            stderr=subprocess.DEVNULL,
        ).decode("utf-8", "replace")
        for line in out.splitlines():
            line = line.strip()
            if line.isdigit():
                c_pid = int(line)
                if is_safe_to_kill(c_pid):
                    children.append(c_pid)
    except Exception:
        pass
    return children


def stop_target(target):
    # Case 1: Ollama model tag
    if str(target).startswith("ollama:"):
        model_tag = str(target).split("ollama:", 1)[1]
        return unload_ollama_model(model_tag)

    try:
        pid = int(target)
    except ValueError:
        print(f"Invalid target: {target}")
        return False

    current_uid = os.getuid()
    try:
        stat_info = os.stat(f"/proc/{pid}")
        if stat_info.st_uid != current_uid:
            try:
                with open(f"/proc/{pid}/cmdline", "rb") as f:
                    cmdline = f.read().decode("utf-8", "replace").lower()
                if "ollama" in cmdline:
                    unload_all_ollama_models()
                    return True
            except Exception:
                pass
            print(f"Permission denied: PID {pid} owned by UID {stat_info.st_uid}")
            return False
    except (FileNotFoundError, ProcessLookupError):
        print(f"PID {pid} already stopped")
        return True
    except Exception as e:
        print(f"Error inspecting PID {pid}: {e}")
        return False

    if not is_safe_to_kill(pid):
        print(f"Safety abort: PID {pid} is a protected process")
        return False

    # Case 2: Systemd managed AI unit
    unit = get_systemd_unit(pid)
    if unit:
        check = subprocess.run(["systemctl", "--user", "is-active", "--quiet", unit])
        if check.returncode == 0:
            subprocess.run(["systemctl", "--user", "stop", unit], stderr=subprocess.DEVNULL)
            for _ in range(10):
                time.sleep(0.1)
                chk = subprocess.run(["systemctl", "--user", "is-active", "--quiet", unit])
                if chk.returncode != 0:
                    print(f"Stopped {unit}")
                    return True
            print(f"Stop requested for {unit}")
            return True

    # Case 3: Check if PID is llama-router, trigger /unload first
    try:
        with open(f"/proc/{pid}/cmdline", "rb") as f:
            cmdline = f.read().decode("utf-8", "replace")
        if "llama-router" in cmdline:
            unload_llama_router()
    except Exception:
        pass

    # Case 4: Standalone user AI process (NEVER use os.killpg)
    children = get_direct_children(pid)

    try:
        os.kill(pid, signal.SIGTERM)
        for c in children:
            try:
                os.kill(c, signal.SIGTERM)
            except OSError:
                pass

        for _ in range(10):
            time.sleep(0.1)
            try:
                os.kill(pid, 0)
            except OSError:
                print(f"Stopped PID {pid}")
                return True

        if is_safe_to_kill(pid):
            try:
                os.kill(pid, signal.SIGKILL)
            except OSError:
                pass
        for c in children:
            if is_safe_to_kill(c):
                try:
                    os.kill(c, signal.SIGKILL)
                except OSError:
                    pass

        print(f"Force stopped PID {pid}")
        return True
    except ProcessLookupError:
        return True
    except PermissionError:
        print(f"Permission denied stopping PID {pid}")
        return False
    except Exception as e:
        print(f"Error stopping PID {pid}: {e}")
        return False


def stop_all():
    stopped_count = 0

    # 1. Unload all Ollama models and router models cleanly via API
    stopped_count += unload_all_ollama_models()
    if unload_llama_router():
        stopped_count += 1

    # 2. Stop legitimate active user AI systemd services
    allowed_services = [
        "llama-server.service",
        "llama-router.service",
        "voicestudio.service",
        "strata.service",
        "voxtype.service",
        "vllm.service",
        "koboldcpp.service",
        "tabbyapi.service",
        "localai.service",
        "ollama.service",
    ]
    for s in allowed_services:
        check = subprocess.run(["systemctl", "--user", "is-active", "--quiet", s])
        if check.returncode == 0:
            subprocess.run(["systemctl", "--user", "stop", s], stderr=subprocess.DEVNULL)
            stopped_count += 1

    # 3. Discover active AI server PIDs using the same safe scanner logic
    safe_pids = set()
    try:
        sampler = _load_sampler_module()
        gpu_apps = sampler.fetch_gpu_apps()
        ports = sampler.fetch_listening_ports()
        all_procs = sampler.fetch_processes()
        custom_presets = load_custom_presets()
        servers = sampler.scan_ai_processes(gpu_apps, ports, all_procs, custom_presets, None, None)
        for srv in servers:
            pid = srv.get("pid")
            if isinstance(pid, int) and not srv.get("is_ollama_api"):
                if is_safe_to_kill(pid):
                    safe_pids.add(pid)
                    safe_pids.update(get_direct_children(pid))
    except Exception:
        pass

    # 4. Also sweep exact known standalone binary names owned by current user
    current_uid = os.getuid()
    target_binaries = [
        "llama-server", "llama-cli", "llama-router",
        "strata-engine", "vllm", "koboldcpp", "tabbyapi", "localai",
    ]
    for tb in target_binaries:
        try:
            out = subprocess.check_output(
                ["pgrep", "-u", str(current_uid), "-x", tb],
                stderr=subprocess.DEVNULL,
            ).decode("utf-8", "replace")
            for line in out.splitlines():
                line = line.strip()
                if line.isdigit():
                    p = int(line)
                    if is_safe_to_kill(p):
                        safe_pids.add(p)
        except Exception:
            pass

    for p in sorted(safe_pids):
        try:
            os.kill(p, signal.SIGTERM)
            stopped_count += 1
        except OSError:
            pass

    if safe_pids:
        time.sleep(0.35)
        for p in sorted(safe_pids):
            try:
                os.kill(p, 0)
                if is_safe_to_kill(p):
                    os.kill(p, signal.SIGKILL)
            except OSError:
                pass

    print(f"VRAM released ({stopped_count} target(s) stopped)" if stopped_count else "VRAM already clear")
    return True


def _split_env_and_argv(tokens):
    env_overrides = {}
    idx = 0
    while idx < len(tokens):
        tok = tokens[idx]
        if re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", tok):
            k, v = tok.split("=", 1)
            env_overrides[k] = os.path.expanduser(v)
            idx += 1
        else:
            break
    argv = [os.path.expanduser(a) for a in tokens[idx:]]
    return env_overrides, argv


def _resolve_executable(exe):
    if "/" in exe:
        return exe if os.path.isfile(exe) and os.access(exe, os.X_OK) else None
    return shutil.which(exe)


def run_command_safely(cmd_str, label=None):
    display = label or cmd_str
    try:
        tokens = shlex.split(cmd_str)
    except ValueError as e:
        print(f"Invalid command syntax: {e}")
        return False

    env_overrides, argv = _split_env_and_argv(tokens)
    if not argv:
        print("Empty command")
        return False

    # Handle systemctl --user start <unit> synchronously for real status reporting
    if (
        len(argv) >= 4
        and os.path.basename(argv[0]) == "systemctl"
        and argv[1] == "--user"
        and argv[2] == "start"
    ):
        unit = argv[3]
        cat_chk = subprocess.run(
            ["systemctl", "--user", "cat", unit],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        if cat_chk.returncode != 0:
            print(f"Unit '{unit}' not found — add a custom preset")
            return False
        res = subprocess.run(argv, capture_output=True, text=True, timeout=5)
        if res.returncode != 0:
            err = (res.stderr or res.stdout or "").strip().splitlines()
            msg = err[-1] if err else f"exit {res.returncode}"
            print(f"Failed to start {unit}: {msg}")
            return False
        print(f"Started {display}")
        return True

    resolved = _resolve_executable(argv[0])
    if not resolved:
        print(f"Command not found: {argv[0]}")
        return False

    run_env = os.environ.copy()
    run_env.update(env_overrides)

    proc = subprocess.Popen(
        argv,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        env=run_env,
        start_new_session=True,
    )
    time.sleep(0.15)
    rc = proc.poll()
    if rc is not None and rc != 0:
        print(f"{display} exited immediately (code {rc})")
        return False

    print(f"Started {display}")
    return True


def start_engine(engine_name):
    custom_presets = load_custom_presets()
    for cp in custom_presets:
        if cp["id"] == engine_name:
            return run_command_safely(cp["cmd"], label=cp["name"])

    builtin_commands = {
        "llama-server": ("Llama Server", "systemctl --user start llama-server.service"),
        "llama-router": ("Llama Router", "systemctl --user start llama-router.service"),
        "dsh": ("DeepSeek", "dsh web"),
        "ollama": ("Ollama", "ollama serve"),
        "strata": ("Strata", "strata launch"),
        "voicestudio": ("VoiceStudio", "systemctl --user start voicestudio.service"),
        "voxtype": ("Voxtype", "systemctl --user start voxtype.service"),
        "vllm": ("vLLM", "vllm serve"),
        "koboldcpp": ("KoboldCPP", "koboldcpp"),
    }

    if engine_name in builtin_commands:
        label, cmd = builtin_commands[engine_name]
        return run_command_safely(cmd, label=label)

    print(f"Unknown engine: {engine_name}")
    return False


def copy_to_clipboard(text):
    candidates = [
        (["wl-copy"], "wl-copy"),
        (["xclip", "-selection", "clipboard"], "xclip"),
        (["xsel", "--clipboard", "--input"], "xsel"),
    ]
    for argv, binary in candidates:
        if shutil.which(binary):
            try:
                p = subprocess.Popen(argv, stdin=subprocess.PIPE, stderr=subprocess.DEVNULL)
                p.communicate(input=text.encode("utf-8"), timeout=2)
                if p.returncode == 0:
                    print(f"Copied: {text}")
                    return True
            except Exception as e:
                print(f"Clipboard error ({binary}): {e}")
                return False
    print("No clipboard tool found (install wl-clipboard)")
    return False


def main():
    if len(sys.argv) < 2:
        print("Usage: ai-ctl.py [stop <target> | stop-all | start <engine> | add-preset <id> <name> <pattern> <cmd> | remove-preset <id> | copy <text>]")
        sys.exit(1)

    cmd = sys.argv[1].lower()
    ok = False
    if cmd == "stop" and len(sys.argv) >= 3:
        ok = stop_target(sys.argv[2])
    elif cmd in ("stop-all", "free-all", "kill-all", "release-all"):
        ok = stop_all()
    elif cmd == "start" and len(sys.argv) >= 3:
        ok = start_engine(sys.argv[2])
    elif cmd == "add-preset" and len(sys.argv) >= 6:
        ok = add_preset(sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5])
    elif cmd == "remove-preset" and len(sys.argv) >= 3:
        ok = remove_preset(sys.argv[2])
    elif cmd == "copy" and len(sys.argv) >= 3:
        ok = copy_to_clipboard(sys.argv[2])
    else:
        print(f"Unknown command or missing arguments: {cmd}")
        sys.exit(1)

    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
