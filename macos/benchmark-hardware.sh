#!/usr/bin/env bash
set -euo pipefail

# benchmark-hardware.sh — Power-aware macOS benchmark (Metal GPU vs CPU vs Hybrid).
# Writes hardware_profile.json in the exact schema used by tui.py and run.sh.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f "$SCRIPT_DIR/tui.py" ]]; then
  ROOT_DIR="$SCRIPT_DIR"
else
  ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
fi

MODEL_ARG=""
CTX_SIZE=2048
MAX_TOKENS=48
MAX_SECONDS=""
PORT=18095

usage() {
  cat <<'EOF'
Usage: ./benchmark-hardware.sh [OPTIONS]

Options:
  --model <file>       Specific .gguf file to benchmark (default: smallest available)
  --ctx <N>            Context size (default: 2048)
  --max-tokens <N>     Tokens per trial (default: 48)
  --max-seconds <N>    Time budget in seconds (auto: 30s Battery / 60s AC)
  --port <N>           Starting localhost port (default: 18095)
  -h, --help           Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --model)       MODEL_ARG="${2:-}"; shift 2 ;;
    --ctx)         CTX_SIZE="${2:-2048}"; shift 2 ;;
    --max-tokens)  MAX_TOKENS="${2:-48}"; shift 2 ;;
    --max-seconds) MAX_SECONDS="${2:-}"; shift 2 ;;
    --port)        PORT="${2:-18095}"; shift 2 ;;
    -h|--help)     usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done

if ! command -v python3 >/dev/null 2>&1; then
  echo "Error: python3 is required to run benchmark-hardware.sh." >&2
  exit 1
fi

# Locate llama-server binary
SERVER_EXE=""
for cand in \
  "$SCRIPT_DIR/runtime-metal/llama-server" \
  "$SCRIPT_DIR/runtime-cpu/llama-server" \
  "$ROOT_DIR/runtime-metal/llama-server" \
  "$ROOT_DIR/runtime-cpu/llama-server"; do
  if [[ -x "$cand" ]]; then
    SERVER_EXE="$cand"
    break
  fi
done
if [[ -z "$SERVER_EXE" ]] && command -v llama-server >/dev/null 2>&1; then
  SERVER_EXE="$(command -v llama-server)"
fi
if [[ -z "$SERVER_EXE" ]]; then
  echo "Error: llama-server not found. Run ./download-runtime.sh first." >&2
  exit 1
fi

# Locate benchmark model
MODEL_PATH=""
if [[ -n "$MODEL_ARG" ]]; then
  if [[ -f "$MODEL_ARG" ]]; then
    MODEL_PATH="$MODEL_ARG"
  elif [[ -f "$SCRIPT_DIR/$MODEL_ARG" ]]; then
    MODEL_PATH="$SCRIPT_DIR/$MODEL_ARG"
  elif [[ -f "$ROOT_DIR/$MODEL_ARG" ]]; then
    MODEL_PATH="$ROOT_DIR/$MODEL_ARG"
  else
    echo "Error: model not found: $MODEL_ARG" >&2
    exit 1
  fi
else
  MODEL_PATH="$(python3 - "$SCRIPT_DIR" "$ROOT_DIR" <<'PYEOF'
import sys
from pathlib import Path

for folder in (Path(sys.argv[1]), Path(sys.argv[2])):
    if not folder.is_dir():
        continue
    ggufs = [p for p in folder.glob("*.gguf") if p.is_file() and p.stat().st_size > 10 * 1024 * 1024]
    if ggufs:
        ggufs.sort(key=lambda p: p.stat().st_size)
        print(str(ggufs[0]))
        break
PYEOF
)"
fi

if [[ -z "$MODEL_PATH" || ! -f "$MODEL_PATH" ]]; then
  echo "Error: no .gguf models found. Run ./download-models.sh first." >&2
  exit 1
fi

PROFILE_PATH="$SCRIPT_DIR/hardware_profile.json"

