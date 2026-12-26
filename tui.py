#!/usr/bin/env python3
"""Responsive fixed-frame Terminal UI for local-llm (powered by Textual)."""

from __future__ import annotations

import argparse
import atexit
import datetime as dt
import gzip
import http.client
import json
import os
import platform
import re
import shutil
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request
import webbrowser
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from rich.markup import escape as rich_escape
from textual import on, work
from textual.app import App, ComposeResult
from textual.binding import Binding
from textual.containers import Horizontal, Vertical, VerticalScroll
from textual.events import Key, Resize
from textual.widgets import Button, ContentSwitcher, DataTable, Input, OptionList, SelectionList, Static
from textual.widgets.option_list import Option
from textual.widgets.selection_list import Selection

import model_benchmark as mb

SCRIPT_DIR = Path(__file__).resolve().parent
BASE_DIR = Path(os.environ.get("LOCAL_LLM_DIR") or SCRIPT_DIR).resolve()
PROFILE_PATH = BASE_DIR / "hardware_profile.json"
BENCH_SCRIPT = BASE_DIR / ("benchmark-hardware.ps1" if os.name == "nt" else "benchmark-hardware.sh")


def _runtime_script_name() -> str:
    return "download-runtime.ps1" if os.name == "nt" else "./download-runtime.sh"


def _server_subprocess_env(exe_path: Path) -> dict[str, str] | None:
    if not sys.platform.startswith("linux"):
        return None
    env = os.environ.copy()
    lib_dir = str(exe_path.parent)
    prev = env.get("LD_LIBRARY_PATH", "")
    env["LD_LIBRARY_PATH"] = f"{lib_dir}:{prev}" if prev else lib_dir
    return env

CURATED_MODELS: list[dict[str, str]] = [
    # Standard (censored / aligned)
    {"file": "lfm3.gguf", "censorship": "censored", "note": "LFM3 (local)"},
    {"file": "qwen.gguf", "censorship": "censored", "note": "Qwen ultra-light (local)"},
    {"file": "Llama-3.2-1B-Instruct-Q4_K_M.gguf", "censorship": "censored", "note": "Llama 3.2 1B"},
    {"file": "Qwen2.5-1.5B-Instruct-Q4_K_M.gguf", "censorship": "censored", "note": "Qwen 2.5 1.5B"},
    {"file": "SmolLM2-1.7B-Instruct-Q4_K_M.gguf", "censorship": "censored", "note": "SmolLM2 1.7B"},
    {"file": "gemma-3-1b-it-Q4_K_M.gguf", "censorship": "censored", "note": "Gemma 3 1B"},
    # Uncensored (abliterated / Dolphin)
    {"file": "gemma-3-1b-it-abliterated.q4_k_m.gguf", "censorship": "uncensored", "note": "Gemma 3 1B abliterated"},
    {"file": "Dolphin3.0-Llama3.2-1B-Q4_K_M.gguf", "censorship": "uncensored", "note": "Dolphin 3.0 1B"},
    {"file": "Llama-3.2-1B-Instruct-abliterated.Q4_K_M.gguf", "censorship": "uncensored", "note": "Llama 3.2 1B abliterated"},
    {"file": "Qwen2.5-1.5B-Instruct-abliterated.Q4_K_M.gguf", "censorship": "uncensored", "note": "Qwen 2.5 1.5B abliterated"},
    {"file": "SmolLM2-1.7B-Instruct-abliterated.Q4_K_M.gguf", "censorship": "uncensored", "note": "SmolLM2 1.7B abliterated"},
]

RX_TEMPO = re.compile(
    r"\b(time|clock|what\s+day|today|current\s+date|date|hora|horas|hor[aá]rio|que\s+dia|hoje|agora)\b",
    re.IGNORECASE,
)
RX_UNCENSORED = re.compile(r"abliterated|uncensored|dolphin|heretic|dark|evil", re.IGNORECASE)
RX_DISCRETE_GPU = re.compile(r"NVIDIA|Radeon\s+RX|Intel.*Arc", re.IGNORECASE)
RX_COMPUTE_DEV = re.compile(r"^\s+(CUDA|ROCm|Vulkan|Metal|MTL|SYCL|OpenCL|HIP|RPC|KOMPUTE)\d*:\s+.+", re.IGNORECASE)


def _env_int(name: str, default: int, min_v: int, max_v: int) -> int:
    raw = os.environ.get(name, "").strip()
    if not raw:
        return default
    try:
        return max(min_v, min(max_v, int(raw)))
    except ValueError:
        return default


def _env_float(name: str, default: float, min_v: float, max_v: float) -> float:
    raw = os.environ.get(name, "").strip().replace(",", ".")
    if not raw:
        return default
    try:
        return max(min_v, min(max_v, float(raw)))
    except ValueError:
        return default


def _format_size(num_bytes: int) -> str:
    if num_bytes >= 1024**3:
        return f"{num_bytes / (1024**3):.2f} GB"
    return f"{num_bytes // (1024**2)} MB"


def _format_duration(seconds: float) -> str:
    if seconds >= 3600:
        h = int(seconds // 3600)
        m = int((seconds % 3600) // 60)
        s = int(seconds % 60)
        return f"{h}h {m:02d}m {s:02d}s"
    if seconds >= 60:
        total = round(seconds)
        return f"{total // 60}m {total % 60:02d}s"
    return f"{seconds:.2f}s"


def _truncate_line(text: str, width: int) -> str:
    if width <= 0:
        return ""
    if len(text) <= width:
        return text
    if width <= 1:
        return text[:width]
    return text[: width - 1] + "…"


def _compact_turn_text(text: str, max_len: int = 60) -> str:
    clean = re.sub(r"\s+", " ", text).strip()
    if len(clean) > max_len:
        return clean[: max_len - 3] + "..."
    return clean


def _is_port_in_use(port: int) -> bool:
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=0.12):
            return True
    except OSError:
        return False


def _query_server_gpu_devices(exe_path: Path) -> list[str]:
    if not exe_path.is_file():
        return []
    kwargs: dict[str, Any] = {
        "capture_output": True,
        "text": True,
        "timeout": 8,
        "errors": "replace",
    }
    env = _server_subprocess_env(exe_path)
    if env is not None:
        kwargs["env"] = env
    if os.name == "nt":
        kwargs["creationflags"] = getattr(subprocess, "CREATE_NO_WINDOW", 0)
    try:
        res = subprocess.run([str(exe_path), "--list-devices"], **kwargs)
    except Exception:
        return []
    output = (res.stdout or "") + "\n" + (res.stderr or "")
    devices: list[str] = []
    in_devices = False
    for line in output.splitlines():
        if "available devices:" in line.lower():
            in_devices = True
            continue
        if not in_devices:
            continue
        if not line.strip():
            continue
        if not line[0].isspace():
            break
        if RX_COMPUTE_DEV.match(line) and "(none)" not in line.lower():
            devices.append(line.strip())
    return devices


def detect_hardware() -> dict[str, Any]:
    logical = max(1, os.cpu_count() or 1)
    physical = max(1, logical // 2) if logical >= 2 else logical
    cpu_name = "Unknown CPU"
    free_ram_gb = 0.0
    total_ram_gb = 0.0
    gpu_name = "None detected"
    gpu_type = "none"

    if os.name == "nt":
        ps_cmd = (
            "$cpu = Get-CimInstance Win32_Processor | Select-Object -First 1 Name,NumberOfCores,NumberOfLogicalProcessors;"
            "$os = Get-CimInstance Win32_OperatingSystem | Select-Object FreePhysicalMemory,TotalVisibleMemorySize;"
            "$gpus = @(Get-CimInstance Win32_VideoController | Where-Object { $_.Name } | ForEach-Object { $_.Name.Trim() });"
            "@{ cpu=$cpu; os=$os; gpus=$gpus } | ConvertTo-Json -Compress -Depth 4"
        )
        try:
            res = subprocess.run(
                ["powershell", "-NoProfile", "-Command", ps_cmd],
                capture_output=True,
                text=True,
                timeout=8,
                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
                errors="replace",
            )
            if res.returncode == 0 and res.stdout.strip():
                data = json.loads(res.stdout.strip())
                cpu = data.get("cpu") or {}
                if cpu.get("Name"):
                    cpu_name = str(cpu["Name"]).strip()
                if cpu.get("NumberOfCores"):
                    physical = max(1, int(cpu["NumberOfCores"]))
                if cpu.get("NumberOfLogicalProcessors"):
                    logical = max(1, int(cpu["NumberOfLogicalProcessors"]))
                os_info = data.get("os") or {}
                if os_info.get("FreePhysicalMemory"):
                    free_ram_gb = round(float(os_info["FreePhysicalMemory"]) / (1024**2), 1)
                if os_info.get("TotalVisibleMemorySize"):
                    total_ram_gb = round(float(os_info["TotalVisibleMemorySize"]) / (1024**2), 1)
                gpus = data.get("gpus") or []
                if isinstance(gpus, str):
                    gpus = [gpus]
                if gpus:
                    discrete = [g for g in gpus if RX_DISCRETE_GPU.search(g)]
                    gpu_name = discrete[0] if discrete else gpus[0]
                    gpu_type = "discrete" if discrete else "integrated"
        except Exception:
            pass
    elif sys.platform == "darwin":
        def _run_out(cmd: list[str], timeout: int = 5) -> str:
            try:
                res = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, errors="replace")
                return res.stdout.strip() if res.returncode == 0 else ""
            except Exception:
                return ""

        brand = _run_out(["sysctl", "-n", "machdep.cpu.brand_string"])
        if brand:
            cpu_name = brand
        p_raw = _run_out(["sysctl", "-n", "hw.physicalcpu"])
        if p_raw.isdigit():
            physical = max(1, int(p_raw))
        l_raw = _run_out(["sysctl", "-n", "hw.logicalcpu"])
        if l_raw.isdigit():
            logical = max(1, int(l_raw))
        mem_raw = _run_out(["sysctl", "-n", "hw.memsize"])
        if mem_raw.isdigit():
            total_ram_gb = round(int(mem_raw) / (1024**3), 1)

        vm_out = _run_out(["vm_stat"])
        if vm_out:
            try:
                ps_match = re.search(r"page size of (\d+) bytes", vm_out)
                page_size = int(ps_match.group(1)) if ps_match else 4096
                free_pages = 0
                for key in ("Pages free", "Pages inactive", "Pages speculative"):
                    m = re.search(rf"{re.escape(key)}:\s+(\d+)\.", vm_out)
                    if m:
                        free_pages += int(m.group(1))
                if free_pages > 0:
                    free_ram_gb = round((free_pages * page_size) / (1024**3), 1)
            except Exception:
                pass

        display_models: list[str] = []
        sp_out = _run_out(["system_profiler", "SPDisplaysDataType", "-json"], timeout=6)
        if sp_out:
            try:
                sp_data = json.loads(sp_out)
                for item in sp_data.get("SPDisplaysDataType") or []:
                    model = str(item.get("sppci_model") or item.get("_name") or "").strip()
                    if model:
                        display_models.append(model)
            except Exception:
                pass

        arch = platform.machine().lower()
        if arch == "arm64":
            gpu_type = "apple_silicon"
            gpu_name = display_models[0] if display_models else f"{cpu_name} Metal"
        elif display_models:
            discrete = [g for g in display_models if RX_DISCRETE_GPU.search(g)]
            gpu_name = discrete[0] if discrete else display_models[0]
            gpu_type = "discrete" if discrete else "integrated"
    elif sys.platform.startswith("linux"):
        def _run_linux(cmd: list[str], timeout: int = 5) -> str:
            try:
                res = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, errors="replace")
                return res.stdout.strip() if res.returncode == 0 else ""
            except Exception:
                return ""

        try:
            cpuinfo = Path("/proc/cpuinfo").read_text(encoding="utf-8", errors="replace")
            for key in ("model name", "Model", "Hardware"):
                m = re.search(rf"^{re.escape(key)}\s*:\s*(.+)$", cpuinfo, re.MULTILINE)
                if m:
                    cpu_name = m.group(1).strip()
                    break
        except Exception:
            pass

        lscpu_out = _run_linux(["lscpu", "-p=CORE,SOCKET"])
        if lscpu_out:
            cores: set[str] = set()
            threads = 0
            for ln in lscpu_out.splitlines():
                if ln.startswith("#") or not ln.strip():
                    continue
                threads += 1
                cores.add(ln.strip())
            if cores:
                physical = max(1, len(cores))
            if threads > 0:
                logical = max(1, threads)
        elif cpu_name == "Unknown CPU":
            lscpu_txt = _run_linux(["lscpu"])
            m = re.search(r"^Model name:\s*(.+)$", lscpu_txt, re.MULTILINE)
            if m:
                cpu_name = m.group(1).strip()

        try:
            meminfo = Path("/proc/meminfo").read_text(encoding="utf-8", errors="replace")
            mt = re.search(r"^MemTotal:\s*(\d+)\s*kB", meminfo, re.MULTILINE)
            ma = re.search(r"^MemAvailable:\s*(\d+)\s*kB", meminfo, re.MULTILINE)
            if mt:
                total_ram_gb = round(int(mt.group(1)) / (1024**2), 1)
            if ma:
                free_ram_gb = round(int(ma.group(1)) / (1024**2), 1)
        except Exception:
            pass

        nv_out = _run_linux(["nvidia-smi", "--query-gpu=name", "--format=csv,noheader"])
        if nv_out:
            nv_lines = [ln.strip() for ln in nv_out.splitlines() if ln.strip()]
            if nv_lines:
                gpu_name = nv_lines[0]
                gpu_type = "discrete"
        else:
            lspci_out = _run_linux(["lspci"])
            if lspci_out:
                gpus = []
                for ln in lspci_out.splitlines():
                    if re.search(r"VGA compatible controller|3D controller|Display controller", ln, re.IGNORECASE):
                        parts = ln.split(":", 2)
                        name = parts[2].strip() if len(parts) >= 3 else ln.strip()
                        if name:
                            gpus.append(name)
                if gpus:
                    discrete = [g for g in gpus if RX_DISCRETE_GPU.search(g)]
                    gpu_name = discrete[0] if discrete else gpus[0]
                    gpu_type = "discrete" if discrete else "integrated"

    return {
        "cpu_name": cpu_name,
        "physical_cores": physical,
        "logical_threads": logical,
        "free_ram_gb": free_ram_gb,
        "total_ram_gb": total_ram_gb,
        "gpu_name": gpu_name,
        "gpu_type": gpu_type,
    }


