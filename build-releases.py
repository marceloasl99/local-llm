#!/usr/bin/env python3
"""Build self-contained release .zip bundles for Windows, Linux (Ubuntu 24.04 x64), and macOS (arm64)."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import posixpath
import re
import shutil
import stat
import sys
import tarfile
import urllib.request
import zipfile
from pathlib import Path
from typing import Any

ROOT_DIR = Path(__file__).resolve().parent
GITHUB_RELEASES_API = "https://api.github.com/repos/ggml-org/llama.cpp/releases"

SHARED_FILES = (
    "tui.py",
    "model_benchmark.py",
    "models_catalog.json",
    "requirements.txt",
    "memoria.md",
    "system_prompt.example.md",
    "LICENSE",
)

WINDOWS_FILES = (
    "run.bat",
    "download-runtime.ps1",
    "download-models.ps1",
    "benchmark-hardware.ps1",
    "README.md",
)

LINUX_SCRIPTS = (
    "install.sh",
    "run.sh",
    "download-runtime.sh",
    "download-models.sh",
    "benchmark-hardware.sh",
)

MACOS_SCRIPTS = (
    "run.sh",
    "download-runtime.sh",
    "download-models.sh",
    "benchmark-hardware.sh",
)


def _fetch_json(url: str) -> Any:
    req = urllib.request.Request(
        url,
        headers={
            "User-Agent": "local-llm-release-builder",
            "Accept": "application/vnd.github+json",
        },
    )
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.loads(resp.read().decode("utf-8", errors="replace"))


def _resolve_release(tag: str | None) -> dict[str, Any]:
    if tag:
        print(f"Fetching llama.cpp release {tag}...")
        return _fetch_json(f"{GITHUB_RELEASES_API}/tags/{tag}")
    print("Querying latest ggml-org/llama.cpp release with prebuilt binaries...")
    releases = _fetch_json(f"{GITHUB_RELEASES_API}?per_page=10")
    pat = re.compile(r"^llama-b\d+-bin-ubuntu-x64\.tar\.gz$")
    for rel in releases:
        if rel.get("draft"):
            continue
        if any(pat.match(a.get("name", "")) for a in (rel.get("assets") or [])):
            return rel
    raise RuntimeError("Could not find a recent llama.cpp release with binary assets.")


def _find_asset(release: dict[str, Any], pattern: str) -> dict[str, Any]:
    rx = re.compile(pattern)
    for asset in release.get("assets") or []:
        if rx.match(asset.get("name", "")):
            return asset
    raise RuntimeError(f"Asset matching /{pattern}/ not found in release {release.get('tag_name')}.")


def _download_asset(asset: dict[str, Any], cache_dir: Path) -> Path:
    cache_dir.mkdir(parents=True, exist_ok=True)
    name = asset["name"]
    dest = cache_dir / name
    expected = int(asset.get("size") or 0)
    if dest.is_file() and (expected == 0 or dest.stat().st_size == expected):
        print(f"  [CACHE] {name} ({dest.stat().st_size / 1048576:.1f} MB)")
        return dest

    url = asset["browser_download_url"]
    print(f"  [DOWN]  {name} ({expected / 1048576:.1f} MB)...")
    tmp = dest.with_suffix(dest.suffix + ".part")
    req = urllib.request.Request(url, headers={"User-Agent": "local-llm-release-builder"})
    with urllib.request.urlopen(req, timeout=180) as resp, open(tmp, "wb") as out:
        shutil.copyfileobj(resp, out, length=1024 * 1024)
    tmp.replace(dest)
    print(f"  [ OK ]  Downloaded {name} ({dest.stat().st_size / 1048576:.1f} MB)")
    return dest


def _make_unix_zipinfo(arcname: str, mode: int) -> zipfile.ZipInfo:
    zi = zipfile.ZipInfo(arcname)
    zi.create_system = 3  # Unix (preserves POSIX permissions & symlinks on unzip)
    zi.compress_type = zipfile.ZIP_DEFLATED
    zi.external_attr = (mode & 0xFFFF) << 16
    return zi


def add_file_to_zip(
    zf: zipfile.ZipFile,
    src: Path,
    arcname: str,
    mode: int = 0o644,
    force_lf: bool = False,
) -> None:
    data = src.read_bytes()
    if force_lf:
        data = data.replace(b"\r\n", b"\n").replace(b"\r", b"\n")
    zi = _make_unix_zipinfo(arcname, stat.S_IFREG | mode)
    zf.writestr(zi, data)


def add_local_dir_to_zip(zf: zipfile.ZipFile, src_dir: Path, prefix: str) -> int:
    count = 0
    for path in sorted(src_dir.rglob("*")):
        if not path.is_file():
            continue
        rel = path.relative_to(src_dir).as_posix()
        arcname = f"{prefix}/{rel}"
        is_exec = path.suffix.lower() in (".exe", ".bat", ".cmd") or path.name == "llama-server"
        mode = 0o755 if is_exec else 0o644
        add_file_to_zip(zf, path, arcname, mode=mode)
        count += 1
    return count


def add_tarball_runtime_to_zip(
    zf: zipfile.ZipFile,
    tarball_path: Path,
    dest_prefix: str,
    include_metal_anywhere: bool = False,
) -> int:
    count = 0
    seen_arcs: set[str] = set()
    with tarfile.open(tarball_path, "r:gz") as tf:
        members = tf.getmembers()
        server_member = next(
            (m for m in members if m.isfile() and posixpath.basename(m.name) == "llama-server"),
            None,
        )
        if server_member is None:
            raise RuntimeError(f"llama-server not found inside {tarball_path.name}")

        norm_server = posixpath.normpath(server_member.name.lstrip("./"))
        base_dir = posixpath.dirname(norm_server)
        if base_dir == ".":
            base_dir = ""

        for m in members:
            norm_name = posixpath.normpath(m.name.lstrip("./"))
            if m.isdir():
                continue

            rel: str | None = None
            if not base_dir:
                rel = norm_name
            elif norm_name.startswith(base_dir + "/"):
                rel = norm_name[len(base_dir) + 1 :]
            elif include_metal_anywhere and norm_name.endswith(".metal"):
                rel = posixpath.basename(norm_name)

            if not rel or rel.startswith(".."):
                continue

            arcname = f"{dest_prefix}/{rel}"
            if arcname in seen_arcs:
                continue

            if m.issym():
                zi = _make_unix_zipinfo(arcname, stat.S_IFLNK | 0o777)
                zi.compress_type = zipfile.ZIP_STORED
                zf.writestr(zi, m.linkname.encode("utf-8"))
                seen_arcs.add(arcname)
                count += 1
            elif m.isfile():
                fobj = tf.extractfile(m)
                if fobj is None:
                    continue
                data = fobj.read()
                bname = posixpath.basename(rel)
                if bname == "llama-server" or bname.startswith("llama-") or (m.mode & 0o111):
                    perm = 0o755
                else:
                    perm = 0o644
                zi = _make_unix_zipinfo(arcname, stat.S_IFREG | perm)
                zf.writestr(zi, data)
                seen_arcs.add(arcname)
                count += 1
    return count


def add_win_zip_runtime_to_zip(zf: zipfile.ZipFile, src_zip: Path, dest_prefix: str) -> int:
    count = 0
    with zipfile.ZipFile(src_zip, "r") as rzf:
        names = [n for n in rzf.namelist() if not n.endswith("/")]
        server_name = next((n for n in names if posixpath.basename(n).lower() == "llama-server.exe"), None)
        if not server_name:
            raise RuntimeError(f"llama-server.exe not found inside {src_zip.name}")
        base_dir = posixpath.dirname(server_name)
        for name in names:
            if base_dir and not name.startswith(base_dir + "/"):
                continue
            rel = name[len(base_dir) + 1 :] if base_dir else name
            arcname = f"{dest_prefix}/{rel}"
            data = rzf.read(name)
            mode = 0o755 if rel.lower().endswith(".exe") else 0o644
            zi = _make_unix_zipinfo(arcname, stat.S_IFREG | mode)
            zf.writestr(zi, data)
            count += 1
    return count


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def build_windows(out_dir: Path, release: dict[str, Any] | None, cache_dir: Path, include_runtimes: bool) -> Path:
    top = "local-llm-windows-x64"
    zip_path = out_dir / f"{top}.zip"
    print(f"\n=== Building {zip_path.name} ===")
    with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
        for fname in SHARED_FILES + WINDOWS_FILES:
            src = ROOT_DIR / fname
            if not src.is_file():
                raise RuntimeError(f"Missing required Windows file: {src}")
            mode = 0o755 if fname.endswith(".bat") else 0o644
            add_file_to_zip(zf, src, f"{top}/{fname}", mode=mode, force_lf=False)

        if include_runtimes:
            for folder, asset_pat in (
                ("runtime-cpu", r"^llama-b\d+-bin-win-cpu-x64\.zip$"),
                ("runtime-vulkan", r"^llama-b\d+-bin-win-vulkan-x64\.zip$"),
            ):
                local_dir = ROOT_DIR / folder
                if (local_dir / "llama-server.exe").is_file():
                    n = add_local_dir_to_zip(zf, local_dir, f"{top}/{folder}")
                    print(f"  [LOCAL] {folder}: {n} files")
                else:
                    assert release is not None
                    asset = _find_asset(release, asset_pat)
                    dl = _download_asset(asset, cache_dir)
                    n = add_win_zip_runtime_to_zip(zf, dl, f"{top}/{folder}")
                    print(f"  [PACK]  {folder}: {n} files")
    print(f"[ OK ] {zip_path.name} ({zip_path.stat().st_size / 1048576:.1f} MB)")
    return zip_path


def build_linux(out_dir: Path, release: dict[str, Any] | None, cache_dir: Path, include_runtimes: bool) -> Path:
    top = "local-llm-linux-ubuntu2404-x64"
    zip_path = out_dir / f"{top}.zip"
    print(f"\n=== Building {zip_path.name} ===")
    with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
        for fname in LINUX_SCRIPTS:
            add_file_to_zip(zf, ROOT_DIR / "linux" / fname, f"{top}/{fname}", mode=0o755, force_lf=True)
        for fname in SHARED_FILES:
            add_file_to_zip(zf, ROOT_DIR / fname, f"{top}/{fname}", mode=0o644, force_lf=False)
        add_file_to_zip(zf, ROOT_DIR / "linux" / "README.md", f"{top}/README.md", mode=0o644, force_lf=True)

        if include_runtimes:
            assert release is not None
            for folder, asset_pat in (
                ("runtime-cpu", r"^llama-b\d+-bin-ubuntu-x64\.tar\.gz$"),
                ("runtime-vulkan", r"^llama-b\d+-bin-ubuntu-vulkan-x64\.tar\.gz$"),
            ):
                asset = _find_asset(release, asset_pat)
                dl = _download_asset(asset, cache_dir)
                n = add_tarball_runtime_to_zip(zf, dl, f"{top}/{folder}")
                print(f"  [PACK]  {folder}: {n} entries")
    print(f"[ OK ] {zip_path.name} ({zip_path.stat().st_size / 1048576:.1f} MB)")
    return zip_path


def build_macos(out_dir: Path, release: dict[str, Any] | None, cache_dir: Path, include_runtimes: bool) -> Path:
    top = "local-llm-macos-arm64"
    zip_path = out_dir / f"{top}.zip"
    print(f"\n=== Building {zip_path.name} ===")
    with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
        for fname in MACOS_SCRIPTS:
            add_file_to_zip(zf, ROOT_DIR / "macos" / fname, f"{top}/{fname}", mode=0o755, force_lf=True)
        for fname in SHARED_FILES:
            add_file_to_zip(zf, ROOT_DIR / fname, f"{top}/{fname}", mode=0o644, force_lf=False)
        add_file_to_zip(zf, ROOT_DIR / "macos" / "README.md", f"{top}/README.md", mode=0o644, force_lf=True)

        if include_runtimes:
            assert release is not None
            asset = _find_asset(release, r"^llama-b\d+-bin-macos-arm64\.tar\.gz$")
            dl = _download_asset(asset, cache_dir)
            n = add_tarball_runtime_to_zip(zf, dl, f"{top}/runtime-metal", include_metal_anywhere=True)
            print(f"  [PACK]  runtime-metal: {n} entries")
    print(f"[ OK ] {zip_path.name} ({zip_path.stat().st_size / 1048576:.1f} MB)")
    return zip_path


def main() -> int:
    parser = argparse.ArgumentParser(description="Build Windows, Linux (Ubuntu 24.04), and macOS .zip bundles.")
    parser.add_argument("--output", default=str(ROOT_DIR / "dist"), help="Output directory (default: ./dist)")
    parser.add_argument("--tag", default=None, help="Specific ggml-org/llama.cpp release tag (e.g. b13723)")
    parser.add_argument("--no-runtimes", action="store_true", help="Create lightweight script-only .zip bundles")
    parser.add_argument("--cache-dir", default=None, help="Cache directory for downloaded release archives")
    parser.add_argument("--keep-cache", action="store_true", help="Keep downloaded archive cache after build")
    args = parser.parse_args()

    out_dir = Path(args.output).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    cache_dir = Path(args.cache_dir).resolve() if args.cache_dir else (out_dir / ".cache")
    include_runtimes = not args.no_runtimes

    release = _resolve_release(args.tag) if include_runtimes else None
    if release:
        print(f"Using llama.cpp release: {release['tag_name']}")

    built = [
        build_windows(out_dir, release, cache_dir, include_runtimes),
        build_linux(out_dir, release, cache_dir, include_runtimes),
        build_macos(out_dir, release, cache_dir, include_runtimes),
    ]

    sums_path = out_dir / "SHA256SUMS.txt"
    sum_lines = [f"{sha256_file(p)}  {p.name}" for p in built]
    sums_path.write_text("\n".join(sum_lines) + "\n", encoding="utf-8")
    print(f"\n=== Checksums saved: {sums_path} ===")
    for line in sum_lines:
        print(f"  {line}")

    if cache_dir.is_dir() and not args.keep_cache and not args.cache_dir:
        shutil.rmtree(cache_dir, ignore_errors=True)
        print("Cleaned temporary download cache.")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
