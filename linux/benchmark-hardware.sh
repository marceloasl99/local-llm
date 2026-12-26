#!/usr/bin/env bash
set -euo pipefail

# benchmark-hardware.sh — Power-aware Linux benchmark (CPU vs Hybrid vs Vulkan/CUDA GPU).
# Writes hardware_profile.json in the exact schema read by tui.py and run.sh.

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

PY_BIN="python3"
if [[ -x "$SCRIPT_DIR/.venv/bin/python" ]]; then
  PY_BIN="$SCRIPT_DIR/.venv/bin/python"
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
  MODEL_PATH="$("$PY_BIN" - "$SCRIPT_DIR" "$ROOT_DIR" <<'PYEOF'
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

"$PY_BIN" - "$SCRIPT_DIR" "$ROOT_DIR" "$MODEL_PATH" "$PROFILE_PATH" "$CTX_SIZE" "$MAX_TOKENS" "$MAX_SECONDS" "$PORT" <<'PYEOF'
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
model_path = Path(sys.argv[3]).resolve()
profile_path = Path(sys.argv[4]).resolve()
ctx_size = int(sys.argv[5])
max_tokens = int(sys.argv[6])
max_seconds_raw = sys.argv[7].strip()
base_port = int(sys.argv[8])

RX_COMPUTE_DEV = re.compile(r"^\s+(CUDA|ROCm|Vulkan|Metal|MTL|SYCL|OpenCL|HIP|RPC|KOMPUTE)\d*:\s+.+", re.IGNORECASE)
RX_DISCRETE_GPU = re.compile(r"NVIDIA|Radeon\s+RX|Intel.*Arc", re.IGNORECASE)


def cmd_out(cmd: list[str], timeout: int = 6) -> str:
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, errors="replace")
        return (r.stdout or "").strip() if r.returncode == 0 else ""
    except Exception:
        return ""


def make_env(exe_path: Path) -> dict[str, str]:
    env = os.environ.copy()
    lib_dir = str(exe_path.parent)
    prev = env.get("LD_LIBRARY_PATH", "")
    env["LD_LIBRARY_PATH"] = f"{lib_dir}:{prev}" if prev else lib_dir
    return env


def detect_power_source() -> str:
    ps_root = Path("/sys/class/power_supply")
    if not ps_root.is_dir():
        return "AC"
    saw_battery = False
    for entry in ps_root.iterdir():
        try:
            ptype = (entry / "type").read_text(encoding="utf-8", errors="ignore").strip().lower()
            if ptype == "mains":
                online = (entry / "online").read_text(encoding="utf-8", errors="ignore").strip()
                if online == "1":
                    return "AC"
            elif ptype == "battery":
                saw_battery = True
                status = (entry / "status").read_text(encoding="utf-8", errors="ignore").strip().lower()
                if status == "discharging":
                    return "Battery"
        except Exception:
            continue
    return "Battery" if saw_battery else "AC"


def query_devices(exe_path: Path) -> list[str]:
    try:
        r = subprocess.run(
            [str(exe_path), "--list-devices"],
            capture_output=True,
            text=True,
            timeout=8,
            errors="replace",
            env=make_env(exe_path),
        )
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


def find_free_port(start: int) -> int:
    for p in range(start, start + 30):
        try:
            with socket.create_connection(("127.0.0.1", p), timeout=0.1):
                continue
        except OSError:
            return p
    raise RuntimeError(f"No free port near {start}")


