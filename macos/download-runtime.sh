#!/usr/bin/env bash
set -euo pipefail

# download-runtime.sh — Install llama.cpp (llama-server) on macOS.
# Apple Silicon (arm64): downloads official bin-macos-arm64.tar.gz with Metal GPU built-in.
# Intel Mac (x86_64) or --brew: installs via Homebrew (`brew install llama.cpp`).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNTIME_DIR="$SCRIPT_DIR/runtime-metal"
ARCH="$(uname -m)"
USE_BREW=0
FORCE=0

usage() {
  cat <<'EOF'
Usage: ./download-runtime.sh [OPTIONS]

Options:
  --metal    Install prebuilt Apple Silicon Metal runtime into runtime-metal/ (default on arm64)
  --brew     Install/upgrade llama.cpp via Homebrew (recommended on Intel Macs)
  --force    Reinstall even if already installed
  -h, --help Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --metal) USE_BREW=0; shift ;;
    --brew)  USE_BREW=1; shift ;;
    --force) FORCE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done

install_via_brew() {
  echo "=== Installing llama.cpp via Homebrew ==="
  if [[ "$ARCH" != "arm64" ]]; then
    echo "Note: Official ggml-org/llama.cpp GitHub releases only ship prebuilt macOS arm64 binaries."
    echo "      On Intel Macs ($ARCH), Homebrew is the recommended installation method."
  fi
  if ! command -v brew >/dev/null 2>&1; then
    echo "Error: Homebrew is not installed." >&2
    echo "Install Homebrew first from https://brew.sh and re-run ./download-runtime.sh --brew" >&2
    exit 1
  fi
  if command -v llama-server >/dev/null 2>&1 && [[ "$FORCE" -eq 0 ]]; then
    echo "[SKIP] llama-server already available at: $(command -v llama-server)"
  elif brew list --formula llama.cpp >/dev/null 2>&1; then
    if [[ "$FORCE" -eq 1 ]]; then
      brew upgrade llama.cpp || true
    else
      echo "[ OK ] Homebrew formula llama.cpp is already installed."
    fi
  else
    brew install llama.cpp
  fi

  if ! command -v llama-server >/dev/null 2>&1; then
    echo "Error: llama-server was not found on PATH after Homebrew install." >&2
    exit 1
  fi
  echo "[ OK ] llama-server: $(command -v llama-server)"
  echo "=== Checking compute devices ==="
  llama-server --list-devices 2>&1 || true
}

if [[ "$ARCH" != "arm64" || "$USE_BREW" -eq 1 ]]; then
  install_via_brew
  exit 0
fi

# Apple Silicon (arm64) prebuilt Metal release
if [[ -x "$RUNTIME_DIR/llama-server" && "$FORCE" -eq 0 ]]; then
  echo "[SKIP] Metal runtime already installed at: $RUNTIME_DIR/llama-server"
  echo "       Use --force to update to the latest build."
  "$RUNTIME_DIR/llama-server" --list-devices 2>&1 || true
  exit 0
fi

echo "=== Querying latest ggml-org/llama.cpp macOS arm64 (Metal) release ==="
API_URL="https://api.github.com/repos/ggml-org/llama.cpp/releases?per_page=10"
API_JSON="$(curl -fsSL -H "User-Agent: local-llm-macos" -H "Accept: application/vnd.github+json" "$API_URL")"

ASSET_INFO=""
if command -v python3 >/dev/null 2>&1; then
  ASSET_INFO="$(printf '%s' "$API_JSON" | python3 -c '
import json, re, sys
releases = json.load(sys.stdin)
pat = re.compile(r"^llama-b\d+-bin-macos-arm64\.tar\.gz$")
for rel in releases:
    if rel.get("draft") or rel.get("prerelease"):
        continue
    for asset in rel.get("assets") or []:
        name = asset.get("name", "")
        if pat.match(name):
            tag = rel.get("tag_name", "")
            dl = asset.get("browser_download_url", "")
            print(f"{tag}\t{name}\t{dl}")
            sys.exit(0)
sys.exit(1)
')" || true
fi

if [[ -z "$ASSET_INFO" ]]; then
  # Fallback grep/awk parser if python3 is unavailable
  DOWNLOAD_URL="$(printf '%s' "$API_JSON" | grep -oE 'https://github\.com/ggml-org/llama\.cpp/releases/download/[^"]+/llama-b[0-9]+-bin-macos-arm64\.tar\.gz' | head -n 1 || true)"
  if [[ -n "$DOWNLOAD_URL" ]]; then
    ASSET_NAME="$(basename "$DOWNLOAD_URL")"
    RELEASE_TAG="$(basename "$(dirname "$DOWNLOAD_URL")")"
    ASSET_INFO="$(printf '%s\t%s\t%s' "$RELEASE_TAG" "$ASSET_NAME" "$DOWNLOAD_URL")"
  fi
fi

if [[ -z "$ASSET_INFO" ]]; then
  echo "Error: Could not find a llama-b*-bin-macos-arm64.tar.gz release asset." >&2
  echo "You can try Homebrew instead: ./download-runtime.sh --brew" >&2
  exit 1
fi

IFS=$'\t' read -r RELEASE_TAG ASSET_NAME DOWNLOAD_URL <<< "$ASSET_INFO"
echo "Found: $RELEASE_TAG — $ASSET_NAME"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/local-llm-rt.XXXXXX")"
cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

TARBALL="$TMP_DIR/$ASSET_NAME"
echo "=== Downloading $ASSET_NAME ==="
curl -L --fail --retry 3 --progress-bar -o "$TARBALL" "$DOWNLOAD_URL"

EXTRACT_DIR="$TMP_DIR/extract"
mkdir -p "$EXTRACT_DIR"
echo "=== Extracting archive ==="
tar -xzf "$TARBALL" -C "$EXTRACT_DIR"

FOUND_BIN="$(find "$EXTRACT_DIR" -type f -name 'llama-server' | head -n 1 || true)"
if [[ -z "$FOUND_BIN" ]]; then
  echo "Error: llama-server binary was not found inside $ASSET_NAME." >&2
  exit 1
fi

SRC_DIR="$(dirname "$FOUND_BIN")"
rm -rf "$RUNTIME_DIR"
mkdir -p "$RUNTIME_DIR"

# Copy binary, shared libraries, and Metal shader files into runtime-metal/
cp -R "$SRC_DIR"/. "$RUNTIME_DIR/"

# Also ensure any *.metal shaders from parent extracted dirs are copied alongside
while IFS= read -r metal_file; do
  dest_metal="$RUNTIME_DIR/$(basename "$metal_file")"
  if [[ ! -f "$dest_metal" ]]; then
    cp "$metal_file" "$dest_metal"
  fi
done < <(find "$EXTRACT_DIR" -type f -name '*.metal' 2>/dev/null || true)

chmod +x "$RUNTIME_DIR/llama-server"
find "$RUNTIME_DIR" -maxdepth 1 -type f -name 'llama-*' -exec chmod +x {} + 2>/dev/null || true

# Clear macOS Gatekeeper quarantine flag (best-effort)
if command -v xattr >/dev/null 2>&1; then
  xattr -dr com.apple.quarantine "$RUNTIME_DIR" 2>/dev/null || true
fi

echo "[ OK ] Installed Metal runtime ($RELEASE_TAG) to: $RUNTIME_DIR"
echo "=== Verifying Metal GPU device detection ==="
"$RUNTIME_DIR/llama-server" --list-devices 2>&1 || true
