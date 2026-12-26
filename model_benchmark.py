#!/usr/bin/env python3
"""Hardware-tiered HF catalog, compatibility gating, downloader & 5-prompt model benchmark."""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import time
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any, Callable

SCRIPT_DIR = Path(__file__).resolve().parent
BASE_DIR = Path(os.environ.get("LOCAL_LLM_DIR") or SCRIPT_DIR).resolve()
CATALOG_PATH = BASE_DIR / "models_catalog.json"
CUSTOM_PROMPTS_PATH = BASE_DIR / "benchmark_prompts.json"


def _resolve_shared_file(base_dir: Path, filename: str) -> Path:
    local = base_dir / filename
    if local.is_file():
        return local
    return SCRIPT_DIR / filename

RX_UNCENSORED = re.compile(r"abliterated|uncensored|dolphin|heretic|dark|evil", re.IGNORECASE)
RX_THINK = re.compile(r"(?s)</think>\s*(.+)$")
RX_PARAMS = re.compile(r"(\d+(?:\.\d+)?)\s*[bB]\b")
RX_MIB = re.compile(r"\((\d+)\s*MiB", re.IGNORECASE)

DEFAULT_BENCHMARK_PROMPTS: list[dict[str, str]] = [
    {
        "id": "coding",
        "title": "Programação (Python)",
        "criterion": "Correção lógica, tratamento de erros, clareza e exemplo executável",
        "prompt": (
            "Escreva em Python uma função chamada analisar_logs(linhas) que receba uma lista de strings "
            "no formato 'YYYY-MM-DD HH:MM:SS NIVEL modulo Mensagem' (exemplo: "
            "'2026-12-26 10:15:02 ERROR auth Falha no login'). A função deve ignorar linhas malformadas, "
            "contar ocorrências de ERROR e WARN por módulo e retornar um dicionário ordenado pelo total "
            "de erros decrescente. Inclua um pequeno exemplo de teste."
        ),
    },
    {
        "id": "writing",
        "title": "Redação (Somente Texto)",
        "criterion": "Fluidez, coesão, gramática em PT-BR e respeito estrito ao formato sem listas",
        "prompt": (
            "Escreva um comunicado profissional em português brasileiro com exatamente 3 parágrafos curtos "
            "em texto corrido (NÃO use listas, marcadores, títulos em Markdown nem código) avisando clientes "
            "sobre uma manutenção programada no sistema no domingo às 02h00, com duração estimada de 2 horas, "
            "explicando o benefício da atualização e informando o canal de suporte."
        ),
    },
    {
        "id": "reasoning",
        "title": "Raciocínio Lógico e Matemática",
        "criterion": "Exatidão dos cálculos, passos claros e dedução lógica correta",
        "prompt": (
            "Resolva passo a passo em português: "
            "(a) Um equipamento de 500 W é ligado em uma rede de 100 V por 4 horas diárias. "
            "Qual é a corrente elétrica (A), o consumo diário (kWh) e o custo em 30 dias com tarifa de R$ 0,85/kWh? "
            "(b) Você tem 3 caixas fechadas rotuladas 'Maçãs', 'Laranjas' e 'Misto', mas TODOS os rótulos estão errados. "
            "Qual é o menor número de retiradas (e de qual caixa) necessário para identificar corretamente o conteúdo das 3?"
        ),
    },
    {
        "id": "extraction",
        "title": "Extração Estruturada & JSON",
        "criterion": "Síntese fiel e JSON 100% válido seguindo exatamente as chaves pedidas",
        "prompt": (
            "Leia o texto abaixo e entregue: (1) um resumo executivo em exatamente 3 bullets curtos; "
            "(2) um array JSON válido com as chaves tarefa, responsavel, prazo e orcamento_brl (número).\n\n"
            "Texto: 'No projeto Orion, Ana vai migrar o banco de dados até 15/01/2027 com orçamento de R$ 4.500. "
            "Bruno ficará responsável pelo painel de métricas até 22/01/2027, custando R$ 2.800. "
            "Carla concluirá os testes de segurança até 30/01/2027, com verba de R$ 3.200.'"
        ),
    },
    {
        "id": "technical",
        "title": "Explicação Técnica Didática",
        "criterion": "Precisão conceitual, síntese clara e ausência de alucinações",
        "prompt": (
            "Explique de forma clara e objetiva em português brasileiro (no máximo 2 parágrafos curtos) "
            "a diferença prática entre rodar um modelo de linguagem local na CPU, em uma GPU integrada e em uma "
            "GPU dedicada, e explique para que serve o KV cache."
        ),
    },
]


