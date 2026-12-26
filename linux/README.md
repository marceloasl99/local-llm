# local-llm v1.1.0 for Linux

Run local `.gguf` language models on Linux (`x86_64` and `arm64`) using [`llama.cpp`](https://github.com/ggml-org/llama.cpp) (`llama-server`), with **automatic CPU / Vulkan / NVIDIA CUDA runtime installation**, an **isolated Python `.venv`** (PEP 668 safe on Ubuntu 24.04 / Debian 12+ / Fedora / Arch), the **responsive Textual TUI** (`../tui.py` — 8 color themes, live `/` command autocomplete, `/preset`, `/file`, `/compact`, `/copy`, `/undo`, `/doctor`, and arrow-key model selection), a **built-in Web Browser UI**, an **OpenAI-compatible Local API**, and a **5-prompt multi-model benchmark suite**.

---

## One-Command `.git` Auto-Install

### Interactive install (recommended)
```bash
git clone https://github.com/marceloasl99/local-llm.git && cd local-llm/linux && ./install.sh
```

### Fully unattended install (auto-downloads starter model + runs benchmark)
```bash
git clone https://github.com/marceloasl99/local-llm.git && cd local-llm/linux && ./install.sh --yes
```

### Direct `curl` bootstrap (auto-clones the `.git` repo into `~/local-llm`)
```bash
curl -fsSL https://raw.githubusercontent.com/marceloasl99/local-llm/main/linux/install.sh | bash -s -- --yes
```

After installation, run anytime from anywhere:
```bash
local-llm              # Textual TUI (falls back to classic mode if no .venv/textual)
local-llm --server     # Dedicated Web Browser UI + OpenAI-compatible Local API
local-llm --classic    # Zero-TUI interactive terminal launcher
local-llm --bench      # Re-run CPU vs Hybrid vs GPU hardware benchmark
```

---

## What `install.sh` Does Automatically

1. Checks prerequisites (`git`, `curl`, `tar`, `python3`) and prints exact `apt`/`dnf`/`pacman` hints if any are missing.
2. Reuses the current `.git` checkout or clones `https://github.com/marceloasl99/local-llm.git` to `~/local-llm` (`--dir <path>` overrides).
3. Creates `linux/.venv` and installs `../requirements.txt` (`textual`) without touching system Python.
4. Auto-detects GPU/Vulkan and downloads the matching official `llama.cpp` Linux runtime (`CPU + Vulkan` if GPU/Vulkan is detected, or `CPU` on headless servers; pass `--cuda` for NVIDIA CUDA).
5. Downloads the recommended starter model (`Qwen2.5-1.5B-Instruct-Q4_K_M.gguf`, or `--model <file>` / `--no-model`).
6. Runs `benchmark-hardware.sh` (`30s` Battery / `60s` AC budget) and writes `hardware_profile.json`.
7. Installs the global shortcut `~/.local/bin/local-llm` (`--no-link` skips).

---

## Scripts Included

| Script | Purpose |
| --- | --- |
| `install.sh` | One-command `.git` auto-installer (`--auto`, `--cpu`, `--vulkan`, `--both`, `--cuda`, `--yes`, `--dir`, `--no-tui`, `--no-model`, `--no-bench`, `--no-link`) |
| `run.sh` | Main Linux launcher (`--classic`, `--server`/`--api`/`--web`, `--bench`, `--model <file>`) |
| `download-runtime.sh` | Installs official `llama.cpp` Linux `x64`/`arm64` runtimes (`CPU`, `Vulkan`, `CUDA` + matching `cudart` if needed) |
| `download-models.sh` | Interactive & CLI Hugging Face GGUF downloader filtered by RAM/VRAM (`--tier`, `--censored`, `--uncensored`, `--all`, `--model`) |
| `benchmark-hardware.sh` | Power-aware benchmark (CPU vs Hybrid vs GPU) with `LD_LIBRARY_PATH` isolation and iGPU minor-gain override |

---

## GPU Acceleration on Linux

- **AMD / Intel / NVIDIA via Vulkan (`--vulkan` / `--both`)**: Works out of the box when Mesa Vulkan / `libvulkan1` drivers are installed.
- **NVIDIA CUDA (`--cuda`)**: Downloads the official `ubuntu-cuda-12.x` build and automatically bundles `cudart` `.so` libraries if `libcudart.so` isn't already installed on the host.
- **Headless Servers / VPS (`--cpu`)**: Auto-detected cleanly when no `/dev/dri/renderD*`, `nvidia-smi`, or `vulkaninfo` is present.

---

## Headless Server / LAN API Mode

```bash
LLM_HOST=0.0.0.0 LLM_PORT=18080 LLM_API_KEY="change-me" local-llm --server
```

- OpenAI-compatible API: `http://<server-ip>:18080/v1/chat/completions`
- Built-in Browser Chat UI: `http://<server-ip>:18080/`
- On headless SSH sessions (`$DISPLAY` and `$WAYLAND_DISPLAY` unset), `/web` prints the URL cleanly instead of failing on `xdg-open`.

---

## Troubleshooting

- **`python3-venv` missing (Ubuntu/Debian)**: Run `sudo apt-get update && sudo apt-get install -y python3-venv`, then re-run `./install.sh`.
- **Vulkan GPU not listed**: Install Vulkan runtime/drivers (e.g. `sudo apt-get install -y libvulkan1 mesa-vulkan-drivers vulkan-tools`) and re-run `./download-runtime.sh --vulkan --force`.
- **`local-llm: command not found`**: Add `~/.local/bin` to your shell `PATH`:
  ```bash
  echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.bashrc && source ~/.bashrc
  ```
- **5-Prompt Multi-Model Benchmark**: Press **`[F6]`** (`▾ Bench`) in the TUI, or run:
  ```bash
  LOCAL_LLM_DIR="$(pwd)" .venv/bin/python ../model_benchmark.py --models "Qwen2.5-1.5B-Instruct-Q4_K_M.gguf,Llama-3.2-1B-Instruct-Q4_K_M.gguf"
  ```
