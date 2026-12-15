#!/bin/bash
# Run with the directory containing the release products. Set BLENDER and/or
# USD_PYTHON to explicit executable paths to include those synthetic fixtures.
set -u

matrix=false
if [[ ${1:-} == --matrix ]]; then
    matrix=true
    shift
fi
if [[ $# -ne 1 ]]; then
    echo "Usage: bash Scripts/run-asset-regressions.sh [--matrix] RELEASE_BIN_DIR" >&2
    exit 2
fi

scripts=$(cd "$(dirname "$0")" && pwd) || exit 1
products=$1
status=0

run_fixture() {
    local name=$1
    local TIMEFORMAT="$name elapsed %3R s"
    shift
    echo "RUN $name"
    if { time "$@"; }; then
        echo "PASS $name"
    else
        echo "FAIL $name"
        status=1
    fi
}

asset_report() {
    python3 --version &&
        python3 "$scripts/test-asset-pipeline-report.py" "$products/aegis-benchmark"
}

blender_export() {
    local version_output line version
    if ! version_output=$("$BLENDER" --version 2>&1); then
        echo "FAIL blender-rig-export: could not read the Blender version" >&2
        return 1
    fi
    while IFS= read -r line; do
        case "$line" in
            Blender\ *) version=${line#Blender }; break ;;
        esac
    done <<< "$version_output"
    if [[ ! "${version:-}" =~ ^5[.]3[.][0-9]+$ ]]; then
        echo "FAIL blender-rig-export: expected Blender 5.3.x, found ${version:-unknown}" >&2
        return 1
    fi
    if [[ $matrix == true && $version != 5.3.0 ]]; then
        echo "FAIL blender-rig-export: matrix requires Blender 5.3.0, found $version" >&2
        return 1
    fi
    echo "TOOL blender=$version"
    python3 "$scripts/test-blender-rig-export.py" "$BLENDER" "$products/aegis-demo"
}

usd_compile() {
    # The USD fixture uses Python assertions for its output and refusal checks.
    unset PYTHONOPTIMIZE
    if ! "$USD_PYTHON" -c '
import platform
from pxr import Usd

expected = (0, 26, 8)
version = Usd.GetVersion()
if version != expected:
    print(f"UNSUPPORTED OpenUSD {version}; expected 26.08")
    raise SystemExit(1)
print(f"TOOL usd=26.08 python={platform.python_version()}")
'; then
        echo "FAIL usd-skel-compiler: expected OpenUSD 26.08 with pxr available" >&2
        return 1
    fi
    "$USD_PYTHON" "$scripts/test-usd-skel-compiler.py" "$products/aegis-demo"
}

unset PYTHONOPTIMIZE
if [[ $matrix == true ]]; then
    echo "MATRIX Blender 5.3.0 / OpenUSD 26.08"
    if [[ -z ${BLENDER:-} || -z ${USD_PYTHON:-} ]]; then
        echo "FAIL incomplete matrix: both BLENDER and USD_PYTHON are required" >&2
        status=1
    fi
fi
run_fixture asset-report asset_report
if [[ -n "${BLENDER:-}" ]]; then
    run_fixture blender-rig-export blender_export
else
    echo "SKIP blender-rig-export (BLENDER path not supplied)"
fi
if [[ -n "${USD_PYTHON:-}" ]]; then
    run_fixture usd-skel-compiler usd_compile
else
    echo "SKIP usd-skel-compiler (USD_PYTHON path not supplied)"
fi
exit "$status"