python3 - "$SERVER_EXE" "$MODEL_PATH" "$PROFILE_PATH" "$CTX_SIZE" "$MAX_TOKENS" "$MAX_SECONDS" "$PORT" <<'PYEOF'
import datetime as dt
import json
import os
import platform
import re
import signal
import socket
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

server_exe = sys.argv[1]
model_path = Path(sys.argv[2])
profile_path = Path(sys.argv[3])
ctx_size = int(sys.argv[4])
max_tokens = int(sys.argv[5])
max_seconds_raw = sys.argv[6].strip()
base_port = int(sys.argv[7])

RX_COMPUTE_DEV = re.compile(r"^\s+(CUDA|ROCm|Vulkan|Metal|MTL|SYCL|OpenCL|HIP|RPC|KOMPUTE)\d*:\s+.+", re.IGNORECASE)
RX_DISCRETE_GPU = re.compile(r"NVIDIA|Radeon\s+RX|Intel.*Arc", re.IGNORECASE)


def cmd_out(cmd: list[str], timeout: int = 6) -> str:
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, errors="replace")
        return (r.stdout or "").strip() if r.returncode == 0 else ""
    except Exception:
        return ""


def detect_power_source() -> str:
    if sys.platform == "darwin":
        out = cmd_out(["pmset", "-g", "batt"])
        if "Battery Power" in out:
            return "Battery"
        if "AC Power" in out:
            return "AC"
    return "AC"


def find_free_port(start: int) -> int:
    for p in range(start, start + 30):
        try:
            with socket.create_connection(("127.0.0.1", p), timeout=0.1):
                continue
        except OSError:
            return p
    raise RuntimeError(f"No free port near {start}")


def detect_devices() -> list[str]:
    try:
        r = subprocess.run([server_exe, "--list-devices"], capture_output=True, text=True, timeout=8, errors="replace")
        text = (r.stdout or "") + "\n" + (r.stderr or "")
    except Exception:
        return []
    devs = []
    in_sec = False
    for line in text.splitlines():
        if "available devices:" in line.lower():
            in_sec = True
            continue
        if not in_sec or not line.strip():
            continue
        if not line[0].isspace():
            break
        if RX_COMPUTE_DEV.match(line) and "(none)" not in line.lower():
            devs.append(line.strip())
    return devs


cpu_name = cmd_out(["sysctl", "-n", "machdep.cpu.brand_string"]) or platform.processor() or "Unknown CPU"
phys_raw = cmd_out(["sysctl", "-n", "hw.physicalcpu"])
log_raw = cmd_out(["sysctl", "-n", "hw.logicalcpu"])
mem_raw = cmd_out(["sysctl", "-n", "hw.memsize"])