# Detect CPU, RAM, GPU
logical = max(1, os.cpu_count() or 1)
physical = max(1, logical // 2) if logical >= 2 else logical
cpu_name = platform.processor() or "Unknown CPU"
try:
    cpuinfo = Path("/proc/cpuinfo").read_text(encoding="utf-8", errors="replace")
    for key in ("model name", "Model", "Hardware"):
        m = re.search(rf"^{re.escape(key)}\s*:\s*(.+)$", cpuinfo, re.MULTILINE)
        if m:
            cpu_name = m.group(1).strip()
            break
except Exception:
    pass

lscpu_p = cmd_out(["lscpu", "-p=CORE,SOCKET"])
if lscpu_p:
    cores = set()
    threads = 0
    for ln in lscpu_p.splitlines():
        if ln.startswith("#") or not ln.strip():
            continue
        threads += 1
        cores.add(ln.strip())
    if cores:
        physical = max(1, len(cores))
    if threads > 0:
        logical = max(1, threads)

total_ram_gb = 0.0
try:
    meminfo = Path("/proc/meminfo").read_text(encoding="utf-8", errors="replace")
    m = re.search(r"^MemTotal:\s*(\d+)\s*kB", meminfo, re.MULTILINE)
    if m:
        total_ram_gb = round(int(m.group(1)) / (1024**2), 1)
except Exception:
    pass

gpu_name = "None detected"
gpu_type = "none"
nv = cmd_out(["nvidia-smi", "--query-gpu=name", "--format=csv,noheader"])
if nv:
    gpu_name = nv.splitlines()[0].strip()
    gpu_type = "discrete"
else:
    lspci = cmd_out(["lspci"])
    for ln in lspci.splitlines():
        if re.search(r"VGA compatible controller|3D controller|Display controller", ln, re.IGNORECASE):
            parts = ln.split(":", 2)
            gpu_name = parts[2].strip() if len(parts) >= 3 else ln.strip()
            gpu_type = "discrete" if RX_DISCRETE_GPU.search(gpu_name) else "integrated"
            break

# Locate runtimes (prefer runtime-cuda > runtime-vulkan > runtime-gpu for GPU, runtime-cpu for CPU)
cpu_exe = None
gpu_exe = None
gpu_backend = "GPU"
for root in (script_dir, root_dir):
    cand_cpu = root / "runtime-cpu" / "llama-server"
    if cpu_exe is None and cand_cpu.is_file() and os.access(cand_cpu, os.X_OK):
        cpu_exe = cand_cpu
    if gpu_exe is None:
        for folder, be in (("runtime-cuda", "CUDA"), ("runtime-vulkan", "Vulkan"), ("runtime-gpu", "GPU")):
            cand = root / folder / "llama-server"
            if cand.is_file() and os.access(cand, os.X_OK):
                devs = query_devices(cand)
                if devs:
                    gpu_exe = cand
                    gpu_backend = be
                    break

if cpu_exe is None and gpu_exe is None:
    found = shutil.which("llama-server")
    if found:
        p = Path(found)
        devs = query_devices(p)
        cpu_exe = p
        if devs:
            gpu_exe = p
            joined = " ".join(devs).upper()
            gpu_backend = "CUDA" if "CUDA" in joined else ("Vulkan" if "VULKAN" in joined else ("ROCm" if "ROCM" in joined else "GPU"))

if cpu_exe is None and gpu_exe is None:
    print("Error: llama-server not found. Run ./download-runtime.sh first.", file=sys.stderr)
    sys.exit(1)

if cpu_exe is None:
    cpu_exe = gpu_exe

power_source = detect_power_source()
max_seconds = int(max_seconds_raw) if max_seconds_raw.isdigit() else (30 if power_source == "Battery" else 60)

print("=== Linux Hardware Benchmark ===")
print(f"CPU:     {cpu_name} ({physical} phys / {logical} log)")
print(f"RAM:     {total_ram_gb:.1f} GB")
print(f"GPU:     {gpu_name} ({gpu_type})")
print(f"Runtime: CPU={cpu_exe.name}" + (f" | GPU={gpu_backend} ({gpu_exe.parent.name})" if gpu_exe else ""))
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

trials = [("CPU", "cpu", "CPU", cpu_exe, 0)]
if gpu_exe is not None:
    trials.append(("Hybrid (14)", "hybrid", gpu_backend, gpu_exe, 14))
    trials.append(("GPU (Full)", "gpu", gpu_backend, gpu_exe, 99))

bench_t0 = time.monotonic()
prompt_text = "Explique em 2 frases objetivas a diferenca entre CPU e GPU para rodar modelos LLM locais."
results = []

for label, key, backend, exe, ngl in trials:
    elapsed = time.monotonic() - bench_t0
    if results and (max_seconds - elapsed) < 6.0:
        print(f"[SKIP] {label}: budget reached ({elapsed:.1f}s/{max_seconds}s).")
        continue

    port = find_free_port(base_port)
    print(f"Testing {label} [{backend}] (-ngl {ngl}, port {port})...", flush=True)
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
    out_log = script_dir / f"bench_out_{port}.tmp"
    err_log = script_dir / f"bench_err_{port}.tmp"
    cmd = [
        str(exe),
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
            active_proc = subprocess.Popen(cmd, stdout=fout, stderr=ferr, env=make_env(exe))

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

# Prefer CPU on integrated GPUs when GPU/Hybrid gain is < 10% (avoids shared RAM overhead)
igpu_override = False
cpu_rec = next((r for r in ok_results if r["mode_key"] == "cpu"), None)
if gpu_type == "integrated" and cpu_rec and winner["mode_key"] != "cpu" and cpu_rec["gen_tps"] > 0:
    if winner["gen_tps"] < cpu_rec["gen_tps"] * 1.10:
        winner = cpu_rec
        igpu_override = True

print("")
print(f"{'Mode':<16} | {'Backend':<8} | {'NGL':>4} | {'Load':>6} | {'Prompt t/s':>10} | {'Gen t/s':>7} | {'Total':>6} | Status")
print("-" * 80)
for r in results:
    mark = " <- BEST" if r is winner else ""
    print(f"{r['mode']:<16} | {r['backend']:<8} | {r['ngl']:>4} | {r['load_sec']:>5.2f}s | {r['prompt_tps']:>10.1f} | {r['gen_tps']:>7.1f} | {r['total_sec']:>5.2f}s | {r['status']}{mark}")
if igpu_override:
    print("\nNote: Integrated GPU gain < 10% over CPU — selecting CPU to avoid shared-RAM overhead.")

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
    "igpu_minor_gain_override": igpu_override,
    "memory_tradeoff_applied": False,
    "results": results,
}
profile_path.write_text(json.dumps(profile, indent=2) + "\n", encoding="utf-8")
print(f"\nSaved optimal profile to: {profile_path}")
print(f"Recommended mode: {winner['mode_key'].upper()} ({winner['backend']}, -ngl {winner['ngl']}, {winner['gen_tps']:.1f} t/s)")
PYEOF
