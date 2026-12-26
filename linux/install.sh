#!/usr/bin/env bash
set -euo pipefail

# install.sh — One-command auto-installer for local-llm on Linux.
# Works BOTH inside a cloned repo and piped via curl:
#   git clone https://github.com/marceloasl99/local-llm.git && cd local-llm/linux && ./install.sh
#   curl -fsSL https://raw.githubusercontent.com/marceloasl99/local-llm/main/linux/install.sh | bash

REPO_URL="${LOCAL_LLM_REPO:-https://github.com/marceloasl99/local-llm.git}"
INSTALL_DIR="${LOCAL_LLM_HOME:-$HOME/local-llm}"
RUNTIME_MODE="auto"
INSTALL_TUI=1
STARTER_MODEL="Qwen2.5-1.5B-Instruct-Q4_K_M.gguf"
MODEL_EXPLICIT=0
NO_MODEL=0
NO_BENCH=0
NO_LINK=0
ASSUME_YES=0

usage() {
  cat <<'EOF'
Usage: ./install.sh [OPTIONS]

Options:
  --dir <path>      Target directory when cloning automatically (default: ~/local-llm)
  --auto            Auto-detect GPU/Vulkan and install best runtime (default)
  --cpu             Install CPU-only runtime
  --vulkan          Install Vulkan GPU runtime
  --both            Install both CPU and Vulkan runtimes
  --cuda            Install NVIDIA CUDA runtime
  --no-tui          Skip Python venv / Textual TUI installation
  --model <file>    Download a specific starter model (default: Qwen2.5-1.5B-Instruct-Q4_K_M.gguf)
  --no-model        Skip starter model download
  --no-bench        Skip hardware benchmark
  --no-link         Skip installing ~/.local/bin/local-llm launcher
  -y, --yes         Non-interactive install (accept defaults automatically)
  -h, --help        Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dir)      INSTALL_DIR="${2:-}"; shift 2 ;;
    --auto)     RUNTIME_MODE="auto"; shift ;;
    --cpu)      RUNTIME_MODE="cpu"; shift ;;
    --vulkan)   RUNTIME_MODE="vulkan"; shift ;;
    --both)     RUNTIME_MODE="both"; shift ;;
    --cuda)     RUNTIME_MODE="cuda"; shift ;;
    --no-tui)   INSTALL_TUI=0; shift ;;
    --model)    STARTER_MODEL="${2:-}"; MODEL_EXPLICIT=1; shift 2 ;;
    --no-model) NO_MODEL=1; shift ;;
    --no-bench) NO_BENCH=1; shift ;;
    --no-link)  NO_LINK=1; shift ;;
    -y|--yes)   ASSUME_YES=1; shift ;;
    -h|--help)  usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done

echo "=== local-llm v1.1.0 Linux Auto-Installer ==="

# 1. Verify base prerequisites
MISSING=()
for cmd in git curl tar python3; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    MISSING+=("$cmd")
  fi
done

if [[ "${#MISSING[@]}" -gt 0 ]]; then
  echo "Error: missing required tool(s): ${MISSING[*]}" >&2
  if command -v apt-get >/dev/null 2>&1; then
    echo "Install with: sudo apt-get update && sudo apt-get install -y ${MISSING[*]}" >&2
  elif command -v dnf >/dev/null 2>&1; then
    echo "Install with: sudo dnf install -y ${MISSING[*]}" >&2
  elif command -v pacman >/dev/null 2>&1; then
    echo "Install with: sudo pacman -S --needed ${MISSING[*]}" >&2
  fi
  exit 1
fi

# 2. Resolve repo directory (standalone zip, current git checkout, or clone)
SCRIPT_SRC="${BASH_SOURCE[0]:-}"
LINUX_DIR=""
if [[ -n "$SCRIPT_SRC" && -f "$SCRIPT_SRC" ]]; then
  CAND_DIR="$(cd "$(dirname "$SCRIPT_SRC")" && pwd)"
  if [[ -f "$CAND_DIR/download-runtime.sh" && -f "$CAND_DIR/tui.py" ]]; then
    LINUX_DIR="$CAND_DIR"
    REPO_DIR="$CAND_DIR"
  elif [[ -f "$CAND_DIR/download-runtime.sh" && -f "$CAND_DIR/../tui.py" ]]; then
    LINUX_DIR="$CAND_DIR"
    REPO_DIR="$(cd "$LINUX_DIR/.." && pwd)"
  fi
fi

if [[ -z "$LINUX_DIR" ]]; then
  REPO_DIR="$INSTALL_DIR"
  if [[ -d "$REPO_DIR/.git" ]]; then
    echo "[ OK ] Existing repository found at: $REPO_DIR"
    git -C "$REPO_DIR" pull --ff-only || true
  elif [[ -e "$REPO_DIR" ]]; then
    echo "Error: $REPO_DIR already exists and is not a git repository." >&2
    exit 1
  else
    echo "=== Cloning $REPO_URL into $REPO_DIR ==="
    git clone --depth 1 "$REPO_URL" "$REPO_DIR"
  fi
  LINUX_DIR="$REPO_DIR/linux"