physical = int(phys_raw) if phys_raw.isdigit() else max(1, (os.cpu_count() or 2) // 2)
logical = int(log_raw) if log_raw.isdigit() else max(1, os.cpu_count() or 2)
total_ram_gb = round(int(mem_raw) / (1024**3), 1) if mem_raw.isdigit() else 0.0
arch = platform.machine().lower()

gpu_devs = detect_devices()
has_metal = any("MTL" in d.upper() or "METAL" in d.upper() for d in gpu_devs)
has_gpu = bool(gpu_devs)

if arch == "arm64":
    gpu_type = "apple_silicon"
    gpu_name = gpu_devs[0] if gpu_devs else f"{cpu_name} Metal"
    gpu_backend = "Metal" if has_gpu else "CPU"
else:
    if gpu_devs:
        gpu_name = gpu_devs[0]
        gpu_type = "discrete" if RX_DISCRETE_GPU.search(gpu_name) else "integrated"
        gpu_backend = "Metal" if has_metal else "GPU"
    else:
        gpu_name = "None detected"
        gpu_type = "none"
        gpu_backend = "CPU"

power_source = detect_power_source()
max_seconds = int(max_seconds_raw) if max_seconds_raw.isdigit() else (30 if power_source == "Battery" else 60)

print("=== macOS Hardware Benchmark ===")
print(f"CPU:     {cpu_name} ({physical} phys / {logical} log | arch: {arch})")
print(f"RAM:     {total_ram_gb:.1f} GB")
print(f"GPU:     {gpu_name} ({gpu_type})")
print(f"Runtime: {server_exe}")
print(f"Model:   {model_path.name}")
print(f"Power:   {power_source} (budget: {max_seconds}s | max_tokens: {max_tokens} | ctx: {ctx_size})")
print("")

active_proc = None


def stop_active(*_args):
    global active_proc
    if active_proc is not None and active_proc.poll() is None:
        try:
            active_proc.terminate()
            active_proc.wait(timeout=2.5)
        except Exception:
            try:
                active_proc.kill()
            except Exception:
                pass
    active_proc = None


signal.signal(signal.SIGINT, lambda *a: (stop_active(), sys.exit(130)))
signal.signal(signal.SIGTERM, lambda *a: (stop_active(), sys.exit(143)))

trials = []
if has_gpu:
    trials.append(("GPU (Full)", "gpu", gpu_backend, 99))
trials.append(("CPU", "cpu", "CPU", 0))
if has_gpu:
    trials.append(("Hybrid (14)", "hybrid", gpu_backend, 14))

bench_t0 = time.monotonic()
prompt_text = "Explique em 2 frases objetivas a diferenca entre CPU e GPU para rodar modelos LLM locais."
results = []

for label, key, backend, ngl in trials:
    elapsed = time.monotonic() - bench_t0
    remaining = max_seconds - elapsed
    if results and remaining < 6.0:
        print(f"[SKIP] {label}: budget reached ({elapsed:.1f}s/{max_seconds}s).")
        continue

    port = find_free_port(base_port)
    print(f"Testing {label} (-ngl {ngl}, port {port})...", flush=True)
    rec = {
        "mode": label,
        "mode_key": key,
        "backend": backend,
        "ngl": ngl,
        "load_sec": 0.0,
        "prompt_tps": 0.0,
        "gen_tps": 0.0,
        "total_sec": 0.0,
        "ram_mb": 0,
        "status": "FAILED",
    }
    out_log = profile_path.parent / f"bench_out_{port}.tmp"
    err_log = profile_path.parent / f"bench_err_{port}.tmp"
    cmd = [
        server_exe,
        "-m", str(model_path),
        "-c", str(ctx_size),
        "-t", str(physical),
        "-tb", str(logical),
        "-ngl", str(ngl),
        "-np", "1",
        "--no-ui",
        "--no-warmup",
        "--host", "127.0.0.1",
        "--port", str(port),
    ]
    try:
        load_t0 = time.monotonic()
        with open(out_log, "wb") as fout, open(err_log, "wb") as ferr:
            active_proc = subprocess.Popen(cmd, stdout=fout, stderr=ferr)

        ready = False
        for _ in range(200):
            if active_proc.poll() is not None:
                break
            try:
                with urllib.request.urlopen(f"http://127.0.0.1:{port}/health", timeout=1.0) as r:
                    if b'"ok"' in r.read():
                        ready = True
                        break
            except Exception:
                pass
            time.sleep(0.15)

        rec["load_sec"] = round(time.monotonic() - load_t0, 2)
        if not ready:
            print(f"  [FAIL] Server did not become ready ({rec['load_sec']:.2f}s).")
            results.append(rec)
            continue

        # 1-token shader warmup for GPU/Hybrid trials
        if ngl > 0:
            warm_body = json.dumps({
                "messages": [{"role": "user", "content": "Hi"}],
                "max_tokens": 1,
                "temperature": 0,
                "cache_prompt": False,
                "stream": False,
            }).encode("utf-8")
            warm_req = urllib.request.Request(
                f"http://127.0.0.1:{port}/v1/chat/completions",
                data=warm_body,
                headers={"Content-Type": "application/json"},
                method="POST",
            )
            with urllib.request.urlopen(warm_req, timeout=30) as r:
                r.read()

        # Timed benchmark run
        body = json.dumps({
            "messages": [
                {"role": "system", "content": "Responda em portugues de forma curta e direta."},
                {"role": "user", "content": prompt_text},
            ],
            "max_tokens": max_tokens,
            "temperature": 0,
            "seed": 42,
            "cache_prompt": False,
            "stream": False,
        }).encode("utf-8")
        req = urllib.request.Request(
            f"http://127.0.0.1:{port}/v1/chat/completions",
            data=body,
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        t0 = time.monotonic()
        with urllib.request.urlopen(req, timeout=60) as r:
            data = json.loads(r.read().decode("utf-8", errors="replace"))
        wall = time.monotonic() - t0
        timings = data.get("timings") or {}
        rec["prompt_tps"] = round(float(timings.get("prompt_per_second") or 0.0), 1)
        rec["gen_tps"] = round(float(timings.get("predicted_per_second") or 0.0), 1)
        rec["total_sec"] = round(wall, 2)
        rec["status"] = "OK"
        print(f"  [ OK ] load={rec['load_sec']:.2f}s | prompt={rec['prompt_tps']:.1f} t/s | gen={rec['gen_tps']:.1f} t/s | total={rec['total_sec']:.2f}s")
    except Exception as exc:
        print(f"  [FAIL] {exc}")
    finally:
        stop_active()
        for f in (out_log, err_log):
            try:
                f.unlink()
            except OSError:
                pass
    results.append(rec)

ok_results = [r for r in results if r["status"] == "OK"]
if not ok_results:
    print("\nError: no benchmark trials succeeded.")
    sys.exit(1)

ok_results.sort(key=lambda r: (r["gen_tps"], -r["total_sec"]), reverse=True)
winner = ok_results[0]

print("")
print(f"{'Mode':<16} | {'Backend':<8} | {'NGL':>4} | {'Load':>6} | {'Prompt t/s':>10} | {'Gen t/s':>7} | {'Total':>6} | Status")
print("-" * 80)
for r in results:
    mark = " <- BEST" if r is winner else ""
    print(f"{r['mode']:<16} | {r['backend']:<8} | {r['ngl']:>4} | {r['load_sec']:>5.2f}s | {r['prompt_tps']:>10.1f} | {r['gen_tps']:>7.1f} | {r['total_sec']:>5.2f}s | {r['status']}{mark}")

profile = {
    "generated_at": dt.datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
    "power_source": power_source,
    "max_seconds": max_seconds,
    "max_tokens": max_tokens,
    "cpu": cpu_name,
    "physical_cores": physical,
    "logical_threads": logical,
    "total_ram_gb": total_ram_gb,
    "gpu": gpu_name,
    "gpu_type": gpu_type,
    "benchmark_model": model_path.name,
    "recommended_mode": winner["mode_key"],
    "recommended_backend": winner["backend"],
    "recommended_ngl": winner["ngl"],
    "recommended_threads_gen": physical,
    "recommended_threads_batch": logical,
    "recommended_load_sec": winner["load_sec"],
    "recommended_prompt_tps": winner["prompt_tps"],
    "recommended_gen_tps": winner["gen_tps"],
    "recommended_total_sec": winner["total_sec"],
    "igpu_minor_gain_override": False,
    "memory_tradeoff_applied": False,
    "results": results,
}
profile_path.write_text(json.dumps(profile, indent=2) + "\n", encoding="utf-8")
print(f"\nSaved optimal profile to: {profile_path}")
print(f"Recommended mode: {winner['mode_key'].upper()} ({winner['backend']}, -ngl {winner['ngl']}, {winner['gen_tps']:.1f} t/s)")
PYEOF
