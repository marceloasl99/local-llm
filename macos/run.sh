#!/usr/bin/env bash
set -euo pipefail

# run.sh — macOS launcher for local-llm (Apple Silicon Metal + Intel Homebrew).
# Automatically launches the responsive Textual TUI when installed, or falls back
# to a clean interactive bash + python3 classic launcher with Web UI & Local API.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f "$SCRIPT_DIR/tui.py" ]]; then
  ROOT_DIR="$SCRIPT_DIR"
else
  ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
fi

USE_CLASSIC=0
SERVER_MODE=0
RUN_BENCH=0
MODEL_ARG=""
TUI_ARGS=()

usage() {
  cat <<'EOF'
Usage: ./run.sh [OPTIONS]

Options:
  --classic          Force classic terminal launcher (skip Textual TUI)
  --server, --api, --web
                     Start in dedicated Web Browser UI / Local API server mode
  --bench, -b        Run macOS hardware benchmark (Metal vs CPU vs Hybrid)
  --model <file>     Pre-select a .gguf model file
  --theme <name>     Initial TUI theme (github-dark, claude, antigravity, opencode, dracula, tokyo-night, catppuccin, matrix)
  --version, -v      Show local-llm version and exit
  -h, --help         Show this help message

Environment variables:
  LLM_THEME          Default TUI color theme
  LLM_MODE           auto | cpu | hybrid | gpu (default: auto)
  LLM_CTX            Context window size (default: 2048)
  LLM_PORT           Preferred port (default: 18080)
  LLM_HOST           Bind address (default: 127.0.0.1)
  LLM_TEMP           Sampling temperature (default: 0.6)
  LLM_THREADS        Override generation threads (default: physical cores)
  LLM_THREADS_BATCH  Override batch threads (default: logical threads)
  LLM_GPU_LAYERS     Force -ngl value
  LLM_API_KEY        Optional bearer API key
  LLM_NO_UI          Set to 1 to disable built-in browser Web UI
  LLM_VERBOSE        Set to 1 to show llama-server startup logs
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --classic)
      USE_CLASSIC=1
      shift
      ;;
    --server|--api|--web)
      SERVER_MODE=1
      TUI_ARGS+=("--server")
      shift
      ;;
    --bench|-b)
      RUN_BENCH=1
      shift
      ;;
    --model)
      MODEL_ARG="${2:-}"
      TUI_ARGS+=("--model" "$MODEL_ARG")
      shift 2
      ;;
    --theme)
      TUI_ARGS+=("--theme" "${2:-}")
      shift 2
      ;;
    --version|-v)
      echo "local-llm v1.1.0"
      exit 0
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ "$RUN_BENCH" -eq 1 ]]; then
  exec "$SCRIPT_DIR/benchmark-hardware.sh"
fi

# Auto-launch responsive Textual TUI when python3 + textual + tui.py are available
if [[ "$USE_CLASSIC" -eq 0 ]] && command -v python3 >/dev/null 2>&1 && [[ -f "$ROOT_DIR/tui.py" ]]; then
  if python3 -c "import textual" >/dev/null 2>&1; then
    exec env LOCAL_LLM_DIR="$SCRIPT_DIR" python3 "$ROOT_DIR/tui.py" "${TUI_ARGS[@]}"
  fi
fi

if ! command -v python3 >/dev/null 2>&1; then
  echo "Error: python3 is required for the interactive macOS launcher." >&2
  exit 1
fi

export LOCAL_LLM_DIR="$SCRIPT_DIR"

python3 - "$SCRIPT_DIR" "$ROOT_DIR" "$SERVER_MODE" "$MODEL_ARG" <<'PYEOF'
import datetime as dt
import json
import os
import platform
import re
import shutil
import signal
import socket
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

script_dir = Path(sys.argv[1]).resolve()
root_dir = Path(sys.argv[2]).resolve()
default_server_mode = sys.argv[3] == "1"
preselect_model = sys.argv[4].strip()

