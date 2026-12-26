#!/usr/bin/env bash
set -euo pipefail

# download-runtime.sh — Download official llama.cpp prebuilt Linux runtimes.
# Supports x86_64 (x64) and aarch64 (arm64): CPU, Vulkan GPU, and NVIDIA CUDA.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RAW_ARCH="$(uname -m)"

case "$RAW_ARCH" in
  x86_64|amd64)  ARCH_TAG="x64" ;;
  aarch64|arm64) ARCH_TAG="arm64" ;;
  *)
    echo "Error: unsupported Linux architecture: $RAW_ARCH (supported: x86_64, aarch64)" >&2
    exit 1
    ;;
esac

MODE="auto"
FORCE=0

usage() {
  cat <<'EOF'
Usage: ./download-runtime.sh [OPTIONS]

Options:
  --auto     Auto-detect GPU/Vulkan; install CPU+Vulkan if present, else CPU (default)
  --cpu      Install CPU-only runtime into runtime-cpu/
  --vulkan   Install Vulkan GPU runtime into runtime-vulkan/
  --both     Install both CPU and Vulkan runtimes
  --cuda     Install NVIDIA CUDA runtime into runtime-cuda/
  --force    Reinstall even if already installed
  -h, --help Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --auto)   MODE="auto"; shift ;;
    --cpu)    MODE="cpu"; shift ;;
    --vulkan) MODE="vulkan"; shift ;;
    --both)   MODE="both"; shift ;;
    --cuda)   MODE="cuda"; shift ;;
    --force)  FORCE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done

has_gpu_or_vulkan() {
  if command -v nvidia-smi >/dev/null 2>&1; then
    return 0
  fi
  if command -v vulkaninfo >/dev/null 2>&1; then
    return 0
  fi
  if compgen -G "/dev/dri/renderD*" >/dev/null 2>&1; then
    return 0
  fi
  if command -v ldconfig >/dev/null 2>&1 && ldconfig -p 2>/dev/null | grep -q "libvulkan\.so\.1"; then
    return 0
  fi
  return 1
}

if [[ "$MODE" == "auto" ]]; then
  if has_gpu_or_vulkan; then
    echo "GPU/Vulkan capability detected on Linux ($ARCH_TAG) -> installing CPU + Vulkan."
    MODE="both"
  else
    echo "No GPU/Vulkan device detected ($ARCH_TAG) -> installing CPU runtime."
    MODE="cpu"
  fi
fi

API_URL="https://api.github.com/repos/ggml-org/llama.cpp/releases?per_page=10"
API_JSON=""

ensure_api_json() {
  if [[ -z "$API_JSON" ]]; then
    echo "=== Querying latest ggml-org/llama.cpp Linux ($ARCH_TAG) release ==="
    API_JSON="$(curl -fsSL -H "User-Agent: local-llm-linux" -H "Accept: application/vnd.github+json" "$API_URL")"
  fi
}

find_asset() {
  local regex="$1"
  ensure_api_json
  printf '%s' "$API_JSON" | python3 - "$regex" <<'PYEOF'
import json, re, sys
pat = re.compile(sys.argv[1])
releases = json.load(sys.stdin)
for rel in releases:
    if rel.get("draft"):
        continue
    for asset in rel.get("assets") or []:
        name = asset.get("name", "")
        if pat.match(name):
            tag = rel.get("tag_name", "")
            url = asset.get("browser_download_url", "")
            print(f"{tag}\t{name}\t{url}")
            sys.exit(0)
sys.exit(1)
PYEOF
}

extract_runtime() {
  local tarball="$1"
  local dest_dir="$2"
  local tmp_extract="$3"

  mkdir -p "$tmp_extract"
  tar -xzf "$tarball" -C "$tmp_extract"

  local found_bin
  found_bin="$(find "$tmp_extract" -type f -name 'llama-server' | head -n 1 || true)"
  if [[ -z "$found_bin" ]]; then
    echo "Error: llama-server binary not found inside $(basename "$tarball")." >&2
    return 1
  fi

  local src_dir
  src_dir="$(dirname "$found_bin")"
  rm -rf "$dest_dir"
  mkdir -p "$dest_dir"
  cp -R "$src_dir"/. "$dest_dir/"
  chmod +x "$dest_dir/llama-server"
  find "$dest_dir" -maxdepth 1 -type f -name 'llama-*' -exec chmod +x {} + 2>/dev/null || true
}