def detect_runtimes() -> dict[str, Any]:
    exe_name = "llama-server.exe" if os.name == "nt" else "llama-server"
    cpu_exe: Path | None = BASE_DIR / "runtime-cpu" / exe_name
    has_cpu = cpu_exe.is_file()
    gpu_exe: Path | None = None
    gpu_backend: str | None = None
    gpu_devices: list[str] = []

    for folder, backend in (
        ("runtime-metal", "Metal"),
        ("runtime-cuda", "CUDA"),
        ("runtime-vulkan", "Vulkan"),
        ("runtime-gpu", "GPU"),
    ):
        cand = BASE_DIR / folder / exe_name
        if cand.is_file():
            devs = _query_server_gpu_devices(cand)
            if devs:
                gpu_exe = cand
                gpu_backend = backend
                gpu_devices = devs
                break
            if sys.platform == "darwin" and folder == "runtime-metal" and not has_cpu:
                cpu_exe = cand
                has_cpu = True

    if os.name != "nt" and gpu_exe is None and not has_cpu:
        found = shutil.which("llama-server")
        if found:
            brew_path = Path(found)
            devs = _query_server_gpu_devices(brew_path)
            if devs:
                gpu_exe = brew_path
                joined = " ".join(devs).upper()
                if sys.platform == "darwin":
                    gpu_backend = "Metal"
                elif "CUDA" in joined:
                    gpu_backend = "CUDA"
                elif "VULKAN" in joined:
                    gpu_backend = "Vulkan"
                elif "ROCM" in joined:
                    gpu_backend = "ROCm"
                else:
                    gpu_backend = "GPU"
                gpu_devices = devs
            cpu_exe = brew_path
            has_cpu = True

    rt_names: list[str] = []
    if has_cpu:
        rt_names.append("CPU")
    if gpu_exe and gpu_backend:
        rt_names.append(gpu_backend)

    return {
        "cpu_exe": cpu_exe if has_cpu else None,
        "gpu_exe": gpu_exe,
        "gpu_backend": gpu_backend,
        "gpu_devices": gpu_devices,
        "runtimes_txt": " + ".join(rt_names) if rt_names else "none",
    }


def load_models() -> list[dict[str, Any]]:
    return mb.load_catalog(BASE_DIR)


def load_hardware_profile(cpu_name: str) -> dict[str, Any] | None:
    if not PROFILE_PATH.is_file():
        return None
    try:
        prof = json.loads(PROFILE_PATH.read_text(encoding="utf-8"))
        if isinstance(prof, dict) and prof.get("recommended_mode"):
            if cpu_name == "Unknown CPU" or prof.get("cpu") == cpu_name:
                return prof
    except Exception:
        pass
    return None


def resolve_system_prompt() -> tuple[str, str]:
    sys_prompt = BASE_DIR / "system_prompt.md"
    mem_prompt = BASE_DIR / "memoria.md"
    shared_mem = SCRIPT_DIR / "memoria.md"
    if sys_prompt.is_file():
        return sys_prompt.read_text(encoding="utf-8").strip(), "system_prompt.md"
    if mem_prompt.is_file():
        return mem_prompt.read_text(encoding="utf-8").strip(), "memoria.md"
    if shared_mem.is_file():
        return shared_mem.read_text(encoding="utf-8").strip(), "memoria.md"
    return "Respond clearly, objectively, and concisely. Do not output internal reasoning.", "built-in default"


@dataclass
class ComputePlan:
    exe: Path | None
    backend: str
    ngl: int
    label: str
    source: str


MENU_ORDER: tuple[str, ...] = ("model", "compute", "context", "config", "bench", "webapi")
CTX_CHOICES: tuple[tuple[int, str], ...] = (
    (1024, "ultra-low RAM"),
    (2048, "default"),
    (4096, "medium"),
    (8192, "long"),
    (16384, "extended"),
)
TEMP_CHOICES: tuple[tuple[float, str], ...] = (
    (0.2, "Precise"),
    (0.4, "Balanced"),
    (0.6, "Default"),
    (0.8, "Creative"),
    (1.0, "Expressive"),
)


class MenuTrigger(Static):
    """Clickable top-bar dropdown trigger."""

    def __init__(self, label: str, menu_key: str, *, id: str | None = None) -> None:
        super().__init__(label, id=id, markup=True, classes="menu-trigger")
        self.menu_key = menu_key

    def on_click(self, event: Any) -> None:
        event.stop()
        if self.menu_key == "quit":
            self.app.action_quit_app()  # type: ignore[attr-defined]
        else:
            self.app.toggle_dropdown(self.menu_key)  # type: ignore[attr-defined]