profile_path = script_dir / "hardware_profile.json"
if str(root_dir) not in sys.path:
    sys.path.insert(0, str(root_dir))

RX_COMPUTE_DEV = re.compile(r"^\s+(CUDA|ROCm|Vulkan|Metal|MTL|SYCL|OpenCL|HIP|RPC|KOMPUTE)\d*:\s+.+", re.IGNORECASE)
RX_THINK = re.compile(r"(?s)</think>\s*(.+)$")


def cmd_out(cmd: list[str], timeout: int = 5) -> str:
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, errors="replace")
        return (r.stdout or "").strip() if r.returncode == 0 else ""
    except Exception:
        return ""


def detect_hw() -> dict:
    cpu = cmd_out(["sysctl", "-n", "machdep.cpu.brand_string"]) or platform.processor() or "Unknown CPU"
    phys_raw = cmd_out(["sysctl", "-n", "hw.physicalcpu"])
    log_raw = cmd_out(["sysctl", "-n", "hw.logicalcpu"])
    mem_raw = cmd_out(["sysctl", "-n", "hw.memsize"])
    phys = int(phys_raw) if phys_raw.isdigit() else max(1, (os.cpu_count() or 2) // 2)
    log = int(log_raw) if log_raw.isdigit() else max(1, os.cpu_count() or 2)
    ram_gb = round(int(mem_raw) / (1024**3), 1) if mem_raw.isdigit() else 0.0
    arch = platform.machine().lower()
    gpu_type = "apple_silicon" if arch == "arm64" else "integrated"
    return {"cpu": cpu, "phys": phys, "log": log, "ram_gb": ram_gb, "arch": arch, "gpu_type": gpu_type}


def find_server_exe() -> tuple[Path | None, bool, str]:
    cands = [
        script_dir / "runtime-metal" / "llama-server",
        script_dir / "runtime-cpu" / "llama-server",
        root_dir / "runtime-metal" / "llama-server",
        root_dir / "runtime-cpu" / "llama-server",
    ]
    exe = next((p for p in cands if p.is_file() and os.access(p, os.X_OK)), None)
    if exe is None:
        found = shutil.which("llama-server")
        if found:
            exe = Path(found)
    if exe is None:
        return None, False, "none"
    try:
        r = subprocess.run([str(exe), "--list-devices"], capture_output=True, text=True, timeout=6, errors="replace")
        out = (r.stdout or "") + "\n" + (r.stderr or "")
    except Exception:
        out = ""
    devs = [ln.strip() for ln in out.splitlines() if RX_COMPUTE_DEV.match(ln) and "(none)" not in ln.lower()]
    if devs:
        return exe, True, "Metal" if any("MTL" in d.upper() or "METAL" in d.upper() for d in devs) else "GPU"
    return exe, False, "CPU"


def load_profile(cpu_name: str) -> dict | None:
    if not profile_path.is_file():
        return None
    try:
        data = json.loads(profile_path.read_text(encoding="utf-8"))
        if isinstance(data, dict) and data.get("recommended_mode"):
            if cpu_name == "Unknown CPU" or data.get("cpu") == cpu_name:
                return data
    except Exception:
        pass
    return None


def find_local_models() -> list[Path]:
    found = []
    seen = set()
    for folder in (script_dir, root_dir):
        if not folder.is_dir():
            continue
        for p in sorted(folder.glob("*.gguf"), key=lambda x: x.name.lower()):
            if p.name.lower() not in seen and p.is_file() and p.stat().st_size > 10 * 1024 * 1024:
                found.append(p)
                seen.add(p.name.lower())
    return found


def find_free_port(preferred: int) -> int:
    for p in range(preferred, preferred + 25):
        try:
            with socket.create_connection(("127.0.0.1", p), timeout=0.12):
                continue
        except OSError:
            return p
    return preferred


def resolve_system_prompt() -> str:
    for p in (script_dir / "system_prompt.md", script_dir / "memoria.md", root_dir / "memoria.md"):
        if p.is_file():
            return p.read_text(encoding="utf-8").strip()
    return "Respond clearly, objectively, and concisely. Do not output internal reasoning."


hw = detect_hw()
compute_mode = os.environ.get("LLM_MODE", "auto").strip().lower() or "auto"
interface_mode = "server" if (default_server_mode or os.environ.get("LLM_INTERFACE", "").lower() == "server") else "terminal"
ctx_size = int(os.environ.get("LLM_CTX", "2048") or "2048")
pref_port = int(os.environ.get("LLM_PORT", "18080") or "18080")
host = os.environ.get("LLM_HOST", "127.0.0.1").strip() or "127.0.0.1"
temperature = float(os.environ.get("LLM_TEMP", "0.6") or "0.6")
api_key = os.environ.get("LLM_API_KEY", "").strip()
no_ui = os.environ.get("LLM_NO_UI", "0").strip() == "1"
verbose = os.environ.get("LLM_VERBOSE", "0").strip() == "1"
explicit_ngl = os.environ.get("LLM_GPU_LAYERS", "").strip()
threads_gen = int(os.environ.get("LLM_THREADS", "") or str(hw["phys"]))
threads_batch = int(os.environ.get("LLM_THREADS_BATCH", "") or str(hw["log"]))


def pick_ngl(has_gpu: bool, prof: dict | None) -> tuple[int, str]:
    if explicit_ngl.lstrip("-").isdigit():
        n = max(0, int(explicit_ngl))
        return (n if has_gpu else 0), f"LLM_GPU_LAYERS ({n})"
    if compute_mode == "cpu":
        return 0, "CPU"
    if compute_mode == "hybrid":
        return (14, "Hybrid (14)") if has_gpu else (0, "CPU (no GPU)")
    if compute_mode == "gpu":
        return (99, "Metal GPU (Full)") if has_gpu else (0, "CPU (no GPU)")
    if prof:
        pm = str(prof.get("recommended_mode", "cpu"))
        pn = int(prof.get("recommended_ngl", 0) or 0)
        if pm == "gpu" and has_gpu:
            return pn or 99, f"Auto GPU (bench: {prof.get('recommended_gen_tps', '?')} t/s)"
        if pm == "hybrid" and has_gpu:
            return pn or 14, f"Auto Hybrid (bench: {prof.get('recommended_gen_tps', '?')} t/s)"
        return 0, f"Auto CPU (bench: {prof.get('recommended_gen_tps', '?')} t/s)"
    if hw["gpu_type"] == "apple_silicon" and has_gpu:
        return 99, "Auto Metal GPU"
    return 0, "Auto CPU"


def open_browser(url: str) -> None:
    if sys.platform == "darwin":
        subprocess.Popen(["open", url], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    else:
        import webbrowser
        webbrowser.open(url)


def stream_chat(port: int, model_name: str, mode_label: str, ngl: int) -> str:
    base_url = f"http://127.0.0.1:{port}"
    display_host = "127.0.0.1" if host in ("0.0.0.0", "127.0.0.1") else host
    web_url = f"http://{display_host}:{port}"
    api_url = f"{web_url}/v1/chat/completions"

    print(f"\nReady! Model: {model_name} | {mode_label} (-ngl {ngl}) | {threads_gen}/{threads_batch}t | ctx {ctx_size}")
    if not no_ui:
        print(f"Web UI: {web_url}")
    print(f"API:    {api_url}")
    print("Commands: /web | /api | /mem [note] | /temp [v] | /clear | /switch | /exit\n")

    sys_prompt = resolve_system_prompt()
    messages = [{"role": "system", "content": sys_prompt}]
    pinned_notes: list[str] = []
    temp = temperature

    while True:
        try:
            user_text = input("You: ").strip()
        except (EOFError, KeyboardInterrupt):
            return "exit"
        if not user_text:
            continue
        low = user_text.lower()
        if low in ("/exit", "/quit", "/sair"):
            return "exit"
        if low == "/switch":
            return "switch"
        if low == "/web":
            open_browser(web_url)
            print(f"Opened {web_url}")
            continue
        if low == "/api":
            print(f"  POST {api_url}")
            print(f'  curl {api_url} -H "Content-Type: application/json" -d \'{{"model":"local","messages":[{{"role":"user","content":"Hello!"}}]}}\'')
            continue
        if low == "/clear":
            messages = [{"role": "system", "content": sys_prompt}]
            pinned_notes.clear()
            print("Conversation and memory cleared.")
            continue
        if low == "/mem":
            if not pinned_notes:
                print("Memory is empty. Use: /mem <fact>")
            else:
                for i, n in enumerate(pinned_notes, 1):
                    print(f"  [{i}] {n}")
            continue
        if low.startswith("/mem "):
            note = user_text[5:].strip()
            if note == "clear":
                pinned_notes.clear()
                print("Pinned notes cleared.")
            elif note:
                pinned_notes.append(note)
                print(f"Pinned note #{len(pinned_notes)}.")
            continue
        if low.startswith("/temp"):
            parts = user_text.split()
            if len(parts) == 2:
                try:
                    temp = max(0.0, min(2.0, float(parts[1])))
                    print(f"Temperature set to {temp}")
                except ValueError:
                    print("Invalid temperature (0.0-2.0).")
            else:
                print(f"Current temperature: {temp}")
            continue

        payload_msgs = list(messages)
        if pinned_notes:
            note_block = "Pinned session memory:\n- " + "\n- ".join(pinned_notes)
            payload_msgs.append({"role": "system", "content": note_block})
        payload_msgs.append({"role": "user", "content": user_text})

        body = json.dumps({
            "model": "local",
            "messages": payload_msgs,
            "temperature": temp,
            "stream": True,
            "cache_prompt": True,
        }).encode("utf-8")
        headers = {"Content-Type": "application/json; charset=utf-8"}
        if api_key:
            headers["Authorization"] = f"Bearer {api_key}"
        req = urllib.request.Request(f"{base_url}/v1/chat/completions", data=body, headers=headers, method="POST")

        t0 = time.monotonic()
        ttft = None
        reply_parts: list[str] = []
        timings = {}
        print("AI: ", end="", flush=True)
        try:
            with urllib.request.urlopen(req, timeout=180) as resp:
                for raw_line in resp:
                    line = raw_line.decode("utf-8", errors="replace").strip()
                    if not line.startswith("data:"):
                        continue
                    chunk = line[5:].strip()
                    if chunk == "[DONE]":
                        break
                    obj = json.loads(chunk)
                    if obj.get("timings"):
                        timings = obj["timings"]
                    choices = obj.get("choices") or []
                    if choices:
                        delta = (choices[0].get("delta") or {}).get("content") or ""
                        if delta:
                            if ttft is None:
                                ttft = time.monotonic() - t0
                            reply_parts.append(delta)
                            print(delta, end="", flush=True)
            print("")
        except Exception as exc:
            print(f"\n[Error] {exc}")
            continue

        full_reply = "".join(reply_parts)
        m = RX_THINK.search(full_reply)
        clean_reply = m.group(1).strip() if m else full_reply.strip()
        wall = time.monotonic() - t0
        p_tps = float(timings.get("prompt_per_second") or 0.0)
        g_tps = float(timings.get("predicted_per_second") or 0.0)
        c_n = int(timings.get("predicted_n") or 0)
        ttft_s = ttft if ttft is not None else wall
        print(f"   [{c_n} tok | {g_tps:.1f} t/s gen | {p_tps:.1f} t/s prompt | TTFT {ttft_s:.2f}s | {wall:.2f}s]")
        messages.append({"role": "user", "content": user_text})
        messages.append({"role": "assistant", "content": clean_reply})


def server_console(port: int, model_name: str, mode_label: str, ngl: int) -> str:
    display_host = "127.0.0.1" if host in ("0.0.0.0", "127.0.0.1") else host
    web_url = f"http://{display_host}:{port}"
    api_url = f"{web_url}/v1/chat/completions"

    print("\n=== Dedicated Server Mode (Web UI + Local API) ===")
    print(f"Model:   {model_name} | {mode_label} (-ngl {ngl}) | ctx {ctx_size}")
    if not no_ui:
        print(f"Web UI:  {web_url}")
    print(f"Models:  {web_url}/v1/models")
    print(f"API:     {api_url}")
    print("\nControls: [O] Open Browser | [T] Test API | [C] Code Examples | [S] Switch Model | [Q] Quit")

    while True:
        try:
            cmd = input("Server> ").strip().upper()
        except (EOFError, KeyboardInterrupt):
            return "exit"
        if cmd == "Q":
            return "exit"
        if cmd == "S":
            return "switch"
        if cmd == "O":
            open_browser(web_url)
            print(f"Opened {web_url}")
        elif cmd == "T":
            try:
                t0 = time.monotonic()
                body = json.dumps({
                    "model": "local",
                    "messages": [{"role": "user", "content": "Say OK"}],
                    "max_tokens": 12,
                    "temperature": 0,
                }).encode("utf-8")
                headers = {"Content-Type": "application/json"}
                if api_key:
                    headers["Authorization"] = f"Bearer {api_key}"
                req = urllib.request.Request(f"http://127.0.0.1:{port}/v1/chat/completions", data=body, headers=headers, method="POST")
                with urllib.request.urlopen(req, timeout=30) as r:
                    data = json.loads(r.read().decode("utf-8", errors="replace"))
                reply = data["choices"][0]["message"]["content"].strip()
                g_tps = float((data.get("timings") or {}).get("predicted_per_second") or 0.0)
                print(f"[ OK ] 200 OK ({time.monotonic() - t0:.2f}s | {g_tps:.1f} t/s): {reply}")
            except Exception as exc:
                print(f"[FAIL] {exc}")
        elif cmd == "C":
            print(f'\ncurl {api_url} \\\n  -H "Content-Type: application/json" \\\n  -d \'{{"model":"local","messages":[{{"role":"user","content":"Hello!"}}]}}\'\n')


def launch_model(model_path: Path, exe: Path, has_gpu: bool, prof: dict | None) -> str:
    ngl, mode_label = pick_ngl(has_gpu, prof)
    port = find_free_port(pref_port)
    out_log = script_dir / f"server_out_{port}.tmp"
    err_log = script_dir / f"server_err_{port}.tmp"
    cmd = [
        str(exe),
        "-m", str(model_path),
        "-c", str(ctx_size),
        "-t", str(threads_gen),
        "-tb", str(threads_batch),
        "-ngl", str(ngl),
        "-np", os.environ.get("LLM_SLOTS", "1"),
        "--host", host,
        "--port", str(port),
    ]
    cmd.append("--no-ui" if no_ui else "--ui")
    if api_key:
        cmd.extend(["--api-key", api_key])

    print(f"\nLoading {model_path.name} ({mode_label}, -ngl {ngl}, {threads_gen}/{threads_batch}t, ctx {ctx_size}) on port {port}...")
    proc = None
    out_f = None
    err_f = None

    def cleanup():
        nonlocal proc
        if proc is not None and proc.poll() is None:
            try:
                proc.terminate()
                proc.wait(timeout=2.5)
            except Exception:
                try:
                    proc.kill()
                except Exception:
                    pass
        proc = None
        for f in (out_log, err_log):
            try:
                f.unlink()
            except OSError:
                pass

    try:
        if verbose:
            proc = subprocess.Popen(cmd)
        else:
            out_f = open(out_log, "wb")
            err_f = open(err_log, "wb")
            proc = subprocess.Popen(cmd, stdout=out_f, stderr=err_f)
            out_f.close()
            err_f.close()

        t0 = time.monotonic()
        ready = False
        for _ in range(240):
            if proc.poll() is not None:
                break
            try:
                with urllib.request.urlopen(f"http://127.0.0.1:{port}/health", timeout=1.0) as r:
                    if b'"ok"' in r.read():
                        ready = True
                        break
            except Exception:
                pass
            time.sleep(0.15)
        if not ready:
            print("Error: llama-server failed to start.")
            if err_log.is_file():
                print(err_log.read_text(encoding="utf-8", errors="replace")[-1200:])
            return "switch"
        print(f"Loaded in {time.monotonic() - t0:.2f}s.")

        if interface_mode == "server":
            return server_console(port, model_path.name, mode_label, ngl)
        return stream_chat(port, model_path.name, mode_label, ngl)
    finally:
        cleanup()


while True:
    exe, has_gpu, backend = find_server_exe()
    prof = load_profile(hw["cpu"])
    models = find_local_models()

    if preselect_model and exe:
        match = next((m for m in models if m.name.lower() == preselect_model.lower()), None)
        if match:
            preselect_model = ""
            res = launch_model(match, exe, has_gpu, prof)
            if res == "exit":
                break
            continue

    print("\n=== local-llm v1.1.0 (macOS Classic Launcher) ===")
    print(f"CPU: {hw['cpu']} ({hw['phys']} phys / {hw['log']} log | {hw['arch']}) | RAM: {hw['ram_gb']:.1f} GB")
    print(f"Runtime: {exe if exe else 'NOT FOUND (press [R] to install)'} | Backend: {backend} | Mode: {compute_mode.upper()} | UI: {interface_mode.upper()}")
    if prof:
        print(f"Profile: {prof.get('recommended_mode','').upper()} ({prof.get('recommended_gen_tps','?')} t/s on {prof.get('benchmark_model','')})")
    print("Top bar: [A] Auto  [C] CPU  [H] Hybrid  [G] Metal GPU  |  [T] Terminal  [W] Server/API")
    print("Tools:   [B] Hardware Bench  [M] 5-Prompt Model Bench  [D] Download Models  [R] Download Runtime  [0] Quit")
    print("")
    if models:
        for i, m in enumerate(models, 1):
            print(f"  [{i:>2}] {m.name:<48} ({m.stat().st_size / (1024**3):.2f} GB)")
    else:
        print("  (No .gguf models found yet — press [D] to download models)")
    print("")

    try:
        choice = input("Choose model or action: ").strip().upper()
    except (EOFError, KeyboardInterrupt):
        break

    if choice in ("0", "Q"):
        break
    if choice == "A":
        compute_mode = "auto"
    elif choice == "C":
        compute_mode = "cpu"
    elif choice == "H":
        compute_mode = "hybrid"
    elif choice == "G":
        compute_mode = "gpu"
    elif choice == "T":
        interface_mode = "terminal"
    elif choice == "W":
        interface_mode = "server"
    elif choice == "R":
        subprocess.run(["bash", str(script_dir / "download-runtime.sh")])
    elif choice == "D":
        subprocess.run(["bash", str(script_dir / "download-models.sh")])
    elif choice == "B":
        subprocess.run(["bash", str(script_dir / "benchmark-hardware.sh"), "--ctx", str(ctx_size)])
    elif choice == "M":
        names = input("Comma-separated model filenames for 5-prompt benchmark: ").strip()
        if names and (root_dir / "model_benchmark.py").is_file():
            ngl_v, _ = pick_ngl(has_gpu, prof)
            subprocess.run([sys.executable, str(root_dir / "model_benchmark.py"), "--models", names, "--ctx", str(ctx_size), "--ngl", str(ngl_v)])
    elif choice.isdigit():
        idx = int(choice)
        if 1 <= idx <= len(models):
            if not exe:
                print("llama-server not installed. Press [R] first.")
                continue
            res = launch_model(models[idx - 1], exe, has_gpu, prof)
            if res == "exit":
                break
        else:
            print("Invalid model number.")
    else:
        print("Unknown choice.")
PYEOF