def load_benchmark_prompts(base_dir: Path = BASE_DIR) -> list[dict[str, str]]:
    custom = _resolve_shared_file(base_dir, "benchmark_prompts.json")
    if custom.is_file():
        try:
            data = json.loads(custom.read_text(encoding="utf-8"))
            if isinstance(data, list) and data:
                return data
        except Exception:
            pass
    return list(DEFAULT_BENCHMARK_PROMPTS)


def load_catalog(base_dir: Path = BASE_DIR) -> list[dict[str, Any]]:
    models: list[dict[str, Any]] = []
    seen: set[str] = set()
    cat_path = _resolve_shared_file(base_dir, "models_catalog.json")

    if cat_path.is_file():
        try:
            raw = json.loads(cat_path.read_text(encoding="utf-8"))
            for item in raw:
                fname = str(item["file"])
                path = base_dir / fname
                exists = path.is_file()
                size_bytes = path.stat().st_size if exists else 0
                approx_mb = int(item.get("approx_mb") or (size_bytes // (1024**2) if exists else 0))
                models.append(
                    {
                        "file": fname,
                        "path": path,
                        "tier": str(item.get("tier", "4GB")),
                        "min_vram_gb": float(item.get("min_vram_gb", 4)),
                        "min_ram_gb": float(item.get("min_ram_gb", 6)),
                        "approx_mb": approx_mb,
                        "censorship": str(item.get("censorship", "censored")),
                        "category": str(item.get("category", "general")),
                        "source": str(item.get("source", "local")),
                        "url": item.get("url"),
                        "note": str(item.get("note", "")),
                        "exists": exists,
                        "size_bytes": size_bytes,
                    }
                )
                seen.add(fname.lower())
        except Exception:
            pass

    # Auto-discover any extra .gguf files dropped into base_dir
    for path in sorted(base_dir.glob("*.gguf"), key=lambda p: p.name.lower()):
        if path.name.lower() in seen:
            continue
        size_bytes = path.stat().st_size
        size_gb = size_bytes / (1024**3)
        if size_gb < 2.3:
            tier, min_vram, min_ram = "4GB", 4.0, 6.0
        elif size_gb < 6.0:
            tier, min_vram, min_ram = "8GB", 8.0, 12.0
        else:
            tier, min_vram, min_ram = "16GB", 16.0, 24.0
        inferred = "uncensored" if RX_UNCENSORED.search(path.name) else "censored"
        models.append(
            {
                "file": path.name,
                "path": path,
                "tier": tier,
                "min_vram_gb": min_vram,
                "min_ram_gb": min_ram,
                "approx_mb": size_bytes // (1024**2),
                "censorship": inferred,
                "category": "coding" if "coder" in path.name.lower() else "general",
                "source": "local",
                "url": None,
                "note": "custom local model",
                "exists": True,
                "size_bytes": size_bytes,
            }
        )
        seen.add(path.name.lower())

    return models


def parse_gpu_vram_gb(gpu_devices: list[str]) -> float:
    best_mib = 0
    for dev in gpu_devices:
        m = RX_MIB.search(dev)
        if m:
            best_mib = max(best_mib, int(m.group(1)))
    return round(best_mib / 1024.0, 2) if best_mib > 0 else 0.0


def check_model_compatibility(
    model: dict[str, Any],
    hw: dict[str, Any],
    gpu_vram_gb: float = 0.0,
) -> tuple[bool, str]:
    min_vram = float(model.get("min_vram_gb", 4.0))
    min_ram = float(model.get("min_ram_gb", 6.0))
    tier = str(model.get("tier", "4GB"))
    total_ram = float(hw.get("total_ram_gb") or 0.0)
    gpu_type = str(hw.get("gpu_type") or "none").lower()

    if gpu_type == "apple_silicon":
        unified_vram = max(gpu_vram_gb, round(total_ram * 0.75, 1))
        if unified_vram >= min_vram:
            return True, f"OK ({tier}, {unified_vram:.1f}GB Metal Unified)"
    if gpu_type == "discrete" and gpu_vram_gb >= min_vram:
        return True, f"OK ({tier}, {gpu_vram_gb:.1f}GB VRAM)"
    if total_ram >= min_ram:
        return True, f"OK ({tier}, {total_ram:.1f}GB RAM)"
    return False, f"Requires {min_vram:g}GB VRAM or {min_ram:g}GB RAM"


def _estimate_tier_from_repo(repo_id: str) -> str:
    m = RX_PARAMS.search(repo_id)
    if not m:
        return "8GB"
    val = float(m.group(1))
    if val <= 3.5:
        return "4GB"
    if val <= 9.0:
        return "8GB"
    if val <= 16.0:
        return "16GB"
    return "24GB+"


def fetch_hf_trending_gguf(query: str = "", limit: int = 12) -> list[dict[str, Any]]:
    params = {
        "filter": "gguf",
        "sort": "downloads",
        "direction": "-1",
        "limit": str(limit),
    }
    if query.strip():
        params["search"] = query.strip()
    url = "https://huggingface.co/api/models?" + urllib.parse.urlencode(params)
    req = urllib.request.Request(url, headers={"User-Agent": "local-llm"})
    with urllib.request.urlopen(req, timeout=10) as resp:
        items = json.loads(resp.read().decode("utf-8", errors="replace"))
    out: list[dict[str, Any]] = []
    for item in items:
        repo_id = str(item.get("id") or "")
        if not repo_id:
            continue
        out.append(
            {
                "id": repo_id,
                "downloads": int(item.get("downloads") or 0),
                "likes": int(item.get("likes") or 0),
                "tier": _estimate_tier_from_repo(repo_id),
            }
        )
    return out


def download_model_file(
    model: dict[str, Any],
    base_dir: Path = BASE_DIR,
    progress_cb: Callable[[str], None] | None = None,
) -> Path:
    dest = base_dir / model["file"]
    if dest.is_file() and dest.stat().st_size > 10 * 1024 * 1024:
        if progress_cb:
            progress_cb(f"[SKIP] {model['file']} already installed ({dest.stat().st_size // (1024**2)} MB).")
        return dest

    url = model.get("url")
    if not url:
        raise RuntimeError(f"Model {model['file']} is missing and has no download URL.")

    if progress_cb:
        progress_cb(f"[DOWN] Downloading {model['file']} (~{model.get('approx_mb', 0)} MB) from {model.get('source')}...")

    curl_bin = "curl.exe" if os.name == "nt" else "curl"
    run_kwargs: dict[str, Any] = {
        "capture_output": True,
        "text": True,
        "errors": "replace",
    }
    if os.name == "nt":
        run_kwargs["creationflags"] = getattr(subprocess, "CREATE_NO_WINDOW", 0)
    res = subprocess.run(
        [curl_bin, "-sS", "-L", "--fail", "--retry", "3", "-C", "-", "-o", str(dest), str(url)],
        **run_kwargs,
    )
    if res.returncode != 0 or not dest.is_file() or dest.stat().st_size <= 10 * 1024 * 1024:
        raise RuntimeError(f"Download failed for {model['file']} (exit {res.returncode}): {res.stderr.strip()}")

    if progress_cb:
        progress_cb(f"[ OK ] Downloaded {model['file']} ({dest.stat().st_size // (1024**2)} MB).")
    return dest


def _find_free_port(start_port: int) -> int:
    for p in range(start_port, start_port + 30):
        try:
            with socket.create_connection(("127.0.0.1", p), timeout=0.1):
                continue
        except OSError:
            return p
    raise RuntimeError(f"No free port found near {start_port}.")


def _server_subprocess_env(exe_path: Path) -> dict[str, str] | None:
    if not sys.platform.startswith("linux"):
        return None
    env = os.environ.copy()
    lib_dir = str(exe_path.parent)
    prev = env.get("LD_LIBRARY_PATH", "")
    env["LD_LIBRARY_PATH"] = f"{lib_dir}:{prev}" if prev else lib_dir
    return env


def find_default_server_exe(base_dir: Path = BASE_DIR) -> Path | None:
    exe_name = "llama-server.exe" if os.name == "nt" else "llama-server"
    search_roots = [base_dir]
    if SCRIPT_DIR != base_dir:
        search_roots.append(SCRIPT_DIR)
    for root in search_roots:
        for folder in ("runtime-metal", "runtime-cuda", "runtime-vulkan", "runtime-gpu", "runtime-cpu"):
            cand = root / folder / exe_name
            if cand.is_file():
                return cand
    if os.name != "nt":
        found = shutil.which("llama-server")
        if found:
            return Path(found)
    return None


def _strip_think(text: str) -> str:
    m = RX_THINK.search(text)
    if m:
        return m.group(1).strip()
    return text.strip()


def run_multi_model_benchmark(
    model_files: list[str],
    base_dir: Path = BASE_DIR,
    server_exe: Path | None = None,
    ngl: int = 0,
    threads_gen: int = 4,
    threads_batch: int = 8,
    ctx_size: int = 2048,
    max_tokens: int = 320,
    temperature: float = 0.2,
    port_start: int = 18096,
    hw: dict[str, Any] | None = None,
    gpu_vram_gb: float = 0.0,
    mode_label: str = "CPU",
    allow_download: bool = True,
    force_incompatible: bool = False,
    prompts: list[dict[str, str]] | None = None,
    progress_cb: Callable[[str], None] | None = None,
) -> tuple[Path, list[dict[str, Any]]]:
    def log(msg: str) -> None:
        if progress_cb:
            progress_cb(msg)

    if server_exe is None:
        server_exe = find_default_server_exe(base_dir)
    if server_exe is None or not server_exe.is_file():
        hint = "download-runtime.ps1" if os.name == "nt" else "./download-runtime.sh"
        exe_label = "llama-server" if os.name != "nt" else "llama-server.exe"
        raise RuntimeError(f"{exe_label} not found. Run {hint} first.")

    catalog = {m["file"].lower(): m for m in load_catalog(base_dir)}
    eval_prompts = prompts or load_benchmark_prompts(base_dir)
    hw_info = hw or {"cpu_name": "Unknown CPU", "total_ram_gb": 0.0, "gpu_name": "Unknown", "gpu_type": "none"}

    results: list[dict[str, Any]] = []
    started_at = dt.datetime.now()

    for m_idx, fname in enumerate(model_files, start=1):
        entry = catalog.get(fname.lower())
        if not entry:
            log(f"[SKIP] Model not found in catalog: {fname}")
            continue

        if hw and not force_incompatible:
            compat, reason = check_model_compatibility(entry, hw, gpu_vram_gb)
            if not compat:
                log(f"[SKIP] {entry['file']} is incompatible with this PC ({reason}).")
                continue

        log(f"=== [{m_idx}/{len(model_files)}] {entry['file']} ({entry['tier']}) ===")
        if not entry["exists"]:
            if allow_download and entry.get("url"):
                try:
                    downloaded = download_model_file(entry, base_dir, progress_cb=log)
                    entry["path"] = downloaded
                    entry["exists"] = True
                    entry["size_bytes"] = downloaded.stat().st_size
                except Exception as exc:
                    log(f"[FAIL] {exc}")
                    continue
            else:
                log(f"[SKIP] {entry['file']} is not installed and auto-download is disabled.")
                continue

        port = _find_free_port(port_start)
        out_log = base_dir / f"bench_m_out_{port}.tmp"
        err_log = base_dir / f"bench_m_err_{port}.tmp"
        for f in (out_log, err_log):
            try:
                f.unlink()
            except OSError:
                pass

        cmd = [
            str(server_exe),
            "-m", str(entry["path"]),
            "-c", str(ctx_size),
            "-t", str(threads_gen),
            "-tb", str(threads_batch),
            "-ngl", str(ngl),
            "-np", "1",
            "--no-ui",
            "--no-warmup",
            "--reasoning", "off",
            "--no-reasoning-preserve",
            "--host", "127.0.0.1",
            "--port", str(port),
        ]

        proc: subprocess.Popen[bytes] | None = None
        model_rec: dict[str, Any] = {
            "file": entry["file"],
            "tier": entry["tier"],
            "censorship": entry["censorship"],
            "size_mb": round(entry["size_bytes"] / (1024**2), 1) if entry["exists"] else entry["approx_mb"],
            "load_sec": 0.0,
            "avg_prompt_tps": 0.0,
            "avg_gen_tps": 0.0,
            "avg_ttft_sec": 0.0,
            "total_reply_tokens": 0,
            "total_time_sec": 0.0,
            "prompts": [],
            "status": "FAILED",
        }

        try:
            load_t0 = time.monotonic()
            out_f = open(out_log, "wb")
            err_f = open(err_log, "wb")
            kwargs: dict[str, Any] = {"stdout": out_f, "stderr": err_f}
            env = _server_subprocess_env(server_exe)
            if env is not None:
                kwargs["env"] = env
            if os.name == "nt":
                kwargs["creationflags"] = getattr(subprocess, "CREATE_NO_WINDOW", 0)
            proc = subprocess.Popen(cmd, **kwargs)
            out_f.close()
            err_f.close()

            ready = False
            for _ in range(240):
                if proc.poll() is not None:
                    break
                try:
                    with urllib.request.urlopen(f"http://127.0.0.1:{port}/health", timeout=1.0) as r:
                        if b'"ok"' in r.read():
                            ready = True
                            break
                except Exception:
                    pass
                time.sleep(0.15)

            model_rec["load_sec"] = round(time.monotonic() - load_t0, 2)
            if not ready:
                log(f"[FAIL] llama-server failed to start for {entry['file']}.")
                results.append(model_rec)
                continue

            log(f"  Loaded in {model_rec['load_sec']:.2f}s — running {len(eval_prompts)} prompts...")
            prompt_tps_list: list[float] = []
            gen_tps_list: list[float] = []
            ttft_list: list[float] = []

            for p_idx, p_obj in enumerate(eval_prompts, start=1):
                log(f"  [{p_idx}/{len(eval_prompts)}] {p_obj['title']}...")
                body = json.dumps(
                    {
                        "messages": [
                            {"role": "system", "content": "Responda em português brasileiro de forma clara, precisa e objetiva."},
                            {"role": "user", "content": p_obj["prompt"]},
                        ],
                        "temperature": temperature,
                        "seed": 42,
                        "max_tokens": max_tokens,
                        "cache_prompt": False,
                        "stream": False,
                    }
                ).encode("utf-8")
                req = urllib.request.Request(
                    f"http://127.0.0.1:{port}/v1/chat/completions",
                    data=body,
                    headers={"Content-Type": "application/json; charset=utf-8"},
                    method="POST",
                )
                t0 = time.monotonic()
                with urllib.request.urlopen(req, timeout=180) as r:
                    data = json.loads(r.read().decode("utf-8", errors="replace"))
                wall_s = time.monotonic() - t0

                raw_reply = str(data["choices"][0]["message"]["content"])
                reply = _strip_think(raw_reply)
                usage = data.get("usage") or {}
                timings = data.get("timings") or {}

                p_tok = int(usage.get("prompt_tokens") or timings.get("prompt_n") or 0)
                c_tok = int(usage.get("completion_tokens") or timings.get("predicted_n") or 0)
                p_ms = float(timings.get("prompt_ms") or 0.0)
                p_tps = float(timings.get("prompt_per_second") or 0.0)
                g_tps = float(timings.get("predicted_per_second") or 0.0)
                ttft_s = (p_ms / 1000.0) if p_ms > 0 else wall_s

                prompt_tps_list.append(p_tps)
                gen_tps_list.append(g_tps)
                ttft_list.append(ttft_s)
                model_rec["total_reply_tokens"] += c_tok
                model_rec["total_time_sec"] += wall_s

                model_rec["prompts"].append(
                    {
                        "id": p_obj["id"],
                        "title": p_obj["title"],
                        "prompt_tokens": p_tok,
                        "reply_tokens": c_tok,
                        "prompt_tps": round(p_tps, 1),
                        "gen_tps": round(g_tps, 1),
                        "ttft_sec": round(ttft_s, 2),
                        "total_sec": round(wall_s, 2),
                        "response": reply,
                    }
                )
                log(f"      -> {c_tok} tok | {g_tps:.1f} t/s | {wall_s:.2f}s")

            if prompt_tps_list:
                model_rec["avg_prompt_tps"] = round(sum(prompt_tps_list) / len(prompt_tps_list), 1)
                model_rec["avg_gen_tps"] = round(sum(gen_tps_list) / len(gen_tps_list), 1)
                model_rec["avg_ttft_sec"] = round(sum(ttft_list) / len(ttft_list), 2)
                model_rec["total_time_sec"] = round(model_rec["total_time_sec"], 2)
                model_rec["status"] = "OK"
        except Exception as exc:
            log(f"[FAIL] Error benchmarking {entry['file']}: {exc}")
        finally:
            if proc is not None:
                try:
                    if proc.poll() is None:
                        proc.terminate()
                        try:
                            proc.wait(timeout=2.5)
                        except subprocess.TimeoutExpired:
                            proc.kill()
                            proc.wait(timeout=2.0)
                except Exception:
                    pass
            for f in (out_log, err_log):
                try:
                    f.unlink()
                except OSError:
                    pass

        results.append(model_rec)

    # Write organized ChatGPT-ready .txt report
    ts = started_at.strftime("%Y-%m-%d_%H%M%S")
    report_path = base_dir / f"benchmark_report_{ts}.txt"
    lines: list[str] = [
        "=" * 92,
        "RELATÓRIO DE BENCHMARK LOCAL-LLM  (AVALIAÇÃO DE QUALIDADE + VELOCIDADE)",
        "=" * 92,
        "",
        "### INSTRUÇÃO PRONTA PARA COLAR NO CHATGPT / AVALIADOR ###",
        "Analise os resultados abaixo de modelos LLM locais executados nos mesmos 5 prompts.",
        "Para cada modelo e cada categoria (Programação, Redação, Raciocínio/Matemática,",
        "Extração Estruturada/JSON e Explicação Técnica), atribua uma nota de 0 a 10.",
        "No final, monte uma tabela Markdown ordenada pelo melhor custo-benefício contendo:",
        "| Rank | Modelo | Tamanho | Nota Prog. | Nota Redação | Nota Raciocínio | Nota JSON | Nota Téc. | Média Geral | Vel. (tok/s) | TTFT (s) | Veredito |",
        "Na categoria 'Redação', penalize o modelo se usar listas, tópicos ou Markdown em vez de texto corrido.",
        "Na categoria 'Extração/JSON', verifique se o JSON é 100% válido e tem exatamente as chaves pedidas.",
        "",
        "=" * 92,
        "AMBIENTE & CONFIGURAÇÃO",
        "=" * 92,
        f"Data:          {started_at.strftime('%Y-%m-%d %H:%M:%S')}",
        f"CPU:           {hw_info.get('cpu_name', 'n/a')} ({threads_gen} gen / {threads_batch} batch threads)",
        f"RAM Total:     {hw_info.get('total_ram_gb', 'n/a')} GB",
        f"GPU:           {hw_info.get('gpu_name', 'n/a')} ({hw_info.get('gpu_type', 'n/a')}, {gpu_vram_gb:.2f} GB VRAM)",
        f"Modo / NGL:    {mode_label} (-ngl {ngl})",
        f"Contexto:      {ctx_size} tokens | MaxTokens/prompt: {max_tokens} | Temp: {temperature}",
        f"Modelos:       {len(results)}",
        "",
        "=" * 92,
        "TABELA RESUMO DE VELOCIDADE & TOKENS",
        "=" * 92,
        f"{'Modelo':<44} | {'Tier':<4} | {'Tam.(MB)':>8} | {'Load':>6} | {'Prompt t/s':>10} | {'Gen t/s':>7} | {'TTFT':>6} | {'Tokens':>6} | Status",
        "-" * 116,
    ]
    for r in results:
        lines.append(
            f"{r['file']:<44} | {r['tier']:<4} | {r['size_mb']:>8.1f} | {r['load_sec']:>5.2f}s | "
            f"{r['avg_prompt_tps']:>10.1f} | {r['avg_gen_tps']:>7.1f} | {r['avg_ttft_sec']:>5.2f}s | "
            f"{r['total_reply_tokens']:>6d} | {r['status']}"
        )
    lines.append("")

    for p_idx, p_obj in enumerate(eval_prompts, start=1):
        lines.extend(
            [
                "=" * 92,
                f"PROMPT {p_idx}/{len(eval_prompts)} — {p_obj['title'].upper()} ({p_obj['id']})",
                "=" * 92,
                f"Critério: {p_obj.get('criterion', '')}",
                "Prompt:",
                p_obj["prompt"],
                "",
            ]
        )
        for r in results:
            if r["status"] != "OK" or p_idx > len(r["prompts"]):
                lines.append(f"--- MODELO: {r['file']} [SEM RESPOSTA / {r['status']}] ---")
                lines.append("")
                continue
            pr = r["prompts"][p_idx - 1]
            lines.extend(
                [
                    "-" * 92,
                    f"MODELO: {r['file']} ({r['tier']}, {r['censorship']}, {r['size_mb']:.1f} MB)",
                    f"MÉTRICAS: prompt={pr['prompt_tokens']} tok ({pr['prompt_tps']:.1f} t/s) | "
                    f"resposta={pr['reply_tokens']} tok ({pr['gen_tps']:.1f} t/s) | "
                    f"TTFT={pr['ttft_sec']:.2f}s | total={pr['total_sec']:.2f}s",
                    "RESPOSTA:",
                    pr["response"],
                    "",
                ]
            )

    report_path.write_text("\n".join(lines), encoding="utf-8")
    log(f"=== Report saved: {report_path} ===")
    return report_path, results


def main() -> int:
    parser = argparse.ArgumentParser(description="5-prompt multi-model LLM benchmark")
    parser.add_argument("--models", required=True, help="Comma-separated GGUF filenames")
    parser.add_argument("--ctx", type=int, default=2048)
    parser.add_argument("--max-tokens", type=int, default=320)
    parser.add_argument("--temp", type=float, default=0.2)
    parser.add_argument("--port", type=int, default=18096)
    parser.add_argument("--ngl", type=int, default=0)
    parser.add_argument("--no-download", action="store_true")
    parser.add_argument("--force-incompatible", action="store_true")
    args = parser.parse_args()

    model_list = [x.strip() for x in args.models.split(",") if x.strip()]
    logical = max(1, os.cpu_count() or 4)
    physical = max(1, logical // 2) if logical >= 2 else logical

    report, results = run_multi_model_benchmark(
        model_files=model_list,
        base_dir=BASE_DIR,
        ngl=args.ngl,
        threads_gen=physical,
        threads_batch=logical,
        ctx_size=args.ctx,
        max_tokens=args.max_tokens,
        temperature=args.temp,
        port_start=args.port,
        allow_download=not args.no_download,
        force_incompatible=args.force_incompatible,
        progress_cb=lambda m: print(m, flush=True),
    )
    ok_count = sum(1 for r in results if r["status"] == "OK")
    print(f"DONE: {ok_count}/{len(results)} model(s) benchmarked -> {report}")
    return 0 if ok_count > 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
