#!/bin/bash
# Run with the directory containing the release products. Set BLENDER and/or
# USD_PYTHON to explicit executable paths to include those synthetic fixtures.
set -u

if [[ $# -ne 1 ]]; then
    echo "Usage: bash Scripts/run-asset-regressions.sh RELEASE_BIN_DIR" >&2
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
    "$BLENDER" --version &&
        python3 "$scripts/test-blender-rig-export.py" "$BLENDER" "$products/aegis-demo"
}

usd_compile() {
    # The USD fixture uses Python assertions for its output and refusal checks.
    unset PYTHONOPTIMIZE
    "$USD_PYTHON" -c 'import platform; from pxr import Usd; print("Python", platform.python_version(), "OpenUSD", Usd.GetVersion())' &&
        "$USD_PYTHON" "$scripts/test-usd-skel-compiler.py" "$products/aegis-demo"
}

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
