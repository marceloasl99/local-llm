# local-llm

Lightweight Windows launcher for running local `.gguf` language models with `llama.cpp` (`llama-server.exe`). It wraps a hybrid `.bat` + PowerShell chat interface with model grouping, customizable CPU thread usage, optional GPU offload, KV-cache-friendly temporary session memory, and real-time token/speed metrics.

## Features

- **Organized Model Selector**: Groups local models into **Standard (`censored`)** and **Uncensored (`uncensored`)** sections with file sizes and descriptions.
- **Customizable CPU & GPU Support**:
  - Defaults to using **all available logical CPU threads** for maximum speed.
  - Lets you pick a custom thread count (`1` to max) at startup or via environment variables.
  - Automatically checks for GPU-enabled `llama-server.exe` runtimes (`runtime-cuda`, `runtime-vulkan`, `runtime-gpu`) and queries `--list-devices` to offer GPU offloading (`-ngl 99`) when supported.
- **Temporary Session Memory**:
  - Saves pinned facts (`/mem <fact>`) and compacted older turns in `memoria_sessao.tmp` (automatically deleted on `/exit` or `/clear`).
  - Auto-compacts only when context reaches `80%` of the window so the KV cache stays hot across turns.
- **On-Demand Date/Time Injection**: Only sends the current local date/time when a message asks about it, keeping small models from looping or wasting prompt tokens.
- **Performance Optimizations**: Reuses a single HTTP client, disables the built-in web UI (`--no-ui`) and warmup run (`--no-warmup`), uses anti-repetition sampling defaults, and tracks prompt/generation speed (`t/s`).

## Supported Models

Place `.gguf` files in the project root directory (ignored by git):

### Standard (`censored`)
| File | Notes |
| --- | --- |
| `lfm3.gguf` | Liquid AI LFM3 (local) |
| `qwen.gguf` | Qwen ultra-light (local) |
| `Llama-3.2-1B-Instruct-Q4_K_M.gguf` | `bartowski/Llama-3.2-1B-Instruct-GGUF` |
| `Qwen2.5-1.5B-Instruct-Q4_K_M.gguf` | `bartowski/Qwen2.5-1.5B-Instruct-GGUF` |
| `SmolLM2-1.7B-Instruct-Q4_K_M.gguf` | `bartowski/SmolLM2-1.7B-Instruct-GGUF` |
| `gemma-3-1b-it-Q4_K_M.gguf` | `unsloth/gemma-3-1b-it-GGUF` |

### Uncensored (`uncensored`)
| File | Notes |
| --- | --- |
| `gemma-3-1b-it-abliterated.q4_k_m.gguf` | Gemma 3 1B abliterated |
| `Dolphin3.0-Llama3.2-1B-Q4_K_M.gguf` | `bartowski/Dolphin3.0-Llama3.2-1B-GGUF` |
| `Llama-3.2-1B-Instruct-abliterated.Q4_K_M.gguf` | `mradermacher/Llama-3.2-1B-Instruct-abliterated-GGUF` |
| `Qwen2.5-1.5B-Instruct-abliterated.Q4_K_M.gguf` | `mradermacher/Qwen2.5-1.5B-Instruct-abliterated-GGUF` |
| `SmolLM2-1.7B-Instruct-abliterated.Q4_K_M.gguf` | `mradermacher/SmolLM2-1.7B-Instruct-abliterated-GGUF` |

## Requirements

- Windows 10/11 with PowerShell 5.1+
- `llama.cpp` release containing `llama-server.exe` placed in one of:
  - `runtime-cpu\` (CPU build)
  - `runtime-cuda\`, `runtime-vulkan\`, or `runtime-gpu\` (optional GPU-accelerated builds)

## Usage

```powershell
.\run.bat
```

1. Select a model from the menu.
2. Press **Enter** to use all available CPU threads, or enter a custom count.
3. If a compatible GPU backend is detected, choose whether to enable GPU offloading.

### Environment Variables (optional)

Override startup defaults without interactive prompts:

```powershell
$env:LLM_THREADS = "4"      # Custom CPU thread count
$env:LLM_GPU_LAYERS = "99"  # GPU offload layers (0 = CPU only)
$env:LLM_CTX = "4096"       # Context size (default: 2048)
$env:LLM_PORT = "18080"     # Local server port (default: 18080)
.\run.bat
```

### In-Chat Commands

| Command | Action |
| --- | --- |
| `/mem <fact>` | Save a fact to temporary session memory |
| `/mem` | Show pinned notes, compacted turns, and active window |
| `/clear` | Clear chat history and temporary session memory |
| `/exit` | Stop `llama-server.exe` and delete temporary files |
