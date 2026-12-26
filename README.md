# local-llm

[![Platform](https://img.shields.io/badge/Platform-Windows%2010%2F11-0078D4?logo=windows&logoColor=white)](#requirements)
[![PowerShell](https://img.shields.io/badge/PowerShell-5.1%2B-5391FE?logo=powershell&logoColor=white)](#requirements)
[![Backend](https://img.shields.io/badge/Backend-llama.cpp-orange)](#architecture)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

A lightweight, zero-dependency Windows terminal launcher for running local `.gguf` language models powered by [`llama.cpp`](https://github.com/ggml-org/llama.cpp) (`llama-server.exe`). It combines a clean `.bat` + PowerShell interface with **live SSE streaming**, **curated + auto-discovered models**, **smart CPU/GPU tuning**, **KV-cache-friendly session memory**, and **real-time performance metrics**.

![local-llm Model Launcher Menu](docs/screenshots/menu.png)

<p align="center">
  <a href="#key-features">Features</a> •
  <a href="#screenshots">Screenshots</a> •
  <a href="#quick-start">Quick Start</a> •
  <a href="#model-catalog">Models</a> •
  <a href="#benchmarks-measured-on-cpu">Benchmarks</a> •
  <a href="#in-chat-commands">Commands</a> •
  <a href="#configuration">Configuration</a> •
  <a href="#gpu-acceleration-cuda--vulkan">GPU Setup</a> •
  <a href="#architecture">Architecture</a>
</p>

---

## Key Features

- **Organized Model Launcher + Auto-Discovery**: Separates local models into **Standard (`censored`)** and **Uncensored (`uncensored`)** groups with real file sizes and installed counts. Drop any extra `.gguf` file into the folder and it appears automatically.
- **Live SSE Streaming with `<think>` Suppression**: Streams tokens directly to the terminal as they are generated, tracks **Time to First Token (TTFT)**, and cleanly strips leading `<think>...</think>` blocks from reasoning models.
- **Smart Max-Performance CPU Defaults + GPU Detection**:
  - Defaults to **Auto max** (`physical cores` for token generation, `logical threads` for prompt batching) — measurably faster than oversubscribing Hyper-Threading on CPU inference.
  - Customizable per launch (`N` or `G/B`) or via environment variables.
  - Automatically scans `runtime-cuda`, `runtime-vulkan`, and `runtime-gpu` and parses `llama-server.exe --list-devices` to offer GPU offloading (`-ngl 99` or custom layer count).
- **KV-Cache-Friendly Temporary Session Memory**:
  - Pin facts with `/mem <fact>` (manage with `/mem del <n>` and `/mem clear`).
  - Older turns are written to `memoria_sessao.tmp` only when context hits **80%**, keeping the `system` prompt immutable so the KV cache stays hot across turns.
  - Temporary logs and session files are automatically removed on `/exit` or `/clear`.
- **On-Demand Date/Time Injection**: Only injects the local clock when a message asks about the date or time, preventing small models from looping or wasting prompt tokens.
- **Built-in Model Downloader**: `download-models.ps1` downloads any or all of the 8 curated `Q4_K_M` models directly from Hugging Face with resumable `curl.exe` transfers.
- **Full Session Controls**: Switch models mid-session (`/switch`), adjust sampling temperature live (`/temp`), inspect stats (`/stats`), and export conversations to Markdown (`/save`).
- **Automatic Free Port Selection**: Checks `127.0.0.1:18080` before launching and shifts to the next free port automatically if busy.

---

## Screenshots

### Model Launcher Menu
Detects CPU cores/threads, free RAM, GPU backend availability, and installed `.gguf` files (grouped into `censored` and `uncensored`).

![Model Launcher Menu](docs/screenshots/menu.png)

### Live Streaming Chat & Session Metrics
Shows real output from `Qwen2.5-1.5B-Instruct-Q4_K_M.gguf` on CPU (`4 gen / 8 batch threads`), pinned `/mem` recall, KV cache hits, TTFT, token counts, generation speed (`t/s`), `/stats`, and Session Summary.

![Streaming Chat Session](docs/screenshots/chat.png)

### GGUF Model Downloader
Interactive and scriptable Hugging Face downloader (`.\download-models.ps1`) showing installed status, sizes, and batch download options (`[C]`, `[U]`, `[A]`).

![GGUF Model Downloader](docs/screenshots/downloader.png)

---

## Quick Start

### Requirements

- **Windows 10 / 11** with **PowerShell 5.1+**
- **`curl.exe`** (pre-installed on Windows 10/11)
- A [`llama.cpp`](https://github.com/ggml-org/llama.cpp/releases) Windows release extracted so `llama-server.exe` lives in one of:
  - `runtime-cpu\llama-server.exe` *(CPU build)*
  - `runtime-cuda\llama-server.exe` *(NVIDIA CUDA build)*
  - `runtime-vulkan\llama-server.exe` *(AMD / Intel / NVIDIA Vulkan build)*
  - `runtime-gpu\llama-server.exe` *(generic GPU build)*

### Setup

1. **Clone the repository**
   ```powershell
   git clone https://github.com/marceloasl99/local-llm.git
   cd local-llm
   ```

2. **Add the `llama.cpp` runtime**
   Download a Windows release archive from [ggml-org/llama.cpp Releases](https://github.com/ggml-org/llama.cpp/releases) and extract its contents into `runtime-cpu\` (or a GPU runtime folder such as `runtime-cuda\` / `runtime-vulkan\`).

3. **Download models**
   Run the interactive downloader:
   ```powershell
   .\download-models.ps1
   ```
   Or download non-interactively:
   ```powershell
   .\download-models.ps1 -Censored      # All 4 standard models
   .\download-models.ps1 -Uncensored    # All 4 uncensored models
   .\download-models.ps1 -All           # All 8 curated models
   .\download-models.ps1 -Model "Qwen"  # Match a specific model by name
   ```

4. **Launch the chat**
   ```powershell
   .\run.bat
   ```
   - Pick a model number (`1–11+`).
   - Press **Enter** to use **Auto max** CPU threads, enter `N` (e.g., `4`), or specify `G/B` (e.g., `4/8`).
   - If a GPU compute backend is detected, press **Enter** to offload all layers (`-ngl 99`) or enter a custom layer count.

---

## Model Catalog

All `.gguf` files are stored in the repository root and ignored by git. In addition to the curated catalog below, `run.bat` **automatically discovers any extra `.gguf` file** placed in the root directory.

### Standard Models (`censored`)

| File | Approx. Size | Source / Notes |
| --- | :---: | --- |
| `lfm3.gguf` | 1.05 GB | Local model (Liquid AI LFM3) |
| `qwen.gguf` | 378 MB | Local ultra-light Qwen model |
| `Llama-3.2-1B-Instruct-Q4_K_M.gguf` | 770 MB | [`bartowski/Llama-3.2-1B-Instruct-GGUF`](https://huggingface.co/bartowski/Llama-3.2-1B-Instruct-GGUF) |
| `Qwen2.5-1.5B-Instruct-Q4_K_M.gguf` | 940 MB | [`bartowski/Qwen2.5-1.5B-Instruct-GGUF`](https://huggingface.co/bartowski/Qwen2.5-1.5B-Instruct-GGUF) |
| `SmolLM2-1.7B-Instruct-Q4_K_M.gguf` | 1007 MB | [`bartowski/SmolLM2-1.7B-Instruct-GGUF`](https://huggingface.co/bartowski/SmolLM2-1.7B-Instruct-GGUF) |
| `gemma-3-1b-it-Q4_K_M.gguf` | 769 MB | [`unsloth/gemma-3-1b-it-GGUF`](https://huggingface.co/unsloth/gemma-3-1b-it-GGUF) |

### Uncensored Models (`uncensored`)

| File | Approx. Size | Source / Notes |
| --- | :---: | --- |
| `gemma-3-1b-it-abliterated.q4_k_m.gguf` | 769 MB | Local Gemma 3 1B abliterated |
| `Dolphin3.0-Llama3.2-1B-Q4_K_M.gguf` | 770 MB | [`bartowski/Dolphin3.0-Llama3.2-1B-GGUF`](https://huggingface.co/bartowski/Dolphin3.0-Llama3.2-1B-GGUF) |
| `Llama-3.2-1B-Instruct-abliterated.Q4_K_M.gguf` | 911 MB | [`mradermacher/Llama-3.2-1B-Instruct-abliterated-GGUF`](https://huggingface.co/mradermacher/Llama-3.2-1B-Instruct-abliterated-GGUF) |
| `Qwen2.5-1.5B-Instruct-abliterated.Q4_K_M.gguf` | 940 MB | [`mradermacher/Qwen2.5-1.5B-Instruct-abliterated-GGUF`](https://huggingface.co/mradermacher/Qwen2.5-1.5B-Instruct-abliterated-GGUF) |
| `SmolLM2-1.7B-Instruct-abliterated.Q4_K_M.gguf` | 1007 MB | [`mradermacher/SmolLM2-1.7B-Instruct-abliterated-GGUF`](https://huggingface.co/mradermacher/SmolLM2-1.7B-Instruct-abliterated-GGUF) |

---

## Benchmarks (Measured on CPU)

Measured locally on **Intel Core i5-1135G7 (4 cores / 8 threads)**, **7.7 GB RAM**, `llama.cpp b13718` (`--no-ui --no-warmup`, `ctx = 2048`, `-t 4 -tb 8`):

| Model | Size | Load Time | Prompt Speed | Generation Speed |
| --- | :---: | :---: | :---: | :---: |
| `qwen.gguf` | 378 MB | `1.43 s` | `240.3 t/s` | `33.3 t/s` |
| `Llama-3.2-1B-Instruct-Q4_K_M.gguf` | 770 MB | `3.31 s` | `159.0 t/s` | `16.0 t/s` |
| `gemma-3-1b-it-Q4_K_M.gguf` | 769 MB | `2.26 s` | `48.3 t/s` | `10.5 t/s` |
| `Qwen2.5-1.5B-Instruct-Q4_K_M.gguf` | 940 MB | `3.41 s` | `59.5 t/s` | `10.4 t/s` |
| `lfm3.gguf` | 1.05 GB | `3.08 s` | `64.6 t/s` | `9.7 t/s` |
| `SmolLM2-1.7B-Instruct-Q4_K_M.gguf` | 1007 MB | `2.89 s` | `106.4 t/s` | `9.2 t/s` |

> [!TIP]
> **Why Auto Max uses `physical / logical` threads (`-t 4 -tb 8`):** On `Qwen2.5-1.5B-Instruct-Q4_K_M.gguf`, running with **`4` generation / `8` batch threads** achieved **`10.4 t/s`** generation (`59.5 t/s` prompt, `3.41 s` load), compared to only **`3.6 t/s`** generation (`44.2 t/s` prompt, `7.39 s` load) when oversubscribing **`8` generation / `8` batch threads** — a **2.9× speedup** during generation.

---

## In-Chat Commands

| Command | Action |
| --- | --- |
| `/help` | Show the list of in-chat commands |
| `/mem` | Show pinned notes (numbered), compacted turns, and active window usage |
| `/mem <fact>` | Pin a fact to temporary session memory |
| `/mem del <n>` | Remove pinned note `#n` |
| `/mem clear` | Clear pinned notes while keeping conversation history |
| `/temp [0.0-2.0]` | Show or update sampling temperature live |
| `/stats` | Show model, mode, context percentage, token totals, and average speed |
| `/save [filename]` | Export conversation transcript to Markdown (default: `chat_YYYY-MM-DD_HHmmss.md`) |
| `/switch` | Stop the current server and return to the model selector |
| `/clear` | Clear chat history, pinned notes, and compacted summary |
| `/exit` | Stop `llama-server.exe`, remove temp files, and exit *(aliases: `/quit`, `/sair`)* |

---

## Configuration

### System Prompt Resolution Order

`run.bat` loads the base system prompt from the first source found:

1. **`system_prompt.md`** *(optional personal override — ignored by git; copy from [`system_prompt.example.md`](system_prompt.example.md))*
2. **`memoria.md`** *(default repository prompt)*
3. **Built-in English fallback**

### Environment Variables

Override startup defaults without interactive prompts:

| Variable | Default | Description |
| --- | :---: | --- |
| `LLM_THREADS` | Auto (`physical`) | CPU generation threads (`1` to max logical) |
| `LLM_THREADS_BATCH` | Auto (`logical`) | CPU prompt/batch threads (`1` to max logical; inherits `LLM_THREADS` if only `LLM_THREADS` is set) |
| `LLM_GPU_LAYERS` | `0` (CPU) | Number of model layers offloaded to GPU (`0–999`; `99` offloads all layers of small models) |
| `LLM_CTX` | `2048` | Context window size in tokens (`512–131072`) |
| `LLM_PORT` | `18080` | Preferred local server port (`1024–65535`; auto-increments if busy unless explicitly set) |
| `LLM_TEMP` | `0.6` | Initial sampling temperature (`0.0–2.0`) |
| `LLM_VERBOSE` | `0` | Set to `1` to stream raw `llama-server.exe` startup logs |

Example:

```powershell
$env:LLM_THREADS = "4"
$env:LLM_THREADS_BATCH = "8"
$env:LLM_CTX = "4096"
$env:LLM_TEMP = "0.4"
.\run.bat
```

---

## GPU Acceleration (CUDA / Vulkan)

The CPU-only `llama.cpp` build (`runtime-cpu\`) does not include GPU offload kernels, so `llama-server.exe --list-devices` reports `(none)` even when Windows sees a GPU (such as Intel Iris Xe Graphics).

To enable GPU acceleration:

1. Download a **CUDA** (NVIDIA) or **Vulkan** (AMD / Intel / NVIDIA) Windows build from [ggml-org/llama.cpp Releases](https://github.com/ggml-org/llama.cpp/releases).
2. Extract it into **`runtime-cuda\`** or **`runtime-vulkan\`** (or `runtime-gpu\`).
3. Run `.\run.bat` — it automatically prioritizes GPU runtimes over `runtime-cpu\`, parses `--list-devices`, and prompts for GPU layer offloading (`-ngl 99` by default).

---

## Architecture

```mermaid
flowchart TD
    A["run.bat (UTF-8, smart pause)"] --> B["Detect CPU cores/threads, RAM, GPUs & runtime"]
    B --> C["Load curated catalog + auto-discover *.gguf"]
    C --> D["Interactive Model, Thread & GPU Selector"]
    D --> E["Find free localhost port (18080+)"]
    E --> F["Launch llama-server.exe (--no-ui --no-warmup)"]
    F --> G["Poll /health until ready"]
    G --> H["Interactive Chat Loop (/help, /mem, /temp, /stats, /save, /switch)"]
    H -->|Prompt + on-demand time| I["SSE Streaming POST /v1/chat/completions"]
    I --> J["Strip leading &lt;think&gt; tags &amp; stream tokens"]
    J --> K["Record TTFT, cache_n, tokens &amp; t/s"]
    K -->|Ctx >= 80%| L["Compact older turns to memoria_sessao.tmp"]
    L --> H
    H -->|/switch| M["Stop server &amp; print summary"]
    M --> C
    H -->|/exit| N["Stop server, delete *.tmp &amp; print summary"]
```

---

## Troubleshooting

- **`llama-server.exe not found`**: Extract a `llama.cpp` Windows release into `runtime-cpu\` (or `runtime-cuda\` / `runtime-vulkan\` / `runtime-gpu\`).
- **Port already in use**: Without `LLM_PORT`, `run.bat` automatically tries ports `18080–18099`. If you set `LLM_PORT` explicitly, pick an unused port.
- **Slow CPU generation**: Press **Enter** at the thread prompt to use **Auto max** (physical cores for generation, logical threads for batch). Forcing all Hyper-Threads during generation can cut speed by ~2–3×.
- **Context window full**: Type `/clear` to reset context or launch with a larger window (e.g., `$env:LLM_CTX = "4096"`).
- **GPU not offered**: Verify `.\runtime-cuda\llama-server.exe --list-devices` (or `runtime-vulkan\`) lists a compute device. The `runtime-cpu\` build is CPU-only.
- **Verbose startup diagnostics**: Run `$env:LLM_VERBOSE = "1"; .\run.bat` to inspect full `llama-server.exe` initialization logs.

---

## License

This project is licensed under the [MIT License](LICENSE).
