#!/bin/bash
# Repository checks shared by GitHub Actions and local checkouts. SwiftPM
# reads manifests only. Compiling the engine requires the local Mac suite.
set -euo pipefail
cd "$(dirname "$0")/.."
export PYTHONDONTWRITEBYTECODE=1
unset PYTHONOPTIMIZE
swift --version
python3 - <<'PYTHON'
import re
from pathlib import Path

version = Path("VERSION").read_text(encoding="utf-8")
if re.fullmatch(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\n", version) is None:
    raise SystemExit("VERSION must be one MAJOR.MINOR.PATCH line followed by a newline")
heading = f"## {version.strip()} "
if not any(line.startswith(heading) or line == heading.rstrip()
           for line in Path("CHANGELOG.md").read_text(encoding="utf-8").splitlines()):
    raise SystemExit("CHANGELOG.md must contain a heading for VERSION")
PYTHON

python3 Scripts/test-security-policy.py
python3 Scripts/check-security-policy.py
python3 Scripts/test-capabilities.py
python3 Scripts/test-adrs.py
python3 Scripts/validate-adrs.py
python3 Scripts/test-repository-ownership.py
python3 Scripts/test-repository-ownership-regressions.py
python3 Scripts/test-clean-room-consumer.py
python3 Scripts/test-compare-offscreen-benchmarks.py
python3 Scripts/test-analyze-frame-intervals.py
python3 Scripts/test-report-physical-mac-captures.py
python3 Scripts/test-physical-mac-frame-ledger.py
python3 Scripts/test-parser-corpus-runner.py
python3 Scripts/test-validation-lab.py
python3 Scripts/test-evaluate-presented-session.py
python3 Scripts/test-qualification-report.py
python3 Scripts/test-courtyard-quality.py
python3 Scripts/test-shadow-image-reference.py --self-test
python3 Scripts/test-scene-snapshot-lod-technique-evidence.py --self-test
python3 Scripts/test-asset-regression-tool-versions.py
python3 Scripts/test-verify-macos.py