fi

if [[ ! -d "$LINUX_DIR" ]]; then
  echo "Error: Linux directory not found at $LINUX_DIR" >&2
  exit 1
fi

chmod +x "$LINUX_DIR"/*.sh
echo "[ OK ] Using Linux directory: $LINUX_DIR"

# 3. Create isolated Python venv for Textual TUI (PEP 668 safe)
if [[ "$INSTALL_TUI" -eq 1 && -f "$REPO_DIR/requirements.txt" ]]; then
  VENV_DIR="$LINUX_DIR/.venv"
  echo "=== Setting up isolated Python environment (.venv) for TUI ==="
  if [[ ! -x "$VENV_DIR/bin/python" ]]; then
    if ! python3 -m venv "$VENV_DIR" >/dev/null 2>&1; then
      echo "[WARN] python3-venv is unavailable; skipping TUI install (classic mode still works)."
      echo "       On Debian/Ubuntu: sudo apt-get install -y python3-venv"
      INSTALL_TUI=0
    fi
  fi
  if [[ "$INSTALL_TUI" -eq 1 && -x "$VENV_DIR/bin/python" ]]; then
    if "$VENV_DIR/bin/python" -m pip install --upgrade pip >/dev/null 2>&1 && \
       "$VENV_DIR/bin/python" -m pip install -r "$REPO_DIR/requirements.txt"; then
      echo "[ OK ] Textual TUI installed in $VENV_DIR"
    else
      echo "[WARN] Could not install Python TUI packages; classic mode remains available."
    fi
  fi
fi

# 4. Install llama.cpp runtime
echo "=== Installing llama.cpp runtime (mode: $RUNTIME_MODE) ==="
"$LINUX_DIR/download-runtime.sh" "--$RUNTIME_MODE"

# 5. Starter model download
if [[ "$NO_MODEL" -eq 0 ]]; then
  HAS_GGUF=0
  for d in "$LINUX_DIR" "$REPO_DIR"; do
    if compgen -G "$d/*.gguf" >/dev/null 2>&1; then
      HAS_GGUF=1
      break
    fi
  done

  if [[ "$MODEL_EXPLICIT" -eq 1 ]]; then
    "$LINUX_DIR/download-models.sh" --model "$STARTER_MODEL"
  elif [[ "$HAS_GGUF" -eq 1 ]]; then
    echo "[SKIP] Existing .gguf model(s) detected."
  elif [[ "$ASSUME_YES" -eq 1 ]]; then
    echo "=== Downloading recommended starter model: $STARTER_MODEL ==="
    "$LINUX_DIR/download-models.sh" --model "$STARTER_MODEL"
  elif [[ -t 0 ]]; then
    echo ""
    echo "Starter model recommendation: $STARTER_MODEL (~1.1 GB, fast on CPU & GPU)"
    read -r -p "Download [Y] starter model / [M] open model menu / [N] skip? [Y/m/n]: " ANS || ANS="n"
    case "${ANS^^}" in
      ""|Y|YES) "$LINUX_DIR/download-models.sh" --model "$STARTER_MODEL" ;;
      M|MENU)   "$LINUX_DIR/download-models.sh" ;;
      *)        echo "[SKIP] Model download skipped. Run ./download-models.sh anytime." ;;
    esac
  else
    echo "[SKIP] Non-interactive shell without --yes; run ./download-models.sh to fetch models."
  fi
fi

# 6. Hardware benchmark
if [[ "$NO_BENCH" -eq 0 ]]; then
  if compgen -G "$LINUX_DIR/*.gguf" >/dev/null 2>&1 || compgen -G "$REPO_DIR/*.gguf" >/dev/null 2>&1; then
    echo "=== Running hardware benchmark ==="
    "$LINUX_DIR/benchmark-hardware.sh" || echo "[WARN] Benchmark skipped/failed; continuing."
  else
    echo "[SKIP] No .gguf model installed yet — skipping hardware benchmark."
  fi
fi

# 7. Install ~/.local/bin/local-llm command
if [[ "$NO_LINK" -eq 0 ]]; then
  BIN_DIR="$HOME/.local/bin"
  LAUNCHER="$BIN_DIR/local-llm"
  mkdir -p "$BIN_DIR"
  cat >"$LAUNCHER" <<EOF
#!/usr/bin/env bash
exec "$LINUX_DIR/run.sh" "\$@"
EOF
  chmod +x "$LAUNCHER"
  echo "[ OK ] Installed launcher command: $LAUNCHER"
  case ":${PATH:-}:" in
    *":$BIN_DIR:"*) ;;
    *) echo "       Add to PATH if needed: export PATH=\"\$HOME/.local/bin:\$PATH\"" ;;
  esac
fi

echo ""
echo "=== Installation Complete ==="
echo "Run anytime with:"
if [[ "$NO_LINK" -eq 0 ]]; then
  echo "  local-llm"
fi
echo "  $LINUX_DIR/run.sh"
echo "  $LINUX_DIR/run.sh --server    # Web Browser UI + OpenAI Local API"
echo "  $LINUX_DIR/run.sh --classic   # Zero-TUI classic terminal mode"