install_backend() {
  local backend="$1"
  local dest_dir="$SCRIPT_DIR/runtime-$backend"

  if [[ -x "$dest_dir/llama-server" && "$FORCE" -eq 0 ]]; then
    echo "[SKIP] $backend runtime already installed at: $dest_dir/llama-server"
    return 0
  fi

  local regex=""
  case "$backend" in
    cpu)    regex="^llama-b\d+-bin-ubuntu-${ARCH_TAG}\.tar\.gz$" ;;
    vulkan) regex="^llama-b\d+-bin-ubuntu-vulkan-${ARCH_TAG}\.tar\.gz$" ;;
    cuda)   regex="^llama-b\d+-bin-ubuntu-cuda-12\.\d+-${ARCH_TAG}\.tar\.gz$" ;;
  esac

  local info=""
  info="$(find_asset "$regex")" || true
  if [[ -z "$info" && "$backend" == "cuda" ]]; then
    info="$(find_asset "^llama-b\d+-bin-ubuntu-cuda-\d+\.\d+-${ARCH_TAG}\.tar\.gz$")" || true
  fi
  if [[ -z "$info" ]]; then
    echo "Error: no matching $backend asset found for Linux $ARCH_TAG." >&2
    return 1
  fi

  local tag name url
  IFS=$'\t' read -r tag name url <<< "$info"
  echo "=== [$backend] Downloading $tag — $name ==="

  local tmp_dir
  tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/local-llm-linux-rt.XXXXXX")"
  trap 'rm -rf "$tmp_dir"' RETURN

  curl -L --fail --retry 3 --progress-bar -o "$tmp_dir/$name" "$url"
  extract_runtime "$tmp_dir/$name" "$dest_dir" "$tmp_dir/extract"

  # For CUDA, bundle matching cudart if libcudart is not already on the system
  if [[ "$backend" == "cuda" ]]; then
    local has_cudart=0
    if command -v ldconfig >/dev/null 2>&1 && ldconfig -p 2>/dev/null | grep -q "libcudart\.so"; then
      has_cudart=1
    fi
    if [[ "$has_cudart" -eq 0 ]]; then
      local cuda_ver=""
      cuda_ver="$(printf '%s' "$name" | sed -nE 's/.*cuda-([0-9]+\.[0-9]+).*/\1/p')"
      if [[ -n "$cuda_ver" ]]; then
        local rt_info=""
        rt_info="$(find_asset "^cudart-llama-b\d+-bin-ubuntu-cuda-${cuda_ver//./\\.}-${ARCH_TAG}\.tar\.gz$")" || true
        if [[ -n "$rt_info" ]]; then
          local rt_tag rt_name rt_url
          IFS=$'\t' read -r rt_tag rt_name rt_url <<< "$rt_info"
          echo "=== [cuda] Bundling CUDA runtime libraries: $rt_name ==="
          curl -L --fail --retry 3 --progress-bar -o "$tmp_dir/$rt_name" "$rt_url"
          mkdir -p "$tmp_dir/cudart"
          tar -xzf "$tmp_dir/$rt_name" -C "$tmp_dir/cudart"
          find "$tmp_dir/cudart" -type f -name '*.so*' -exec cp -P {} "$dest_dir/" \;
        fi
      fi
    fi
  fi

  echo "[ OK ] Installed $backend runtime ($tag) to: $dest_dir"
  echo "--- Device check ($backend) ---"
  LD_LIBRARY_PATH="$dest_dir:${LD_LIBRARY_PATH:-}" "$dest_dir/llama-server" --list-devices 2>&1 || true
}

case "$MODE" in
  cpu)    install_backend cpu ;;
  vulkan) install_backend vulkan ;;
  both)   install_backend cpu; install_backend vulkan ;;
  cuda)   install_backend cuda ;;
esac
