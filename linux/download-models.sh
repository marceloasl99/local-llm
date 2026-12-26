#!/usr/bin/env bash
set -euo pipefail

# download-models.sh — Hardware-tiered Hugging Face GGUF downloader for Linux.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f "$SCRIPT_DIR/models_catalog.json" ]]; then
  ROOT_DIR="$SCRIPT_DIR"
else
  ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
fi

if [[ -f "$SCRIPT_DIR/models_catalog.json" ]]; then
  CATALOG_FILE="$SCRIPT_DIR/models_catalog.json"
elif [[ -f "$ROOT_DIR/models_catalog.json" ]]; then
  CATALOG_FILE="$ROOT_DIR/models_catalog.json"
else
  echo "Error: models_catalog.json not found in $SCRIPT_DIR or $ROOT_DIR." >&2
  exit 1
fi

FILTER_TIER=""
FILTER_CENSOR=""
FILTER_ALL=0
SINGLE_MODEL=""
FORCE=0

usage() {
  cat <<'EOF'
Usage: ./download-models.sh [OPTIONS]

Options:
  --tier <4GB|8GB|16GB>   Download all compatible models in a tier
  --censored              Download all compatible censored models
  --uncensored            Download all compatible uncensored models
  --all                   Download all compatible models in the catalog
  --model <filename>      Download a specific model by catalog filename
  --force                 Allow downloading models marked incompatible for this PC
  -h, --help              Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tier)       FILTER_TIER="${2:-}"; shift 2 ;;
    --censored)   FILTER_CENSOR="censored"; shift ;;
    --uncensored) FILTER_CENSOR="uncensored"; shift ;;
    --all)        FILTER_ALL=1; shift ;;
    --model)      SINGLE_MODEL="${2:-}"; shift 2 ;;
    --force)      FORCE=1; shift ;;
    -h|--help)    usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done

PY_BIN="python3"
if [[ -x "$SCRIPT_DIR/.venv/bin/python" ]]; then
  PY_BIN="$SCRIPT_DIR/.venv/bin/python"
fi

"$PY_BIN" - "$CATALOG_FILE" "$SCRIPT_DIR" "$FILTER_TIER" "$FILTER_CENSOR" "$FILTER_ALL" "$SINGLE_MODEL" "$FORCE" <<'PYEOF'
import json
import platform
import re
import subprocess
import sys
from pathlib import Path

catalog_path = Path(sys.argv[1])
dest_dir = Path(sys.argv[2])
filter_tier = sys.argv[3].strip().upper()
filter_censor = sys.argv[4].strip().lower()
filter_all = sys.argv[5] == "1"
single_model = sys.argv[6].strip()
force = sys.argv[7] == "1"


def cmd_out(cmd: list[str], timeout: int = 5) -> str:
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, errors="replace")
        return (r.stdout or "").strip() if r.returncode == 0 else ""
    except Exception:
        return ""


total_ram_gb = 0.0
try:
    meminfo = Path("/proc/meminfo").read_text(encoding="utf-8", errors="replace")
    m = re.search(r"^MemTotal:\s*(\d+)\s*kB", meminfo, re.MULTILINE)
    if m:
        total_ram_gb = round(int(m.group(1)) / (1024**2), 1)
except Exception:
    pass

cpu_name = platform.processor() or "Unknown CPU"
try:
    cpuinfo = Path("/proc/cpuinfo").read_text(encoding="utf-8", errors="replace")
    m = re.search(r"^(?:model name|Model|Hardware)\s*:\s*(.+)$", cpuinfo, re.MULTILINE)
    if m:
        cpu_name = m.group(1).strip()
except Exception:
    pass

gpu_name = "None detected"
gpu_type = "none"
gpu_vram_gb = 0.0
nv = cmd_out(["nvidia-smi", "--query-gpu=name,memory.total", "--format=csv,noheader,nounits"])
if nv:
    parts = [p.strip() for p in nv.splitlines()[0].split(",")]
    if parts:
        gpu_name = parts[0]
        gpu_type = "discrete"
    if len(parts) >= 2 and parts[1].replace(".", "", 1).isdigit():
        gpu_vram_gb = round(float(parts[1]) / 1024.0, 1)
else:
    lspci = cmd_out(["lspci"])
    for ln in lspci.splitlines():
        if re.search(r"VGA compatible controller|3D controller|Display controller", ln, re.IGNORECASE):
            parts = ln.split(":", 2)
            gpu_name = parts[2].strip() if len(parts) >= 3 else ln.strip()
            gpu_type = "discrete" if re.search(r"NVIDIA|Radeon\s+RX|Intel.*Arc", gpu_name, re.IGNORECASE) else "integrated"
            break

catalog = json.loads(catalog_path.read_text(encoding="utf-8"))