class LocalLLMTui(App[None]):
    """Responsive fixed-frame TUI: strictly 2-line header + flexible middle + 2-line footer."""

    TITLE = "local-llm"

    CSS = """
    Screen {
        background: #0d1117;
        color: #e6edf3;
        layers: base overlay;
    }

    #top-header {
        dock: top;
        height: 2;
        width: 100%;
        background: #161b22;
        layer: base;
    }

    #header-line-1 {
        height: 1;
        width: 100%;
        background: #161b22;
        color: #e6edf3;
        padding: 0 1;
        overflow: hidden;
    }

    #header-menubar {
        height: 1;
        width: 100%;
        background: #1f2937;
        overflow: hidden;
    }

    .menu-trigger {
        width: auto;
        height: 1;
        padding: 0 1;
        background: #1f2937;
        color: #93c5fd;
    }

    .menu-trigger:hover {
        background: #334155;
        color: #ffffff;
    }

    .menu-trigger.active {
        background: #2563eb;
        color: #ffffff;
        text-style: bold;
    }

    #menu-quit {
        color: #fca5a5;
    }

    #menu-quit:hover {
        background: #7f1d1d;
        color: #ffffff;
    }

    #menubar-spacer {
        width: 1fr;
        height: 1;
        background: #1f2937;
    }

    #dropdown-overlay {
        layer: overlay;
        position: absolute;
        width: 48;
        height: auto;
        background: #161b22;
        border: round #38bdf8;
        display: none;
    }

    #dropdown-title {
        height: 1;
        width: 100%;
        background: #1e3a5f;
        color: #e2e8f0;
        padding: 0 1;
        text-style: bold;
    }

    #dropdown-list {
        width: 100%;
        height: auto;
        max-height: 16;
        background: #161b22;
        border: none;
        padding: 0;
    }

    #dropdown-list:focus {
        border: none;
    }

    #main-area {
        height: 1fr;
        width: 100%;
        background: #0d1117;
        layer: base;
    }

    #models-view {
        height: 100%;
        width: 100%;
    }

    #models-banner {
        height: 1;
        width: 100%;
        background: #0f172a;
        color: #7dd3fc;
        padding: 0 1;
        overflow: hidden;
    }

    #model-table {
        height: 1fr;
        width: 100%;
        background: #0d1117;
    }

    #model-table > .datatable--cursor {
        background: #1f6feb;
        color: #ffffff;
        text-style: bold;
    }

    #model-table:focus > .datatable--cursor {
        background: #2563eb;
        color: #ffffff;
        text-style: bold;
    }

    #chat-view {
        height: 100%;
        width: 100%;
    }

    #bench-view {
        height: 100%;
        width: 100%;
        background: #0d1117;
    }

    #bench-banner {
        height: 1;
        width: 100%;
        background: #0f172a;
        color: #7dd3fc;
        padding: 0 1;
        overflow: hidden;
    }

    #bench-select {
        height: 1fr;
        min-height: 5;
        width: 100%;
        background: #0d1117;
        border: none;
    }

    #bench-controls {
        height: 3;
        width: 100%;
        background: #161b22;
        padding: 0 1;
        align-vertical: middle;
    }

    #bench-controls Button {
        margin: 0 1 0 0;
        height: 1;
        min-width: 12;
        border: none;
    }

    #bench-log {
        height: 10;
        width: 100%;
        background: #0a0e14;
        padding: 0 1;
        border-top: solid #30363d;
    }

    #chat-scroll {
        height: 100%;
        width: 100%;
        padding: 0 1;
        background: #0d1117;
    }

    .chat-msg {
        width: 100%;
        height: auto;
        margin: 0 0 1 0;
    }

    .chat-sys {
        width: 100%;
        height: auto;
        color: #8b949e;
        margin: 0 0 1 0;
    }

    .chat-meta {
        width: 100%;
        height: auto;
        color: #38bdf8;
        margin: 0 0 1 0;
    }

    .chat-box {
        width: 100%;
        height: auto;
        background: #161b22;
        color: #c9d1d9;
        padding: 0 1;
        margin: 0 0 1 0;
    }

    #bottom-footer {
        dock: bottom;
        height: 2;
        width: 100%;
        background: #0d1117;
        layer: base;
    }

    #prompt-row {
        height: 1;
        width: 100%;
        background: #111827;
    }

    #prompt-prefix {
        width: 3;
        height: 1;
        background: #111827;
        color: #facc15;
    }

    #prompt-input {
        width: 1fr;
        height: 1;
        border: none;
        padding: 0;
        margin: 0;
        background: #111827;
        color: #f3f4f6;
    }

    #prompt-input:focus {
        border: none;
    }

    #status-bar {
        height: 1;
        width: 100%;
        background: #1f2937;
        color: #e5e7eb;
        padding: 0 1;
        overflow: hidden;
    }
    """

    BINDINGS = [
        Binding("f2", "open_menu_model", "Model", show=False),
        Binding("f3", "open_menu_compute", "Compute", show=False),
        Binding("f4", "open_menu_context", "Context", show=False),
        Binding("f5", "open_menu_config", "Config", show=False),
        Binding("f6", "open_menu_bench", "Bench", show=False),
        Binding("f7", "open_menu_webapi", "API", show=False),
        Binding("f8", "show_mem", "Mem", show=False),
        Binding("escape", "close_dropdown", "Close", show=False),
        Binding("ctrl+l", "clear_chat", "Clear", show=False),
        Binding("ctrl+q", "quit_app", "Quit", show=False),
    ]

    def __init__(
        self,
        initial_interface: str = "terminal",
        auto_model: str | None = None,
        run_bench_first: bool = False,
    ) -> None:
        super().__init__()
        self.hw = detect_hardware()
        self.runtimes = detect_runtimes()
        self.gpu_vram_gb = mb.parse_gpu_vram_gb(self.runtimes["gpu_devices"])
        self.models = load_models()
        self.hw_profile = load_hardware_profile(self.hw["cpu_name"])
        self.base_prompt, self.prompt_source = resolve_system_prompt()

        self.explicit_port = bool(os.environ.get("LLM_PORT", "").strip())
        self.base_port = _env_int("LLM_PORT", 18080, 1024, 65535)
        self.ctx_size = _env_int("LLM_CTX", 2048, 512, 131072)
        self.ctx_trim_pct = 0.80
        self.max_window_turns = 6
        self.max_summary_items = 8
        self.temperature = _env_float("LLM_TEMP", 0.6, 0.0, 2.0)
        self.server_host = os.environ.get("LLM_HOST", "127.0.0.1").strip() or "127.0.0.1"
        self.display_host = "127.0.0.1" if self.server_host == "0.0.0.0" else self.server_host
        self.api_key = os.environ.get("LLM_API_KEY", "").strip() or None
        self.slots = _env_int("LLM_SLOTS", 1, 1, 8)
        self.disable_ui = os.environ.get("LLM_NO_UI", "") == "1"
        self.explicit_ngl = bool(os.environ.get("LLM_GPU_LAYERS", "").strip())
        self.env_ngl = _env_int("LLM_GPU_LAYERS", 0, 0, 999)

        env_mode = os.environ.get("LLM_MODE", "").strip().lower()
        self.compute_mode = env_mode if env_mode in ("auto", "cpu", "hybrid", "gpu") else "auto"
        env_iface = os.environ.get("LLM_INTERFACE", "").strip().lower()
        if initial_interface == "server" or env_iface in ("server", "api", "web"):
            self.interface_mode = "server"
        else:
            self.interface_mode = "terminal"

        self.auto_model = auto_model
        self.run_bench_first = run_bench_first

        # Auto CPU threads (override with LLM_THREADS / LLM_THREADS_BATCH)
        self.threads_gen = self.hw["physical_cores"]
        self.threads_batch = self.hw["logical_threads"]
        self._apply_auto_threads()

        # Server & session state
        self.proc: subprocess.Popen[bytes] | None = None
        self.active_port: int | None = None
        self.active_url: str | None = None
        self.active_model: dict[str, Any] | None = None
        self.active_plan: ComputePlan | None = None
        self.out_log_path: Path | None = None
        self.err_log_path: Path | None = None
        self.mem_temp_path: Path | None = None

        self.messages: list[dict[str, str]] = []
        self.full_history: list[dict[str, str]] = []
        self.pinned_notes: list[str] = []
        self.older_summary: list[str] = []
        self.session_start: dt.datetime | None = None

        self.total_turns = 0
        self.total_new_prompt = 0
        self.total_gen_tokens = 0
        self.total_gen_time_s = 0.0
        self.last_prompt_tokens = 0
        self.last_cache_n = 0
        self.last_prompt_n = 0
        self.last_reply_tokens = 0
        self.last_ctx = 0
        self.last_prompt_tps = 0.0
        self.last_gen_tps = 0.0
        self.last_ttft_s: float | None = None
        self.status_state = "Idle"
        self.busy = False
        self.gen_started_at: float | None = None
        self._streaming_widget: Static | None = None
        self._model_row_map: dict[str, dict[str, Any]] = {}
        self._input_history: list[str] = []
        self._history_idx: int = 0
        self._open_menu: str | None = None
        self._preserve_notes_on_restart: bool = False

        atexit.register(self._stop_server_sync)

    def _apply_auto_threads(self) -> None:
        max_t = self.hw["logical_threads"]
        if os.environ.get("LLM_THREADS", "").strip():
            self.threads_gen = _env_int("LLM_THREADS", self.hw["physical_cores"], 1, max_t)
            if os.environ.get("LLM_THREADS_BATCH", "").strip():
                self.threads_batch = _env_int("LLM_THREADS_BATCH", max_t, 1, max_t)
            else:
                self.threads_batch = self.threads_gen
            return
        if (
            self.hw_profile
            and self.hw_profile.get("recommended_threads_gen")
            and self.hw_profile.get("recommended_threads_batch")
        ):
            self.threads_gen = max(1, min(max_t, int(self.hw_profile["recommended_threads_gen"])))
            self.threads_batch = max(1, min(max_t, int(self.hw_profile["recommended_threads_batch"])))
        else:
            self.threads_gen = self.hw["physical_cores"]
            self.threads_batch = max_t

    def _profile_hybrid_ngl(self) -> int:
        if self.hw_profile and isinstance(self.hw_profile.get("results"), list):
            for r in self.hw_profile["results"]:
                if r.get("mode_key") == "hybrid" and r.get("status") == "OK" and int(r.get("ngl", 0)) > 0:
                    return int(r["ngl"])
        return 14

    def resolve_compute_plan(self, mode: str | None = None) -> ComputePlan:
        req = mode or self.compute_mode
        cpu_fallback = self.runtimes["cpu_exe"] or self.runtimes["gpu_exe"]
        gpu_exe = self.runtimes["gpu_exe"]
        gpu_be = self.runtimes["gpu_backend"] or "GPU"

        if self.explicit_ngl:
            if self.env_ngl > 0 and gpu_exe:
                return ComputePlan(gpu_exe, gpu_be, self.env_ngl, f"{gpu_be} ngl={self.env_ngl}", "LLM_GPU_LAYERS")
            return ComputePlan(cpu_fallback, "CPU", 0, "CPU", "LLM_GPU_LAYERS")

        if req == "cpu":
            return ComputePlan(cpu_fallback, "CPU", 0, "CPU", "manual")
        if req == "hybrid":
            if gpu_exe:
                h_ngl = self._profile_hybrid_ngl()
                return ComputePlan(gpu_exe, gpu_be, h_ngl, f"Hybrid {gpu_be} ngl={h_ngl}", "manual")
            return ComputePlan(cpu_fallback, "CPU", 0, "CPU (no GPU)", "fallback")
        if req == "gpu":
            if gpu_exe:
                return ComputePlan(gpu_exe, gpu_be, 99, f"GPU {gpu_be} ngl=99", "manual")
            return ComputePlan(cpu_fallback, "CPU", 0, "CPU (no GPU)", "fallback")

        # auto
        if self.hw_profile:
            pm = str(self.hw_profile.get("recommended_mode", "cpu"))
            pn = int(self.hw_profile.get("recommended_ngl", 0) or 0)
            if pm == "gpu" and gpu_exe:
                return ComputePlan(gpu_exe, gpu_be, pn or 99, f"GPU {gpu_be}", "benchmarked")
            if pm == "hybrid" and gpu_exe:
                h_ngl = pn or self._profile_hybrid_ngl()
                return ComputePlan(gpu_exe, gpu_be, h_ngl, f"Hybrid {gpu_be} ngl={h_ngl}", "benchmarked")
            if pm == "cpu":
                return ComputePlan(cpu_fallback, "CPU", 0, "CPU", "benchmarked")

        if self.hw["gpu_type"] == "apple_silicon" and gpu_exe:
            return ComputePlan(gpu_exe, gpu_be, 99, f"GPU {gpu_be}", "auto-Metal")
        if self.hw["gpu_type"] == "discrete" and gpu_exe:
            return ComputePlan(gpu_exe, gpu_be, 99, f"GPU {gpu_be}", "auto-dGPU")
        src = "auto-iGPU" if self.hw["gpu_type"] == "integrated" else "auto-CPU"
        return ComputePlan(cpu_fallback, "CPU", 0, "CPU", src)

    def compose(self) -> ComposeResult:
        with Vertical(id="top-header"):
            yield Static("", id="header-line-1", markup=True)
            with Horizontal(id="header-menubar"):
                yield MenuTrigger("", "model", id="menu-model")
                yield MenuTrigger("", "compute", id="menu-compute")
                yield MenuTrigger("", "context", id="menu-context")
                yield MenuTrigger("", "config", id="menu-config")
                yield MenuTrigger("", "bench", id="menu-bench")
                yield MenuTrigger("", "webapi", id="menu-webapi")
                yield Static("", id="menubar-spacer")
                yield MenuTrigger("", "quit", id="menu-quit")

        with ContentSwitcher(initial="models-view", id="main-area"):
            with Vertical(id="models-view"):
                yield Static("", id="models-banner", markup=True)
                yield DataTable(id="model-table", cursor_type="row", zebra_stripes=True)
            with Vertical(id="chat-view"):
                yield VerticalScroll(id="chat-scroll")
            with Vertical(id="bench-view"):
                yield Static("", id="bench-banner", markup=True)
                yield SelectionList(id="bench-select")
                with Horizontal(id="bench-controls"):
                    yield Button("Run 5-Prompt Benchmark", id="btn-bench-run", variant="success")
                    yield Button("Select Installed", id="btn-bench-installed", variant="primary")
                    yield Button("Clear", id="btn-bench-clear")
                    yield Button("Back to Chat", id="btn-bench-back")
                yield VerticalScroll(id="bench-log")

        with Vertical(id="dropdown-overlay"):
            yield Static("", id="dropdown-title", markup=True)
            yield OptionList(id="dropdown-list")

        with Vertical(id="bottom-footer"):
            with Horizontal(id="prompt-row"):
                yield Static(" > ", id="prompt-prefix")
                yield Input(placeholder="↑/↓ + Enter to pick model, type # (1-22), or /help...", id="prompt-input")
            yield Static("", id="status-bar", markup=True)

    def on_mount(self) -> None:
        self._populate_model_table()
        self._refresh_chrome()
        self.set_interval(0.5, self._on_tick)
        self.query_one("#model-table", DataTable).focus()

        if self.run_bench_first:
            self.action_run_benchmark()
        elif self.auto_model:
            self._launch_model_by_query(self.auto_model)

    def on_unmount(self) -> None:
        self._stop_server_sync()

    def on_resize(self, _event: Resize) -> None:
        self._refresh_chrome()
        if self._open_menu:
            self._position_dropdown(self._open_menu)

    def _on_tick(self) -> None:
        if self.busy and self.gen_started_at is not None:
            self._refresh_status_bar()

    def _populate_model_table(self) -> None:
        table = self.query_one("#model-table", DataTable)
        table.clear(columns=True)
        table.add_columns("#", "Model", "Tier", "Size", "Tag", "Status", "Note")
        self._model_row_map.clear()
        for idx, m in enumerate(self.models, start=1):
            key = str(idx)
            compat, _reason = mb.check_model_compatibility(m, self.hw, self.gpu_vram_gb)
            tier_txt = m.get("tier", "4GB")
            size_txt = (
                _format_size(m["size_bytes"])
                if m["exists"]
                else f"~{m.get('approx_mb', 0)} MB"
            )
            tag_txt = (
                f"[magenta]{m['censorship']}[/magenta]"
                if m["censorship"] == "uncensored"
                else f"[green]{m['censorship']}[/green]"
            )
            if self.active_model and self.active_model["file"] == m["file"]:
                status_txt = "[bold yellow]active[/bold yellow]"
            elif not compat:
                status_txt = f"[dim red]incompat ({tier_txt})[/dim red]"
            elif m["exists"]:
                status_txt = "[green]ready[/green]"
            else:
                status_txt = "[cyan]download[/cyan]"
            table.add_row(str(idx), m["file"], tier_txt, size_txt, tag_txt, status_txt, m.get("note", ""), key=key)
            self._model_row_map[key] = m
        if table.row_count > 0:
            table.move_cursor(row=0, column=0)

    def _populate_bench_list(self) -> None:
        sel = self.query_one("#bench-select", SelectionList)
        sel.clear_options()
        for m in self.models:
            compat, reason = mb.check_model_compatibility(m, self.hw, self.gpu_vram_gb)
            tier = m.get("tier", "4GB")
            sz = _format_size(m["size_bytes"]) if m["exists"] else f"~{m.get('approx_mb', 0)} MB"
            if not compat:
                label = f"[{tier}] {m['file']} ({sz}) — INCOMPATIBLE: {reason}"
                sel.add_option(Selection(label, m["file"], initial_state=False, id=m["file"], disabled=True))
            elif m["exists"]:
                label = f"[{tier}] {m['file']} ({sz}, {m['censorship']}) [installed]"
                sel.add_option(Selection(label, m["file"], initial_state=False, id=m["file"]))
            else:
                label = f"[{tier}] {m['file']} ({sz}, {m['censorship']}) [auto-download]"
                sel.add_option(Selection(label, m["file"], initial_state=False, id=m["file"]))

        b_banner = (
            "5-Prompt Benchmark (Programação, Redação, Raciocínio, JSON, Técnica) → ChatGPT-ready .txt  "
            "│  Space: select  │  Missing compatible models auto-download"
        )
        self.query_one("#bench-banner", Static).update(rich_escape(_truncate_line(b_banner, max(30, (self.size.width or 100) - 2))))

    def _refresh_chrome(self) -> None:
        width = max(40, self.size.width or 100)
        inner_w = max(20, width - 2)
        plan = self.resolve_compute_plan()

        # Header Line 1 (strictly 1 line, responsive)
        mode_short = f"{self.compute_mode.capitalize()}→{plan.label} ({self.threads_gen}/{self.threads_batch})"
        if self.active_model:
            mdl_name = self.active_model["file"]
            tag = self.active_model["censorship"]
            tag_color = "magenta" if tag == "uncensored" else "green"
            ctx_part = f" │ Ctx {self.ctx_size}"
            url_part = f" │ {self.active_url}" if self.active_url else ""
            raw_len = len(f"local-llm │ {mdl_name} [{tag}] │ {mode_short}{ctx_part}{url_part}")
            if raw_len > inner_w and len(mdl_name) > 20:
                mdl_name = mdl_name[:17] + "…"
            line1_plain = _truncate_line(f"local-llm │ {mdl_name} [{tag}] │ {mode_short}{ctx_part}{url_part}", inner_w)
            if url_part and self.active_url and self.active_url in line1_plain:
                h1 = (
                    f"[bold cyan]local-llm[/bold cyan] │ [bold white]{rich_escape(mdl_name)}[/bold white] "
                    f"[{tag_color}]{rich_escape(f'[{tag}]')}[/{tag_color}] │ [yellow]{rich_escape(mode_short)}[/yellow]"
                    f" │ [cyan]Ctx {self.ctx_size}[/cyan]"
                    f" │ [green]{rich_escape(self.active_url)}[/green]"
                )
            else:
                h1 = f"[bold cyan]local-llm[/bold cyan] │ [white]{rich_escape(_truncate_line(f'{mdl_name} [{tag}] │ {mode_short}{ctx_part}', max(10, inner_w - 12)))}[/white]"
        else:
            installed = sum(1 for m in self.models if m["exists"])
            tail = f"Select a model ({installed}/{len(self.models)}) │ {mode_short} │ Ctx {self.ctx_size}"
            h1 = f"[bold cyan]local-llm[/bold cyan] │ {rich_escape(_truncate_line(tail, max(10, inner_w - 12)))}"

        self.query_one("#header-line-1", Static).update(h1)

        # Header Line 2 (strictly 1 line clickable dropdown menu bar)
        if width >= 108:
            labels = {
                "model": "▾ Model [bold cyan]\\[F2][/bold cyan]",
                "compute": "▾ Compute [bold cyan]\\[F3][/bold cyan]",
                "context": "▾ Context [bold cyan]\\[F4][/bold cyan]",
                "config": "▾ Config [bold cyan]\\[F5][/bold cyan]",
                "bench": "▾ Bench [bold cyan]\\[F6][/bold cyan]",
                "webapi": "▾ API [bold cyan]\\[F7][/bold cyan]",
                "quit": "[bold red]\\[Ctrl+Q][/bold red] Quit",
            }
        else:
            labels = {
                "model": "▾Model",
                "compute": "▾Mode",
                "context": "▾Ctx",
                "config": "▾Cfg",
                "bench": "▾Bench",
                "webapi": "▾API",
                "quit": "\\[^Q]",
            }
        for key, lbl in labels.items():
            widget = self.query_one(f"#menu-{key}", MenuTrigger)
            widget.update(lbl)
            widget.set_class(self._open_menu == key, "active")

        # Models banner (1 line, compact GPU label so everything fits cleanly)
        gpu_short = re.sub(r"\(R\)|\(TM\)", "", self.hw["gpu_name"]).replace(" Graphics", "").strip()
        banner_raw = (
            f"CPU {self.hw['physical_cores']}C/{self.hw['logical_threads']}T ({self.threads_gen}/{self.threads_batch}) │ "
            f"RAM {self.hw['free_ram_gb']:.1f}/{self.hw['total_ram_gb']:.1f}G │ "
            f"GPU {gpu_short} ({self.hw['gpu_type']}) │ "
            f"RT: {self.runtimes['runtimes_txt']}"
        )
        if self.hw_profile and self.hw_profile.get("recommended_gen_tps") is not None:
            pwr = self.hw_profile.get("power_source", "")
            banner_raw += f" │ Best({pwr}): {self.hw_profile.get('recommended_mode', 'cpu').upper()} {float(self.hw_profile['recommended_gen_tps']):.1f} t/s"
        self.query_one("#models-banner", Static).update(rich_escape(_truncate_line(banner_raw, inner_w)))

        # Status bar (Footer Line 2)
        self._refresh_status_bar()

    def _refresh_status_bar(self) -> None:
        width = max(40, self.size.width or 100)
        inner_w = max(20, width - 2)
        pct = (self.last_ctx / self.ctx_size * 100.0) if self.ctx_size > 0 else 0.0
        bar_len = 8 if inner_w >= 96 else 5
        filled = max(0, min(bar_len, int(round((pct / 100.0) * bar_len))))
        bar = "█" * filled + "░" * (bar_len - filled)

        if self.busy and self.gen_started_at is not None:
            elapsed = time.monotonic() - self.gen_started_at
            state_markup = f"[bold yellow]● {rich_escape(self.status_state)} {elapsed:.1f}s[/bold yellow]"
            state_plain = f"● {self.status_state} {elapsed:.1f}s"
        elif self.status_state == "Server mode":
            state_markup = "[bold green]● Server API[/bold green]"
            state_plain = "● Server API"
        elif self.status_state.startswith("Error"):
            state_markup = f"[bold red]{rich_escape(self.status_state)}[/bold red]"
            state_plain = self.status_state
        else:
            state_markup = f"[green]● {rich_escape(self.status_state)}[/green]"
            state_plain = f"● {self.status_state}"

        spd_txt = f"{self.last_gen_tps:.1f} t/s" if self.last_gen_tps > 0 else "n/a"
        ttft_txt = f"TTFT {self.last_ttft_s:.2f}s" if self.last_ttft_s is not None else "TTFT -"
        tok_txt = f"Tok {self.last_prompt_tokens}(c:{self.last_cache_n})+{self.last_reply_tokens}"

        if inner_w >= 112:
            bar_markup = (
                f"Ctx [{bar}] {self.last_ctx}/{self.ctx_size} ({pct:.1f}%) │ "
                f"{tok_txt} │ {spd_txt} │ {ttft_txt} │ "
                f"T={self.temperature:.2f} │ Mem:{len(self.pinned_notes)} │ {state_markup}"
            )
        elif inner_w >= 86:
            bar_markup = (
                f"Ctx [{bar}] {self.last_ctx}/{self.ctx_size} ({pct:.0f}%) │ "
                f"{spd_txt} │ {ttft_txt} │ T={self.temperature:.1f} │ {state_markup}"
            )
        else:
            plain = f"Ctx {self.last_ctx}/{self.ctx_size} ({pct:.0f}%) │ {spd_txt} │ {state_plain}"
            bar_markup = rich_escape(_truncate_line(plain, inner_w))

        self.query_one("#status-bar", Static).update(bar_markup)

    def _append_widget(self, markup: str, css_class: str = "chat-msg") -> Static:
        scroll = self.query_one("#chat-scroll", VerticalScroll)
        w = Static(markup, markup=True, classes=css_class)
        scroll.mount(w)
        scroll.scroll_end(animate=False)
        return w

    def _show_endpoints_box(self) -> None:
        if not self.active_url:
            return
        ui_line = (
            f"[cyan]Web UI :[/cyan] [bold green]{self.active_url}[/bold green] [dim](F4 or /web to open)[/dim]"
            if not self.disable_ui
            else "[cyan]Web UI :[/cyan] [dim](disabled via LLM_NO_UI=1)[/dim]"
        )
        auth_line = "\n[cyan]Auth   :[/cyan] [yellow]Authorization: Bearer <LLM_API_KEY>[/yellow]" if self.api_key else ""
        text = (
            f"{ui_line}\n"
            f"[cyan]API    :[/cyan] [white]{self.active_url}/v1/chat/completions[/white] [dim](OpenAI-compatible)[/dim]\n"
            f"[cyan]Base   :[/cyan] {self.active_url}/v1  │  Models: /v1/models  │  Health: /health{auth_line}"
        )
        self._append_widget(text, "chat-box")

    def _build_sys_msg(self) -> str:
        today = dt.datetime.now().strftime("%A, %Y-%m-%d")
        out = f"{self.base_prompt}\nToday's date: {today}."
        if self.pinned_notes:
            out += "\n\n# Temporary session memory"
            for n in self.pinned_notes:
                out += f"\n- {n}"
        return out

    def _save_mem_temp(self) -> None:
        if not self.mem_temp_path:
            return
        lines = [f"# Temporary session memory (started {dt.datetime.now().strftime('%Y-%m-%d %H:%M:%S')})"]
        if self.pinned_notes:
            lines.append("")
            lines.append("## Pinned notes (/mem)")
            for n in self.pinned_notes:
                lines.append(f"- {n}")
        if self.older_summary:
            lines.append("")
            lines.append("## Compacted earlier turns")
            for r in self.older_summary:
                lines.append(f"- {r}")
        try:
            self.mem_temp_path.write_text("\n".join(lines) + "\n", encoding="utf-8")
        except OSError:
            pass

    def _pick_free_port(self) -> int:
        if self.explicit_port:
            if _is_port_in_use(self.base_port):
                raise RuntimeError(f"Port {self.base_port} (LLM_PORT) is already in use.")
            return self.base_port
        for p in range(self.base_port, self.base_port + 20):
            if not _is_port_in_use(p):
                return p
        raise RuntimeError(f"No free port found in range {self.base_port}-{self.base_port + 19}.")

    def _stop_server_sync(self) -> None:
        if self.proc is not None:
            try:
                if self.proc.poll() is None:
                    self.proc.terminate()
                    try:
                        self.proc.wait(timeout=2.5)
                    except subprocess.TimeoutExpired:
                        self.proc.kill()
                        self.proc.wait(timeout=2.0)
            except Exception:
                pass
            self.proc = None

        for p in (self.out_log_path, self.err_log_path, self.mem_temp_path):
            if p and p.exists():
                try:
                    p.unlink()
                except OSError:
                    pass
        self.out_log_path = None
        self.err_log_path = None
        self.mem_temp_path = None
        self.active_port = None
        self.active_url = None
        self.active_model = None
        self.active_plan = None

    def _launch_model_by_query(self, query: str) -> None:
        q = query.strip()
        if q.isdigit():
            idx = int(q)
            if 1 <= idx <= len(self.models):
                self._start_model(self.models[idx - 1])
                return
        for m in self.models:
            if m["file"].lower() == q.lower() or q.lower() in m["file"].lower():
                self._start_model(m)
                return
        self.notify(f"Model not found: {q}", severity="error")

    def _start_model(self, model: dict[str, Any], preserve_notes: bool = False) -> None:
        if self.busy:
            self.notify("Wait for the current operation to finish.", severity="warning")
            return
        compat, reason = mb.check_model_compatibility(model, self.hw, self.gpu_vram_gb)
        if not compat:
            self.notify(f"Incompatible with this PC: {model['file']} ({reason})", severity="warning")
            return
        if not model["exists"]:
            if model.get("url"):
                self._download_and_start_model(model, preserve_notes=preserve_notes)
            else:
                self.notify(f"Model not installed: {model['file']}", severity="error")
            return
        plan = self.resolve_compute_plan()
        if not plan.exe or not plan.exe.is_file():
            exe_label = "llama-server" if os.name != "nt" else "llama-server.exe"
            self.notify(f"No {exe_label} runtime found. Run {_runtime_script_name()}.", severity="error")
            return

        self._preserve_notes_on_restart = preserve_notes
        self.busy = True
        self.status_state = "Loading"
        self.gen_started_at = time.monotonic()
        self.query_one("#main-area", ContentSwitcher).current = "chat-view"
        scroll = self.query_one("#chat-scroll", VerticalScroll)
        scroll.remove_children()
        self._append_widget(
            f"[cyan]Starting[/cyan] [bold white]{rich_escape(model['file'])}[/bold white] "
            f"({rich_escape(plan.label)}, auto {self.threads_gen}/{self.threads_batch} threads, ctx {self.ctx_size})…",
            "chat-sys",
        )
        self._refresh_chrome()
        self._start_model_worker(model, plan)

    @work(thread=True)
    def _download_and_start_model(self, model: dict[str, Any], preserve_notes: bool = False) -> None:
        self.busy = True
        self.status_state = "Downloading"
        self.gen_started_at = time.monotonic()
        self.call_from_thread(self._refresh_status_bar)
        self.call_from_thread(
            self._append_widget,
            f"[cyan]Downloading[/cyan] [white]{rich_escape(model['file'])}[/white] (~{model.get('approx_mb', 0)} MB) from Hugging Face…",
            "chat-sys",
        )
        try:
            dest = mb.download_model_file(
                model,
                BASE_DIR,
                progress_cb=lambda m: self.call_from_thread(self._append_widget, f"[dim]{rich_escape(m)}[/dim]", "chat-sys"),
            )
            model["path"] = dest
            model["exists"] = True
            model["size_bytes"] = dest.stat().st_size
            self.busy = False
            self.gen_started_at = None
            self.call_from_thread(self._populate_model_table)
            self.call_from_thread(self._start_model, model, preserve_notes)
        except Exception as exc:
            self.busy = False
            self.gen_started_at = None
            self.status_state = "Error"
            self.call_from_thread(self._append_widget, f"[bold red]Download failed:[/bold red] {rich_escape(str(exc))}", "chat-msg")
            self.call_from_thread(self._refresh_chrome)

    @work(thread=True)
    def _start_model_worker(self, model: dict[str, Any], plan: ComputePlan) -> None:
        self._stop_server_sync()
        try:
            port = self._pick_free_port()
        except RuntimeError as exc:
            self.call_from_thread(self._on_start_failed, str(exc))
            return

        out_log = BASE_DIR / f"server_out_{port}.tmp"
        err_log = BASE_DIR / f"server_err_{port}.tmp"
        mem_tmp = BASE_DIR / f"memoria_sessao_{port}.tmp"
        for p in (out_log, err_log, mem_tmp):
            try:
                p.unlink()
            except OSError:
                pass

        ui_flag = "--no-ui" if self.disable_ui else "--ui"
        cmd = [
            str(plan.exe),
            "-m", str(model["path"]),
            "-c", str(self.ctx_size),
            "-t", str(self.threads_gen),
            "-tb", str(self.threads_batch),
            "-ngl", str(plan.ngl),
            "-np", str(self.slots),
            ui_flag,
            "--no-warmup",
            "--reasoning", "off",
            "--no-reasoning-preserve",
            "--host", self.server_host,
            "--port", str(port),
        ]
        if self.api_key:
            cmd.extend(["--api-key", self.api_key])

        load_t0 = time.monotonic()
        try:
            out_f = open(out_log, "wb")
            err_f = open(err_log, "wb")
            kwargs: dict[str, Any] = {"stdout": out_f, "stderr": err_f}
            env = _server_subprocess_env(plan.exe)
            if env is not None:
                kwargs["env"] = env
            if os.name == "nt":
                kwargs["creationflags"] = getattr(subprocess, "CREATE_NO_WINDOW", 0)
            proc = subprocess.Popen(cmd, **kwargs)
            out_f.close()
            err_f.close()
        except Exception as exc:
            self.call_from_thread(self._on_start_failed, f"Failed to launch llama-server: {exc}")
            return

        self.proc = proc
        self.active_port = port
        self.active_url = f"http://{self.display_host}:{port}"
        self.out_log_path = out_log
        self.err_log_path = err_log
        self.mem_temp_path = mem_tmp

        ready = False
        headers = {"Authorization": f"Bearer {self.api_key}"} if self.api_key else {}
        for _ in range(240):
            if proc.poll() is not None:
                break
            try:
                req = urllib.request.Request(f"{self.active_url}/health", headers=headers)
                with urllib.request.urlopen(req, timeout=1.0) as resp:
                    if b'"ok"' in resp.read():
                        ready = True
                        break
            except Exception:
                pass
            time.sleep(0.15)

        if not ready:
            tail = ""
            if err_log.is_file():
                try:
                    lines = err_log.read_text(encoding="utf-8", errors="replace").splitlines()
                    tail = "\n".join(lines[-10:])
                except OSError:
                    pass
            self._stop_server_sync()
            self.call_from_thread(self._on_start_failed, f"llama-server failed to start.\n{tail}")
            return

        load_s = time.monotonic() - load_t0
        self.call_from_thread(self._on_start_ready, model, plan, load_s)

    def _on_start_failed(self, msg: str) -> None:
        self.busy = False
        self.gen_started_at = None
        self.status_state = "Error"
        self._append_widget(f"[bold red]Error:[/bold red] {rich_escape(msg)}", "chat-msg")
        self._refresh_chrome()

    def _on_start_ready(self, model: dict[str, Any], plan: ComputePlan, load_s: float) -> None:
        keep_notes = list(self.pinned_notes) if self._preserve_notes_on_restart else []
        self._preserve_notes_on_restart = False
        self.active_model = model
        self.active_plan = plan
        self.session_start = dt.datetime.now()
        self.pinned_notes = keep_notes
        self.older_summary.clear()
        self.full_history.clear()
        self.messages = [{"role": "system", "content": self._build_sys_msg()}]
        self.total_turns = 0
        self.total_new_prompt = 0
        self.total_gen_tokens = 0
        self.total_gen_time_s = 0.0
        self.last_prompt_tokens = 0
        self.last_cache_n = 0
        self.last_prompt_n = 0
        self.last_reply_tokens = 0
        self.last_ctx = 0
        self.last_prompt_tps = 0.0
        self.last_gen_tps = 0.0
        self.last_ttft_s = None
        self._save_mem_temp()

        self.busy = False
        self.gen_started_at = None
        self.status_state = "Server mode" if self.interface_mode == "server" else "Idle"
        self._populate_model_table()

        self._append_widget(
            f"[bold green]Ready[/bold green] in [cyan]{load_s:.2f}s[/cyan] │ "
            f"Mode: [yellow]{rich_escape(plan.label)}[/yellow] ({rich_escape(plan.source)}) │ "
            f"Prompt: {rich_escape(self.prompt_source)} │ Temp: {self.temperature:.2f}",
            "chat-sys",
        )
        self._show_endpoints_box()
        if self.interface_mode == "server":
            self._append_widget(
                "[yellow]Server mode active.[/yellow] Press [cyan]F4[/cyan] to open browser, "
                "[cyan]F5[/cyan] to test API, [cyan]F8[/cyan] to switch to terminal chat, or type any message below.",
                "chat-sys",
            )
        else:
            self._append_widget(
                "[dim]Type a message, or use /help, /web, /api, /mem <fact>, /temp, /stats, /save, /models.[/dim]",
                "chat-sys",
            )
        self._refresh_chrome()
        self.query_one("#prompt-input", Input).focus()

    def _launch_highlighted_model(self) -> None:
        table = self.query_one("#model-table", DataTable)
        if table.row_count <= 0:
            return
        row_idx = max(0, min(table.row_count - 1, int(table.cursor_row)))
        model = self._model_row_map.get(str(row_idx + 1))
        if model:
            self._start_model(model)

    @on(DataTable.RowSelected, "#model-table")
    def _on_model_row_selected(self, event: DataTable.RowSelected) -> None:
        key = str(event.row_key.value)
        model = self._model_row_map.get(key)
        if model:
            self._start_model(model)

    @on(Input.Submitted, "#prompt-input")
    def _on_prompt_submitted(self, event: Input.Submitted) -> None:
        text = event.value.strip()
        event.input.value = ""
        if not text:
            if self.query_one("#main-area", ContentSwitcher).current == "models-view":
                self._launch_highlighted_model()
            return
        self._input_history.append(text)
        self._history_idx = len(self._input_history)

        # Commands work from both Models and Chat views
        if text.startswith("/"):
            self._handle_command(text)
            return

        # Typing a model number when in Models view or when no server is running
        if not self.active_model or self.query_one("#main-area", ContentSwitcher).current == "models-view":
            if text.isdigit():
                self._launch_model_by_query(text)
                return
            if not self.active_model:
                self.notify("Pick a model first (Enter on table or type 1-11).", severity="warning")
                return

        if self.busy:
            self.notify("Generating response… please wait.", severity="warning")
            return

        self.query_one("#main-area", ContentSwitcher).current = "chat-view"
        self._send_chat_message(text)

    @on(Key)
    def _handle_history_keys(self, event: Key) -> None:
        # Left/Right cycle across open top-bar dropdown menus
        if self._open_menu:
            if event.key == "escape":
                self.action_close_dropdown()
                event.prevent_default()
                event.stop()
                return
            if event.key in ("left", "right"):
                idx = MENU_ORDER.index(self._open_menu)
                step = -1 if event.key == "left" else 1
                next_key = MENU_ORDER[(idx + step) % len(MENU_ORDER)]
                self.open_dropdown(next_key)
                event.prevent_default()
                event.stop()
                return
            return

        inp = self.query_one("#prompt-input", Input)
        current_view = self.query_one("#main-area", ContentSwitcher).current

        # In Models view, let arrows/paging always move the model table and
        # let digits or '/' jump right into the prompt input for quick selection.
        if current_view == "models-view":
            table = self.query_one("#model-table", DataTable)
            if self.focused is table:
                ch = event.character or ""
                if len(ch) == 1 and (ch.isdigit() or ch == "/"):
                    inp.focus()
                    inp.value = ch
                    inp.cursor_position = 1
                    event.prevent_default()
                    event.stop()
                    return
            elif self.focused is inp and inp.value == "":
                nav_map = {
                    "down": table.action_cursor_down,
                    "up": table.action_cursor_up,
                    "pagedown": table.action_page_down,
                    "pageup": table.action_page_up,
                    "home": table.action_scroll_top,
                    "end": table.action_scroll_bottom,
                }
                nav_fn = nav_map.get(event.key)
                if nav_fn is not None:
                    nav_fn()
                    event.prevent_default()
                    event.stop()
                    return

        if self.focused is not inp or not self._input_history:
            return
        if event.key == "up":
            self._history_idx = max(0, self._history_idx - 1)
            inp.value = self._input_history[self._history_idx]
            inp.cursor_position = len(inp.value)
            event.prevent_default()
        elif event.key == "down":
            self._history_idx = min(len(self._input_history), self._history_idx + 1)
            inp.value = (
                self._input_history[self._history_idx]
                if self._history_idx < len(self._input_history)
                else ""
            )
            inp.cursor_position = len(inp.value)
            event.prevent_default()

    def _send_chat_message(self, user_text: str) -> None:
        self.busy = True
        self.status_state = "Thinking"
        self.gen_started_at = time.monotonic()
        self.messages.append({"role": "user", "content": user_text})

        payload_msgs = list(self.messages)
        if RX_TEMPO.search(user_text):
            now_str = dt.datetime.now().strftime("%A, %Y-%m-%d %H:%M:%S")
            payload_msgs[-1] = {
                "role": "user",
                "content": f"{user_text} (current local date/time: {now_str})",
            }

        self._append_widget(f"[bold yellow]You:[/bold yellow] {rich_escape(user_text)}", "chat-msg")
        self._streaming_widget = self._append_widget("[bold green]AI:[/bold green] [dim]…[/dim]", "chat-msg")
        self._refresh_status_bar()
        self._stream_worker(payload_msgs, user_text)

    @work(thread=True)
    def _stream_worker(self, payload_msgs: list[dict[str, str]], original_user: str) -> None:
        if not self.active_port:
            self.call_from_thread(self._on_stream_error, "Server is not running.")
            return

        body = json.dumps(
            {
                "messages": payload_msgs,
                "temperature": self.temperature,
                "top_p": 0.9,
                "min_p": 0.05,
                "repeat_penalty": 1.15,
                "repeat_last_n": 128,
                "presence_penalty": 0.2,
                "frequency_penalty": 0.2,
                "cache_prompt": True,
                "stream": True,
                "stream_options": {"include_usage": True},
            }
        ).encode("utf-8")

        headers = {"Content-Type": "application/json; charset=utf-8"}
        if self.api_key:
            headers["Authorization"] = f"Bearer {self.api_key}"

        t0 = time.monotonic()
        conn: http.client.HTTPConnection | None = None
        ttft: float | None = None
        usage: dict[str, Any] = {}
        timings: dict[str, Any] = {}
        reply_parts: list[str] = []
        in_think = False
        pending = ""
        header_started = False
        last_ui_push = 0.0

        try:
            conn = http.client.HTTPConnection(self.display_host, self.active_port, timeout=300)
            conn.request("POST", "/v1/chat/completions", body=body, headers=headers)
            resp = conn.getresponse()
            if resp.status >= 400:
                err_body = resp.read().decode("utf-8", errors="replace")
                raise RuntimeError(f"HTTP {resp.status}: {err_body[:240]}")

            while True:
                raw_line = resp.readline()
                if not raw_line:
                    break
                line = raw_line.decode("utf-8", errors="replace").strip()
                if not line.startswith("data: "):
                    continue
                payload = line[6:]
                if payload == "[DONE]":
                    break
                chunk = json.loads(payload)
                if chunk.get("usage"):
                    usage = chunk["usage"]
                if chunk.get("timings"):
                    timings = chunk["timings"]
                choices = chunk.get("choices") or []
                if not choices:
                    continue
                delta = (choices[0].get("delta") or {}).get("content")
                if not delta:
                    continue

                piece = ""
                if not header_started:
                    pending += delta
                    if in_think:
                        idx = pending.lower().find("</think>")
                        if idx >= 0:
                            in_think = False
                            after = pending[idx + 8 :].lstrip()
                            pending = ""
                            if after:
                                piece = after
                    else:
                        stripped = pending.lstrip()
                        if not stripped:
                            continue
                        if stripped.lower().startswith("<think>"):
                            in_think = True
                            idx = stripped.lower().find("</think>")
                            if idx >= 0:
                                in_think = False
                                after = stripped[idx + 8 :].lstrip()
                                pending = ""
                                if after:
                                    piece = after
                            else:
                                pending = stripped
                        elif "<think>".startswith(stripped.lower()):
                            continue
                        else:
                            piece = stripped
                            pending = ""
                else:
                    piece = delta

                if piece:
                    if not header_started:
                        ttft = time.monotonic() - t0
                        header_started = True
                    reply_parts.append(piece)
                    now = time.monotonic()
                    if now - last_ui_push >= 0.04:
                        last_ui_push = now
                        self.call_from_thread(self._update_streaming_text, "".join(reply_parts))

            if not header_started and not in_think and pending.strip():
                ttft = time.monotonic() - t0
                reply_parts.append(pending.strip())

            full_reply = "".join(reply_parts).strip()
            total_s = time.monotonic() - t0
            self.call_from_thread(self._on_stream_done, original_user, full_reply, usage, timings, ttft, total_s)
        except Exception as exc:
            self.call_from_thread(self._on_stream_error, str(exc))
        finally:
            if conn:
                try:
                    conn.close()
                except Exception:
                    pass

    def _update_streaming_text(self, partial: str) -> None:
        self.status_state = "Streaming"
        if self._streaming_widget is not None:
            self._streaming_widget.update(f"[bold green]AI:[/bold green] {rich_escape(partial)}[cyan]▌[/cyan]")
            self.query_one("#chat-scroll", VerticalScroll).scroll_end(animate=False)

    def _on_stream_done(
        self,
        original_user: str,
        reply: str,
        usage: dict[str, Any],
        timings: dict[str, Any],
        ttft: float | None,
        total_s: float,
    ) -> None:
        now_hm = dt.datetime.now().strftime("%H:%M:%S")
        if self._streaming_widget is not None:
            self._streaming_widget.update(f"[bold green]AI [{now_hm}]:[/bold green] {rich_escape(reply)}")
            self._streaming_widget = None

        p_tok = int(usage.get("prompt_tokens") or 0)
        c_tok = int(usage.get("completion_tokens") or 0)
        t_tok = int(usage.get("total_tokens") or 0)
        cache_n = int(timings.get("cache_n") or 0)
        prompt_n = int(timings.get("prompt_n") or 0)
        if timings.get("predicted_n") and c_tok == 0:
            c_tok = int(timings["predicted_n"])
        if p_tok == 0 and (cache_n or prompt_n):
            p_tok = cache_n + prompt_n
        if t_tok == 0:
            t_tok = p_tok + c_tok
        p_tps = float(timings.get("prompt_per_second") or 0.0)
        g_tps = float(timings.get("predicted_per_second") or 0.0)
        if g_tps <= 0 and c_tok > 0 and total_s > 0:
            g_tps = c_tok / total_s
        if timings.get("predicted_ms"):
            self.total_gen_time_s += float(timings["predicted_ms"]) / 1000.0

        self.total_turns += 1
        self.total_new_prompt += prompt_n if prompt_n else p_tok
        self.total_gen_tokens += c_tok
        self.last_prompt_tokens = p_tok
        self.last_cache_n = cache_n
        self.last_prompt_n = prompt_n
        self.last_reply_tokens = c_tok
        self.last_ctx = t_tok
        self.last_prompt_tps = p_tps
        self.last_gen_tps = g_tps
        self.last_ttft_s = ttft

        self.messages.append({"role": "assistant", "content": reply})
        self.full_history.append({"role": "user", "content": original_user})
        self.full_history.append({"role": "assistant", "content": reply})

        ttft_txt = _format_duration(ttft) if ttft is not None else "n/a"
        pct = (t_tok / self.ctx_size * 100.0) if self.ctx_size > 0 else 0.0
        self._append_widget(
            f"[dim cyan]TTFT {ttft_txt} │ {_format_duration(total_s)} │ "
            f"Prompt {p_tok}(c:{cache_n})+{c_tok} │ "
            f"Ctx {t_tok}/{self.ctx_size} ({pct:.1f}%) │ "
            f"P:{p_tps:.1f} G:{g_tps:.1f} t/s[/dim cyan]",
            "chat-meta",
        )

        # Auto-compact older turns only when context reaches 80%
        ctx_limit = int(self.ctx_size * self.ctx_trim_pct)
        max_window_msgs = self.max_window_turns * 2
        if t_tok >= ctx_limit and (len(self.messages) - 1) > max_window_msgs:
            compacted = 0
            while (len(self.messages) - 1) > max_window_msgs:
                u_old = self.messages.pop(1)["content"]
                a_old = self.messages.pop(1)["content"]
                self.older_summary.append(
                    f"U: {_compact_turn_text(u_old)} | AI: {_compact_turn_text(a_old)}"
                )
                compacted += 1
            while len(self.older_summary) > self.max_summary_items:
                self.older_summary.pop(0)
            self._save_mem_temp()
            self._append_widget(
                f"[dim]Compacted {compacted} older turn(s) into {self.mem_temp_path.name if self.mem_temp_path else 'memory'} to preserve KV cache.[/dim]",
                "chat-sys",
            )

        self.busy = False
        self.gen_started_at = None
        self.status_state = "Server mode" if self.interface_mode == "server" else "Idle"
        self._refresh_chrome()

    def _on_stream_error(self, msg: str) -> None:
        if self.messages and self.messages[-1].get("role") == "user":
            self.messages.pop()
        if self._streaming_widget is not None:
            self._streaming_widget.update(f"[bold red]Error:[/bold red] {rich_escape(msg)}")
            self._streaming_widget = None
        else:
            self._append_widget(f"[bold red]Error:[/bold red] {rich_escape(msg)}", "chat-msg")
        self.busy = False
        self.gen_started_at = None
        self.status_state = "Error"
        self._refresh_chrome()

    # ------------------------------------------------------------------
    # Top-bar dropdown menus
    # ------------------------------------------------------------------
    def toggle_dropdown(self, menu_key: str) -> None:
        if self._open_menu == menu_key:
            self.action_close_dropdown()
        else:
            self.open_dropdown(menu_key)

    def _build_dropdown_spec(self, menu_key: str) -> tuple[str, list[Option | None], str | None]:
        opts: list[Option | None] = []
        highlight_id: str | None = None

        if menu_key == "model":
            title = "Model Catalog  (4GB / 8GB / 16GB Tiers)"
            last_tier = None
            for idx, m in enumerate(self.models, start=1):
                tier = m.get("tier", "4GB")
                if tier != last_tier:
                    if last_tier is not None:
                        opts.append(None)
                    last_tier = tier
                compat, _reason = mb.check_model_compatibility(m, self.hw, self.gpu_vram_gb)
                is_active = bool(self.active_model and self.active_model["file"] == m["file"])
                dot = "●" if is_active else " "
                sz = _format_size(m["size_bytes"]) if m["exists"] else f"~{m.get('approx_mb', 0)}M"
                state = "incompat" if not compat else ("ready" if m["exists"] else "dl")
                name = m["file"]
                if len(name) > 25:
                    name = name[:22] + "…"
                oid = f"model:{idx - 1}"
                label = f"{dot} [{tier:<4}] {name:<25} {sz:>7} {state}"
                opts.append(Option(label, id=oid, disabled=not compat))
                if is_active:
                    highlight_id = oid
            opts.append(None)
            opts.append(Option("  Full Model & Tier Table…", id="model:table"))
            opts.append(Option("  Fetch Trending GGUF (Hugging Face)…", id="model:hf"))
            return title, opts, highlight_id

        if menu_key == "bench":
            title = "Benchmark Suite  (Quality & Hardware)"
            opts.append(Option("  5-Prompt Model Benchmark (→ .txt)…", id="bench:models"))
            opts.append(Option("  Hardware Benchmark (CPU/Hybrid/GPU)", id="bench:hardware"))
            return title, opts, "bench:models"

        if menu_key == "compute":
            title = "Compute Backend  (CPU / Hybrid / GPU)"
            plan_auto = self.resolve_compute_plan("auto")
            h_ngl = self._profile_hybrid_ngl()
            has_gpu = bool(self.runtimes["gpu_exe"])
            be = self.runtimes["gpu_backend"] or "GPU"
            entries = [
                ("auto", f"Auto ({plan_auto.label})", True),
                ("cpu", "CPU (-ngl 0, auto cores)", True),
                ("hybrid", f"Hybrid ({be}, -ngl {h_ngl})" if has_gpu else "Hybrid (no GPU runtime)", has_gpu),
                ("gpu", f"GPU Full ({be}, -ngl 99)" if has_gpu else "GPU Full (no GPU runtime)", has_gpu),
            ]
            for key, text, avail in entries:
                dot = "●" if self.compute_mode == key else " "
                oid = f"compute:{key}"
                opts.append(Option(f"{dot} {text}", id=oid, disabled=not avail))
                if self.compute_mode == key:
                    highlight_id = oid
            opts.append(None)
            opts.append(Option("  Run Hardware Benchmark (AC/Battery)", id="compute:bench"))
            return title, opts, highlight_id

        if menu_key == "context":
            title = "Context Window Size  (tokens)"
            for sz, desc in CTX_CHOICES:
                dot = "●" if self.ctx_size == sz else " "
                oid = f"ctx:{sz}"
                opts.append(Option(f"{dot} {sz:>5} tokens  ({desc})", id=oid))
                if self.ctx_size == sz:
                    highlight_id = oid
            return title, opts, highlight_id

        if menu_key == "config":
            title = "Configuration & Session"
            for t_val, desc in TEMP_CHOICES:
                is_cur = abs(self.temperature - t_val) < 0.01
                dot = "●" if is_cur else " "
                oid = f"temp:{t_val:.1f}"
                opts.append(Option(f"{dot} Temp {t_val:.1f}  ({desc})", id=oid))
                if is_cur:
                    highlight_id = oid
            opts.append(None)
            opts.append(Option(f"{'●' if self.interface_mode == 'terminal' else ' '} Mode: Terminal + Web/API", id="iface:terminal"))
            opts.append(Option(f"{'●' if self.interface_mode == 'server' else ' '} Mode: Web Browser + Local API", id="iface:server"))
            ui_txt = "Disabled (--no-ui)" if self.disable_ui else "Enabled (--ui)"
            opts.append(Option(f"  Web UI: {ui_txt}", id="ui:toggle"))
            opts.append(Option(f"  Auto-Compact at: {int(round(self.ctx_trim_pct * 100))}% ctx", id="trim:cycle"))
            opts.append(None)
            opts.append(Option(f"  Show Temporary Memory ({len(self.pinned_notes)})", id="act:mem"))
            opts.append(Option("  Clear History & Memory (/clear)", id="act:clear"))
            opts.append(Option("  Export Chat to Markdown (/save)", id="act:save"))
            return title, opts, highlight_id

        # webapi
        title = "Web Browser UI & Local API"
        opts.append(Option("  Open Web Browser UI", id="web:open", disabled=self.disable_ui or not self.active_url))
        opts.append(Option("  Test Local API & Web UI (/test-api)", id="web:test", disabled=not self.active_url))
        opts.append(Option("  Show API Code Examples (/api)", id="web:examples", disabled=not self.active_url))
        opts.append(Option("  Show Session Stats (/stats)", id="web:stats"))
        return title, opts, None

    def _position_dropdown(self, menu_key: str) -> None:
        screen_w = max(40, self.size.width or 100)
        screen_h = max(16, self.size.height or 24)
        panel_w = min(56, max(34, screen_w - 2)) if menu_key == "model" else min(46, max(30, screen_w - 2))
        max_list_h = max(4, screen_h - 7)  # Keep rows 0..1 header & H-2..H-1 footer completely clear

        trigger = self.query_one(f"#menu-{menu_key}", MenuTrigger)
        tx = int(trigger.region.x)
        x = max(0, min(tx, screen_w - panel_w))

        overlay = self.query_one("#dropdown-overlay", Vertical)
        olist = self.query_one("#dropdown-list", OptionList)
        overlay.styles.width = panel_w
        overlay.styles.offset = (x, 2)
        olist.styles.max_height = max_list_h

    def open_dropdown(self, menu_key: str) -> None:
        title, opts, highlight_id = self._build_dropdown_spec(menu_key)
        self._open_menu = menu_key
        overlay = self.query_one("#dropdown-overlay", Vertical)
        olist = self.query_one("#dropdown-list", OptionList)
        self.query_one("#dropdown-title", Static).update(rich_escape(title))

        olist.clear_options()
        olist.add_options(opts)
        if highlight_id is not None:
            try:
                olist.highlighted = olist.get_option_index(highlight_id)
            except Exception:
                olist.highlighted = 0
        else:
            olist.highlighted = 0

        self._position_dropdown(menu_key)
        overlay.styles.display = "block"
        self._refresh_chrome()
        olist.focus()

    def action_close_dropdown(self) -> None:
        if not self._open_menu:
            return
        self._open_menu = None
        self.query_one("#dropdown-overlay", Vertical).styles.display = "none"
        self._refresh_chrome()
        if self.query_one("#main-area", ContentSwitcher).current == "models-view":
            self.query_one("#model-table", DataTable).focus()
        else:
            self.query_one("#prompt-input", Input).focus()

    @on(OptionList.OptionSelected, "#dropdown-list")
    def _on_dropdown_selected(self, event: OptionList.OptionSelected) -> None:
        oid = str(event.option.id or "")
        self.action_close_dropdown()
        if not oid or ":" not in oid:
            return
        group, value = oid.split(":", 1)

        if group == "model":
            if value == "table":
                self.action_show_models()
            elif value == "hf":
                self._fetch_hf_trending("")
            elif value.isdigit():
                idx = int(value)
                if 0 <= idx < len(self.models):
                    self._start_model(self.models[idx])
            return

        if group == "bench":
            if value == "models":
                self.action_show_bench_models()
            elif value == "hardware":
                self.action_run_benchmark()
            return

        if group == "compute":
            if value == "bench":
                self.action_run_benchmark()
            else:
                self._set_compute_mode(value, restart_if_active=True)
            return

        if group == "ctx":
            if value.isdigit():
                self._set_ctx_size(int(value))
            return

        if group == "temp":
            try:
                t_val = float(value)
                self.temperature = t_val
                self._refresh_status_bar()
                self.notify(f"Temperature set to {t_val:.2f}")
            except ValueError:
                pass
            return

        if group == "iface":
            self.interface_mode = value
            if not self.busy:
                self.status_state = "Server mode" if value == "server" else "Idle"
            self._refresh_chrome()
            self.notify(f"Interface: {'Web Browser + Local API' if value == 'server' else 'Terminal + Web/API'}")
            return

        if group == "ui":
            self.disable_ui = not self.disable_ui
            self._refresh_chrome()
            state_txt = "disabled (--no-ui)" if self.disable_ui else "enabled (--ui)"
            self.notify(f"Web UI {state_txt}")
            if self.active_model and not self.busy:
                self._start_model(self.active_model, preserve_notes=True)
            return

        if group == "trim":
            cycle = [0.70, 0.80, 0.90]
            cur_idx = 0
            for i, c in enumerate(cycle):
                if abs(self.ctx_trim_pct - c) < 0.01:
                    cur_idx = i
                    break
            self.ctx_trim_pct = cycle[(cur_idx + 1) % len(cycle)]
            self.notify(f"Auto-compact threshold: {int(round(self.ctx_trim_pct * 100))}% ctx")
            return

        if group == "act":
            if value == "mem":
                self.action_show_mem()
            elif value == "clear":
                self.action_clear_chat()
            elif value == "save":
                self._handle_command("/save")
            return

        if group == "web":
            if value == "open":
                self.action_open_browser()
            elif value == "test":
                self.action_test_api()
            elif value == "examples":
                self._handle_command("/api")
            elif value == "stats":
                self._handle_command("/stats")
            return

    def action_open_menu_model(self) -> None:
        self.toggle_dropdown("model")

    def action_open_menu_compute(self) -> None:
        self.toggle_dropdown("compute")

    def action_open_menu_context(self) -> None:
        self.toggle_dropdown("context")

    def action_open_menu_config(self) -> None:
        self.toggle_dropdown("config")

    def action_open_menu_bench(self) -> None:
        self.toggle_dropdown("bench")

    def action_open_menu_webapi(self) -> None:
        self.toggle_dropdown("webapi")

    def action_show_bench_models(self) -> None:
        self._populate_bench_list()
        self.query_one("#main-area", ContentSwitcher).current = "bench-view"
        self.query_one("#bench-select", SelectionList).focus()

    @on(Button.Pressed, "#btn-bench-installed")
    def _on_bench_select_installed(self) -> None:
        sel = self.query_one("#bench-select", SelectionList)
        for m in self.models:
            compat, _ = mb.check_model_compatibility(m, self.hw, self.gpu_vram_gb)
            if compat and m["exists"]:
                sel.select(m["file"])

    @on(Button.Pressed, "#btn-bench-clear")
    def _on_bench_clear(self) -> None:
        self.query_one("#bench-select", SelectionList).deselect_all()

    @on(Button.Pressed, "#btn-bench-back")
    def _on_bench_back(self) -> None:
        target = "chat-view" if self.active_model else "models-view"
        self.query_one("#main-area", ContentSwitcher).current = target
        self.query_one("#prompt-input", Input).focus()

    @on(Button.Pressed, "#btn-bench-run")
    def _on_bench_run(self) -> None:
        if self.busy:
            self.notify("Another operation is currently running.", severity="warning")
            return
        selected = list(self.query_one("#bench-select", SelectionList).selected)
        if not selected:
            self.notify("Select at least one compatible model first (Space/Click).", severity="warning")
            return
        blog = self.query_one("#bench-log", VerticalScroll)
        blog.remove_children()
        self.busy = True
        self.status_state = "Benchmarking"
        self.gen_started_at = time.monotonic()
        self._refresh_status_bar()
        self._run_multi_bench_worker(selected)

    @work(thread=True)
    def _run_multi_bench_worker(self, model_files: list[str]) -> None:
        def append_log(msg: str) -> None:
            def _do() -> None:
                scroll = self.query_one("#bench-log", VerticalScroll)
                scroll.mount(Static(rich_escape(msg), markup=True))
                scroll.scroll_end(animate=False)
            self.call_from_thread(_do)

        plan = self.resolve_compute_plan()
        try:
            report_path, results = mb.run_multi_model_benchmark(
                model_files=model_files,
                base_dir=BASE_DIR,
                server_exe=plan.exe,
                ngl=plan.ngl,
                threads_gen=self.threads_gen,
                threads_batch=self.threads_batch,
                ctx_size=self.ctx_size,
                max_tokens=320,
                temperature=0.2,
                port_start=18096,
                hw=self.hw,
                gpu_vram_gb=self.gpu_vram_gb,
                mode_label=plan.label,
                allow_download=True,
                progress_cb=append_log,
            )
            ok_n = sum(1 for r in results if r["status"] == "OK")
            append_log(f"DONE: {ok_n}/{len(results)} models evaluated -> {report_path.name}")
            self.call_from_thread(self.notify, f"Benchmark saved: {report_path.name}")
            self.models = load_models()
            self.call_from_thread(self._populate_model_table)
            self.call_from_thread(self._populate_bench_list)
        except Exception as exc:
            append_log(f"[ERROR] {exc}")
            self.call_from_thread(self.notify, f"Benchmark error: {exc}", severity="error")
        finally:
            self.busy = False
            self.gen_started_at = None
            self.status_state = "Server mode" if self.interface_mode == "server" else "Idle"
            self.call_from_thread(self._refresh_chrome)

    @work(thread=True)
    def _fetch_hf_trending(self, query: str) -> None:
        self.call_from_thread(setattr, self.query_one("#main-area", ContentSwitcher), "current", "chat-view")
        title = f"Hugging Face Trending GGUF ({query})" if query else "Hugging Face Trending GGUF Models"
        self.call_from_thread(self._append_widget, f"[cyan]Fetching {rich_escape(title)}…[/cyan]", "chat-sys")
        try:
            items = mb.fetch_hf_trending_gguf(query=query, limit=12)
            lines = [f"[bold cyan]{rich_escape(title)}[/bold cyan]"]
            for idx, it in enumerate(items, start=1):
                dl = f"{it['downloads']:,}".replace(",", ".")
                lines.append(f"  {idx:>2}. [{it['tier']:<4}] {rich_escape(it['id']):<48} ↓{dl:>9}  ♥{it['likes']}")
            self.call_from_thread(self._append_widget, "\n".join(lines), "chat-box")
        except Exception as exc:
            self.call_from_thread(self._append_widget, f"[red]HF fetch failed: {rich_escape(str(exc))}[/red]", "chat-msg")

    def _set_ctx_size(self, new_ctx: int) -> None:
        new_ctx = max(512, min(131072, new_ctx))
        changed = (new_ctx != self.ctx_size)
        self.ctx_size = new_ctx
        self._refresh_chrome()
        if not changed:
            self.notify(f"Context already set to {new_ctx} tokens.")
            return
        self.notify(f"Context set to {new_ctx} tokens.")
        if self.active_model and not self.busy:
            self._append_widget(
                f"[yellow]Restarting {rich_escape(self.active_model['file'])} with context {new_ctx}…[/yellow]",
                "chat-sys",
            )
            self._start_model(self.active_model, preserve_notes=True)

    def _handle_command(self, cmd_line: str) -> None:
        parts = cmd_line.split(None, 1)
        cmd = parts[0].lower()
        arg = parts[1].strip() if len(parts) > 1 else ""

        if cmd in ("/exit", "/quit", "/sair"):
            self.action_quit_app()
            return
        if cmd in ("/models", "/switch"):
            self.action_show_models()
            return
        if cmd == "/config":
            self.open_dropdown("config")
            return
        if cmd == "/ctx":
            if not arg:
                self.open_dropdown("context")
            elif arg.isdigit():
                self._set_ctx_size(int(arg))
            else:
                self.notify("Usage: /ctx <size> (e.g. 1024, 2048, 4096, 8192)", severity="warning")
            return
        if cmd == "/bench-models":
            self.action_show_bench_models()
            return
        if cmd == "/hf":
            self._fetch_hf_trending(arg)
            return
        if cmd == "/help":
            self.query_one("#main-area", ContentSwitcher).current = "chat-view"
            self._append_widget(
                "[bold cyan]Commands:[/bold cyan]\n"
                "  /models, /switch   Show model & tier table (4GB/8GB/16GB)\n"
                "  /hf [query]        Fetch trending GGUF models live from Hugging Face\n"
                "  /bench-models      Open 5-prompt multi-model benchmark suite (→ .txt)\n"
                "  /config            Open Configuration dropdown menu\n"
                "  /ctx [size]        Open Context menu or set context window (512-131072)\n"
                "  /mode [auto|cpu|hybrid|gpu]  Change compute mode\n"
                "  /web               Open Web Browser UI\n"
                "  /api               Show Local API endpoints & code examples\n"
                "  /test-api          Run live GET /, /v1/models & POST /v1/chat/completions test\n"
                "  /bench             Run benchmark-hardware.ps1 and reload profile\n"
                "  /mem [fact]        Show or pin a note to temporary session memory\n"
                "  /mem del <n>       Delete pinned note #n\n"
                "  /mem clear         Clear pinned notes (keeps history)\n"
                "  /temp [0.0-2.0]    Show or change sampling temperature\n"
                "  /stats             Show session statistics\n"
                "  /save [file]       Export conversation to Markdown\n"
                "  /clear             Clear chat history & temporary memory\n"
                "  /exit              Stop llama-server and quit\n"
                "[dim]Menus: F2 Model │ F3 Compute │ F4 Context │ F5 Config │ F6 Bench │ F7 API │ F8 Mem │ ←/→ Switch │ Esc Close │ ^Q Quit[/dim]",
                "chat-box",
            )
            return
        if cmd == "/mode":
            if arg.lower() in ("auto", "cpu", "hybrid", "gpu"):
                self._set_compute_mode(arg.lower())
            else:
                self.action_cycle_mode()
            return
        if cmd in ("/web", "/browser", "/open"):
            self.action_open_browser()
            return
        if cmd == "/api":
            self.query_one("#main-area", ContentSwitcher).current = "chat-view"
            if not self.active_url:
                self.notify("Start a model first to see live API endpoints.", severity="warning")
                return
            self._show_endpoints_box()
            mname = self.active_model["file"] if self.active_model else "local"
            self._append_widget(
                f"[yellow]curl:[/yellow] curl {self.active_url}/v1/chat/completions -H \"Content-Type: application/json\" "
                f"-d '{{\"model\":\"{rich_escape(mname)}\",\"messages\":[{{\"role\":\"user\",\"content\":\"Hello!\"}}]}}'\n"
                f"[yellow]Python:[/yellow] from openai import OpenAI; c = OpenAI(base_url=\"{self.active_url}/v1\", api_key=\"not-needed\")",
                "chat-box",
            )
            return
        if cmd == "/test-api":
            self.action_test_api()
            return
        if cmd == "/bench":
            self.action_run_benchmark()
            return
        if cmd == "/clear":
            self.action_clear_chat()
            return
        if cmd == "/mem":
            if not arg:
                self.action_show_mem()
            elif arg.lower() == "clear":
                self.pinned_notes.clear()
                if self.messages:
                    self.messages[0] = {"role": "system", "content": self._build_sys_msg()}
                self._save_mem_temp()
                self.notify("Pinned notes cleared.")
                self._refresh_chrome()
            elif arg.lower().startswith("del "):
                num_s = arg[4:].strip()
                if num_s.isdigit() and 1 <= int(num_s) <= len(self.pinned_notes):
                    removed = self.pinned_notes.pop(int(num_s) - 1)
                    if self.messages:
                        self.messages[0] = {"role": "system", "content": self._build_sys_msg()}
                    self._save_mem_temp()
                    self.notify(f"Removed note #{num_s}: {removed}")
                    self._refresh_chrome()
                else:
                    self.notify(f"Invalid note index (1-{len(self.pinned_notes)}).", severity="warning")
            else:
                self.pinned_notes.append(arg)
                if self.messages:
                    self.messages[0] = {"role": "system", "content": self._build_sys_msg()}
                self._save_mem_temp()
                self.query_one("#main-area", ContentSwitcher).current = "chat-view"
                self._append_widget(f"[yellow]Saved note #{len(self.pinned_notes)}:[/yellow] {rich_escape(arg)}", "chat-sys")
                self._refresh_chrome()
            return
        if cmd == "/temp":
            if not arg:
                self.notify(f"Current temperature: {self.temperature:.2f}")
                return
            try:
                val = float(arg.replace(",", "."))
                if 0.0 <= val <= 2.0:
                    self.temperature = val
                    self.notify(f"Temperature set to {val:.2f}")
                    self._refresh_status_bar()
                else:
                    raise ValueError()
            except ValueError:
                self.notify("Enter a temperature between 0.0 and 2.0.", severity="warning")
            return
        if cmd == "/stats":
            self.query_one("#main-area", ContentSwitcher).current = "chat-view"
            avg_gen = f"{self.total_gen_tokens / self.total_gen_time_s:.1f} t/s" if self.total_gen_time_s > 0 else "n/a"
            pct = (self.last_ctx / self.ctx_size * 100.0) if self.ctx_size > 0 else 0.0
            mdl = self.active_model["file"] if self.active_model else "none"
            plan = self.active_plan.label if self.active_plan else self.resolve_compute_plan().label
            self._append_widget(
                f"[bold cyan]Session Stats[/bold cyan]\n"
                f"  Model:   {rich_escape(mdl)}  │  Mode: {rich_escape(plan)} ({self.threads_gen}/{self.threads_batch})\n"
                f"  Turns:   {self.total_turns}  │  Pinned: {len(self.pinned_notes)}  │  Compacted: {len(self.older_summary)}\n"
                f"  Context: {self.last_ctx}/{self.ctx_size} ({pct:.1f}%)  │  Temp: {self.temperature:.2f}\n"
                f"  Tokens:  {self.total_new_prompt} new prompt  │  {self.total_gen_tokens} generated (avg {avg_gen})",
                "chat-box",
            )
            return
        if cmd == "/save":
            if not self.full_history:
                self.notify("Nothing to save yet.", severity="warning")
                return
            name = Path(arg).name if arg else f"chat_{dt.datetime.now().strftime('%Y-%m-%d_%H%M%S')}.md"
            if not name.lower().endswith(".md"):
                name += ".md"
            dest = BASE_DIR / name
            mdl = self.active_model["file"] if self.active_model else "unknown"
            lines = [f"# Chat Export — {mdl}", "", f"- **Date:** {dt.datetime.now().strftime('%Y-%m-%d %H:%M:%S')}"]
            if self.pinned_notes:
                lines.extend(["", "## Pinned Memory"])
                for n in self.pinned_notes:
                    lines.append(f"- {n}")
            lines.extend(["", "## Transcript"])
            for entry in self.full_history:
                lines.extend(["", f"### {'You' if entry['role'] == 'user' else 'AI'}", entry["content"]])
            dest.write_text("\n".join(lines) + "\n", encoding="utf-8")
            self.notify(f"Saved to {name}")
            return

        self.notify(f"Unknown command: {cmd} (try /help)", severity="warning")

    def _set_compute_mode(self, mode: str, restart_if_active: bool = False) -> None:
        if mode in ("hybrid", "gpu") and not self.runtimes["gpu_exe"]:
            self.notify(f"No GPU runtime installed. Run {_runtime_script_name()}.", severity="warning")
            return
        prev_plan = self.active_plan
        self.compute_mode = mode
        self._refresh_chrome()
        plan = self.resolve_compute_plan()
        self.notify(f"Compute mode: {mode.upper()} → {plan.label}")
        if (
            restart_if_active
            and self.active_model
            and not self.busy
            and prev_plan is not None
            and (prev_plan.exe != plan.exe or prev_plan.ngl != plan.ngl)
        ):
            self._append_widget(
                f"[yellow]Restarting {rich_escape(self.active_model['file'])} on {rich_escape(plan.label)}…[/yellow]",
                "chat-sys",
            )
            self._start_model(self.active_model, preserve_notes=True)

    def action_show_models(self) -> None:
        self._populate_model_table()
        self.query_one("#main-area", ContentSwitcher).current = "models-view"
        self.query_one("#model-table", DataTable).focus()

    def action_cycle_mode(self) -> None:
        order = ["auto", "cpu", "hybrid", "gpu"] if self.runtimes["gpu_exe"] else ["auto", "cpu"]
        idx = order.index(self.compute_mode) if self.compute_mode in order else 0
        self._set_compute_mode(order[(idx + 1) % len(order)])

    def action_open_browser(self) -> None:
        if self.disable_ui:
            self.notify("Web UI disabled (LLM_NO_UI=1).", severity="warning")
            return
        if not self.active_url:
            self.notify("Start a model first.", severity="warning")
            return
        webbrowser.open(self.active_url)
        self.notify(f"Opened {self.active_url}")

    def action_test_api(self) -> None:
        if not self.active_url:
            self.notify("Start a model first to test the Local API.", severity="warning")
            return
        self.query_one("#main-area", ContentSwitcher).current = "chat-view"
        self._run_api_test_worker(self.active_url)

    @work(thread=True)
    def _run_api_test_worker(self, url: str) -> None:
        results: list[str] = ["[bold cyan]Local API & Web UI Test[/bold cyan]"]
        headers = {"Authorization": f"Bearer {self.api_key}"} if self.api_key else {}
        try:
            # GET / (gzip-aware for llama-server built-in UI)
            req_ui = urllib.request.Request(f"{url}/", headers={**headers, "Accept-Encoding": "gzip"})
            with urllib.request.urlopen(req_ui, timeout=5) as r:
                raw = r.read()
                if r.headers.get("Content-Encoding", "").lower() == "gzip":
                    raw = gzip.decompress(raw)
                html = raw.decode("utf-8", errors="replace")
                tag = "200 OK (HTML)" if "<html" in html.lower() or "<!doctype" in html.lower() else "200 OK"
                results.append(f"  GET  /                    -> [green]{tag}[/green]")
        except Exception as exc:
            results.append(f"  GET  /                    -> [yellow]{rich_escape(str(exc))}[/yellow]")

        try:
            req_m = urllib.request.Request(f"{url}/v1/models", headers=headers)
            with urllib.request.urlopen(req_m, timeout=5) as r:
                data = json.loads(r.read().decode("utf-8", errors="replace"))
                first = (data.get("data") or [{}])[0].get("id", "n/a")
                results.append(f"  GET  /v1/models           -> [green]200 OK[/green] ({rich_escape(str(first))})")

            payload = json.dumps(
                {
                    "messages": [{"role": "user", "content": "Reply with OK."}],
                    "max_tokens": 12,
                    "temperature": 0.0,
                    "stream": False,
                }
            ).encode("utf-8")
            req_c = urllib.request.Request(
                f"{url}/v1/chat/completions",
                data=payload,
                headers={**headers, "Content-Type": "application/json; charset=utf-8"},
                method="POST",
            )
            t0 = time.monotonic()
            with urllib.request.urlopen(req_c, timeout=30) as r:
                cdata = json.loads(r.read().decode("utf-8", errors="replace"))
                dt_s = time.monotonic() - t0
                reply = re.sub(r"\s+", " ", str(cdata["choices"][0]["message"]["content"])).strip()
                t = cdata.get("timings") or {}
                p_tps = float(t.get("prompt_per_second") or 0.0)
                g_tps = float(t.get("predicted_per_second") or 0.0)
                results.append(
                    f"  POST /v1/chat/completions -> [green]200 OK[/green] ({dt_s:.2f}s │ P:{p_tps:.1f} t/s │ G:{g_tps:.1f} t/s)"
                )
                results.append(f"  Reply: {rich_escape(reply)}")
        except Exception as exc:
            results.append(f"  [red]API test failed: {rich_escape(str(exc))}[/red]")

        self.call_from_thread(self._append_widget, "\n".join(results), "chat-box")

    def action_run_benchmark(self) -> None:
        bench_script = BENCH_SCRIPT
        if not bench_script.is_file() and os.name != "nt":
            sub_dir = "macos" if sys.platform == "darwin" else "linux"
            alt = SCRIPT_DIR / sub_dir / "benchmark-hardware.sh"
            if alt.is_file():
                bench_script = alt
        if not bench_script.is_file():
            self.notify(f"{BENCH_SCRIPT.name} not found.", severity="error")
            return
        if self.busy:
            self.notify("Wait for the current operation to finish.", severity="warning")
            return
        with self.suspend():
            if os.name != "nt":
                subprocess.run(["bash", str(bench_script), "--ctx", str(self.ctx_size)])
            else:
                subprocess.run(
                    [
                        "powershell",
                        "-NoProfile",
                        "-ExecutionPolicy",
                        "Bypass",
                        "-File",
                        str(bench_script),
                        "-Ctx",
                        str(self.ctx_size),
                    ]
                )
            input("\nPress Enter to return to TUI...")
        self.hw_profile = load_hardware_profile(self.hw["cpu_name"])
        self._apply_auto_threads()
        self._refresh_chrome()
        self.notify("Hardware profile reloaded.")

    def action_show_mem(self) -> None:
        self.query_one("#main-area", ContentSwitcher).current = "chat-view"
        lines = ["[bold cyan]Temporary Session Memory[/bold cyan]"]
        if not self.pinned_notes and not self.older_summary:
            lines.append("  [dim](empty) Use: /mem <fact to remember>[/dim]")
        else:
            for idx, n in enumerate(self.pinned_notes, start=1):
                lines.append(f"  [white][note #{idx}][/white] {rich_escape(n)}")
            for r in self.older_summary:
                lines.append(f"  [dim][ctx] {rich_escape(r)}[/dim]")
        win_turns = max(0, (len(self.messages) - 1) // 2)
        tot_turns = len(self.full_history) // 2
        lines.append(f"  [cyan]Active window: {win_turns}/{self.max_window_turns} turns │ Total history: {tot_turns} turns[/cyan]")
        self._append_widget("\n".join(lines), "chat-box")

    def action_toggle_interface(self) -> None:
        self.interface_mode = "server" if self.interface_mode == "terminal" else "terminal"
        if not self.busy:
            self.status_state = "Server mode" if self.interface_mode == "server" else "Idle"
        self._refresh_chrome()
        self.notify(f"Interface mode: {'Server / Web API' if self.interface_mode == 'server' else 'Terminal + Web/API'}")

    def action_clear_chat(self) -> None:
        self.full_history.clear()
        self.pinned_notes.clear()
        self.older_summary.clear()
        self.messages = [{"role": "system", "content": self._build_sys_msg()}] if self.active_model else []
        self.last_prompt_tokens = 0
        self.last_cache_n = 0
        self.last_prompt_n = 0
        self.last_reply_tokens = 0
        self.last_ctx = 0
        self._save_mem_temp()
        scroll = self.query_one("#chat-scroll", VerticalScroll)
        scroll.remove_children()
        self._append_widget("[yellow]Conversation history and temporary memory cleared.[/yellow]", "chat-sys")
        self._refresh_chrome()

    def action_quit_app(self) -> None:
        self._stop_server_sync()
        self.exit()


def main() -> int:
    parser = argparse.ArgumentParser(description="Responsive TUI for local-llm")
    parser.add_argument("--server", "--api", "--web", action="store_true", help="Start in Web/Local API server mode")
    parser.add_argument("--bench", "-b", action="store_true", help="Run hardware benchmark before opening TUI")
    parser.add_argument("--model", "-m", default=None, help="Auto-launch a model by number or name")
    args, _unknown = parser.parse_known_args()

    app = LocalLLMTui(
        initial_interface="server" if args.server else "terminal",
        auto_model=args.model,
        run_bench_first=args.bench,
    )
    app.run()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
