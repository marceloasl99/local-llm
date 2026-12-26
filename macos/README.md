# local-llm v1.1.0 for macOS

Run local `.gguf` language models on macOS using [`llama.cpp`](https://github.com/ggml-org/llama.cpp) (`llama-server`), with **native Metal GPU acceleration on Apple Silicon (M1 / M2 / M3 / M4)**, **Homebrew support on Intel Macs**, the **responsive Textual TUI** (`../tui.py` — 8 color themes, live `/` command autocomplete, `/preset`, `/file`, `/compact`, `/copy`, `/undo`, `/doctor`, and arrow-key model selection), a **built-in Web Browser UI**, an **OpenAI-compatible Local API**, and a **5-prompt multi-model benchmark suite**.

---

## Supported Macs

| Architecture | Runtime Installer | GPU Acceleration | Unified / VRAM Notes |
| --- | --- | --- | --- |
| **Apple Silicon (`arm64`: M1–M4)** | `./download-runtime.sh` (official `bin-macos-arm64.tar.gz`) | **Metal (`MTL0`)** built-in | ~75% of Unified Memory usable as GPU VRAM |
| **Intel Mac (`x86_64`)** | `./download-runtime.sh --brew` (`brew install llama.cpp`) | CPU / Homebrew build | Uses standard system RAM |

> **Note:** Recent `ggml-org/llama.cpp` GitHub releases only ship prebuilt `macos-arm64` binaries. Intel Macs install `llama-server` cleanly via Homebrew.

---

## Quick Start

```bash
cd macos
chmod +x *.sh

# 1. Install llama-server (Metal on Apple Silicon, Homebrew on Intel)
./download-runtime.sh

# 2. Download models (auto-filtered by your Mac's RAM / Unified Memory)
./download-models.sh

# 3. Benchmark Metal GPU vs CPU vs Hybrid and save hardware_profile.json
./benchmark-hardware.sh

# 4. Launch local-llm (TUI if textual is installed, else classic launcher)
./run.sh
```

### Optional: Responsive Fixed-Frame TUI

For the full 2-line header + dropdown menus (`[F2]`–`[F7]`) + 2-line telemetry footer interface:

```bash
python3 -m pip install -r ../requirements.txt
./run.sh
```

To force the classic bash/python launcher anytime:

```bash
./run.sh --classic
```

---

## Apple Silicon Unified Memory Tiers

| Mac RAM | Usable Metal Budget (~75%) | Compatible Model Tiers |
| :---: | :---: | --- |
| **8 GB** | ~6.0 GB | `4GB` tier (`1B–3B Q4_K_M`) |
| **16 GB** | ~12.0 GB | `4GB` + `8GB` tiers (`1B–9B Q4_K_M`) |
| **24–36+ GB** | ~18–27+ GB | `4GB` + `8GB` + `16GB` tiers (up to `14B Q4_K_M`) |

Incompatible tiers are disabled automatically in both `./download-models.sh` and `tui.py` (`--force` overrides in CLI scripts).

---

## Scripts Included

| Script | Purpose |
| --- | --- |
| `run.sh` | Main macOS launcher (`--classic`, `--server`/`--api`/`--web`, `--bench`, `--model <file>`) |
| `download-runtime.sh` | Installs `llama-server` into `runtime-metal/` (arm64) or via Homebrew (`--brew` / Intel) |
| `download-models.sh` | Interactive & CLI Hugging Face GGUF downloader (`--tier`, `--censored`, `--uncensored`, `--all`, `--model`) |
| `benchmark-hardware.sh` | Power-aware benchmark (`30s` Battery / `60s` AC via `pmset`) writing `hardware_profile.json` |

---

## Web Browser UI & Local OpenAI API

Every session exposes:

- **Web Browser UI**: `http://127.0.0.1:18080` (open anytime with `/web` in chat or `[O]` in `--server` mode — uses macOS `open`)
- **OpenAI-Compatible API**: `http://127.0.0.1:18080/v1/chat/completions`

```bash
./run.sh --server
```

---

## 5-Prompt Multi-Model Benchmark

In the TUI press **`[F6]`** (`▾ Bench`), or run directly from CLI:

```bash
LOCAL_LLM_DIR="$(pwd)" python3 ../model_benchmark.py --models "Qwen2.5-1.5B-Instruct-Q4_K_M.gguf,Llama-3.2-1B-Instruct-Q4_K_M.gguf"
```

Outputs a single ChatGPT-ready `benchmark_report_YYYY-MM-DD_HHmmss.txt` covering **Programação**, **Redação**, **Raciocínio/Matemática**, **Extração/JSON**, and **Explicação Técnica**.

---

## Troubleshooting

- **macOS Gatekeeper blocks `llama-server`**: `download-runtime.sh` runs `xattr -dr com.apple.quarantine runtime-metal` automatically. If copied manually, run that command yourself.
- **Intel Mac (`x86_64`)**: Run `./download-runtime.sh --brew` (requires [Homebrew](https://brew.sh)).
- **Verify Metal GPU detection**: Run `./runtime-metal/llama-server --list-devices` (or `llama-server --list-devices` for Homebrew) and confirm `MTL0: Apple M...` appears.
- **Environment variables**: Supports the same variables as Windows (`LLM_MODE`, `LLM_CTX`, `LLM_PORT`, `LLM_HOST`, `LLM_TEMP`, `LLM_THREADS`, `LLM_THREADS_BATCH`, `LLM_GPU_LAYERS`, `LLM_API_KEY`, `LLM_NO_UI`, `LLM_VERBOSE`).