def is_compat(item: dict) -> tuple[bool, str]:
    min_vram = float(item.get("min_vram_gb", 4))
    min_ram = float(item.get("min_ram_gb", 6))
    tier = item.get("tier", "4GB")
    if total_ram_gb <= 0 and gpu_vram_gb <= 0:
        return True, f"OK ({tier})"
    if gpu_type == "discrete" and gpu_vram_gb >= min_vram:
        return True, f"OK ({tier}, {gpu_vram_gb:.1f}GB VRAM)"
    if total_ram_gb >= min_ram:
        return True, f"OK ({tier}, {total_ram_gb:.1f}GB RAM)"
    return False, f"INCOMPAT - requires {min_vram:g}GB VRAM or {min_ram:g}GB RAM"


def download_one(item: dict) -> bool:
    fname = item["file"]
    url = item.get("url")
    dest = dest_dir / fname
    if dest.is_file() and dest.stat().st_size > 10 * 1024 * 1024:
        print(f"[SKIP] {fname} already installed ({dest.stat().st_size // (1024**2)} MB).")
        return True
    if not url:
        print(f"[SKIP] {fname} has no download URL (local model).")
        return False
    compat, reason = is_compat(item)
    if not compat and not force:
        print(f"[SKIP] {fname}: {reason} (use --force to override).")
        return False
    print(f"[DOWN] {fname} (~{item.get('approx_mb', 0)} MB) — {item.get('source', 'HF')}")
    res = subprocess.run(
        ["curl", "-L", "--fail", "--retry", "3", "-C", "-", "--progress-bar", "-o", str(dest), str(url)]
    )
    if res.returncode != 0 or not dest.is_file() or dest.stat().st_size <= 10 * 1024 * 1024:
        print(f"[FAIL] Download failed for {fname} (exit {res.returncode}).")
        return False
    print(f"[ OK ] Installed {fname} ({dest.stat().st_size // (1024**2)} MB).")
    return True


print("=== Linux GGUF Model Downloader ===")
print(f"CPU: {cpu_name} | RAM: {total_ram_gb:.1f} GB")
print(f"GPU: {gpu_name} ({gpu_type}" + (f", {gpu_vram_gb:.1f} GB VRAM" if gpu_vram_gb > 0 else "") + ")")
print(f"Catalog: {catalog_path}")
print(f"Target:  {dest_dir}")
print("")

if single_model or filter_tier or filter_censor or filter_all:
    selected = []
    for item in catalog:
        if not item.get("url"):
            continue
        if single_model and item["file"].lower() != single_model.lower():
            continue
        if filter_tier and str(item.get("tier", "")).upper() != filter_tier:
            continue
        if filter_censor and str(item.get("censorship", "")).lower() != filter_censor:
            continue
        selected.append(item)
    if not selected:
        print("No matching downloadable models found.")
        sys.exit(1)
    ok = sum(1 for item in selected if download_one(item))
    print(f"\nFinished: {ok}/{len(selected)} model(s) ready.")
    sys.exit(0 if ok > 0 else 1)

downloadable = [m for m in catalog if m.get("url")]
idx_map = {}
num = 1
for tier in ("4GB", "8GB", "16GB"):
    group = [m for m in downloadable if str(m.get("tier", "4GB")).upper() == tier]
    if not group:
        continue
    print(f"--- Tier {tier} ---")
    for item in group:
        dest = dest_dir / item["file"]
        installed = dest.is_file() and dest.stat().st_size > 10 * 1024 * 1024
        compat, reason = is_compat(item)
        if installed:
            status = f"[INSTALLED {dest.stat().st_size // (1024**2)} MB]"
        elif compat:
            status = "[OK]"
        else:
            status = f"[{reason}]"
        c_tag = "uncensored" if item.get("censorship") == "uncensored" else "censored"
        print(f"  [{num:>2}] {item['file']:<46} ~{item.get('approx_mb', 0):>5} MB  ({c_tag:<10}) {status}")
        idx_map[str(num)] = item
        num += 1
    print("")

print("Shortcuts: [4] All 4GB tier | [C] Compatible censored | [U] Compatible uncensored | [A] All compatible | [Q] Quit")
choice = input("Select model number or shortcut: ").strip().upper()
if not choice or choice in ("Q", "0"):
    print("Cancelled.")
    sys.exit(0)

if choice in idx_map:
    targets = [idx_map[choice]]
elif choice == "4":
    targets = [m for m in downloadable if str(m.get("tier", "")).upper() == "4GB"]
elif choice == "C":
    targets = [m for m in downloadable if str(m.get("censorship", "")).lower() == "censored" and (is_compat(m)[0] or force)]
elif choice == "U":
    targets = [m for m in downloadable if str(m.get("censorship", "")).lower() == "uncensored" and (is_compat(m)[0] or force)]
elif choice == "A":
    targets = [m for m in downloadable if is_compat(m)[0] or force]
else:
    print(f"Invalid selection: {choice}")
    sys.exit(1)

ok = sum(1 for item in targets if download_one(item))
print(f"\nDone: {ok}/{len(targets)} model(s) ready in {dest_dir}")
PYEOF
