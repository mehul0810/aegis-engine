#!/usr/bin/env python3
"""Compile the repository's Metal shader sources without requiring a GPU device."""

from __future__ import annotations

import argparse
import re
import subprocess
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SHADER_ROOT = ROOT / "Shaders"


def component_compiler() -> Path | None:
    result = subprocess.run(
        ["xcodebuild", "-showComponent", "MetalToolchain"],
        check=False,
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        return None
    match = re.search(r"^Toolchain Search Path:\s*(.+)$", result.stdout, re.MULTILINE)
    if match is None:
        return None
    candidate = Path(match.group(1).strip()) / "Metal.xctoolchain" / "usr" / "bin" / "metal"
    return candidate if candidate.is_file() else None


def compile_sources(compiler: Path, sources: list[Path]) -> tuple[bool, str]:
    with tempfile.TemporaryDirectory(prefix="aegis-metal-shaders-") as temporary:
        root = Path(temporary)
        module_cache = root / "module-cache"
        module_cache.mkdir()
        for source in sources:
            name = source.relative_to(SHADER_ROOT).as_posix().replace("/", "-") + ".air"
            output = root / name
            result = subprocess.run(
                [
                    str(compiler),
                    f"-fmodules-cache-path={module_cache}",
                    "-c",
                    str(source),
                    "-o",
                    str(output),
                ],
                check=False,
                capture_output=True,
                text=True,
            )
            if result.returncode != 0:
                detail = result.stderr.strip() or result.stdout.strip() or f"exit {result.returncode}"
                return False, f"{source.relative_to(ROOT)}: {detail}"
    return True, ""


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--metal-compiler",
        type=Path,
        help="Use this Metal compiler binary instead of resolving it through xcrun.",
    )
    args = parser.parse_args()

    sources = sorted(SHADER_ROOT.rglob("*.metal"))
    if not sources:
        raise SystemExit("No Metal shader sources were found.")

    if args.metal_compiler is not None:
        compiler = args.metal_compiler.expanduser().resolve()
        if not compiler.is_file():
            raise SystemExit(f"Metal compiler does not exist: {compiler}")
        success, detail = compile_sources(compiler, sources)
        if not success:
            raise SystemExit(detail)
        print(f"Compiled {len(sources)} Metal shader sources with {compiler}")
        return

    located = subprocess.run(
        ["xcrun", "--sdk", "macosx", "--find", "metal"],
        check=False,
        capture_output=True,
        text=True,
    )
    if located.returncode != 0 or not located.stdout.strip():
        raise SystemExit(f"xcrun could not locate the Metal compiler: {located.stderr.strip()}")
    compiler = Path(located.stdout.strip())
    success, detail = compile_sources(compiler, sources)
    if success:
        print(f"Compiled {len(sources)} Metal shader sources with {compiler}")
        return

    if "missing Metal Toolchain" in detail:
        installed = component_compiler()
        if installed is not None and installed != compiler:
            success, fallback_detail = compile_sources(installed, sources)
            if success:
                print(f"Compiled {len(sources)} Metal shader sources with installed component {installed}")
                return
            detail = fallback_detail
    raise SystemExit(detail)


if __name__ == "__main__":
    main()
