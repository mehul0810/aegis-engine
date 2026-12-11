#!/usr/bin/env python3
"""Run and validate the bounded synthetic shadow image reference."""

from __future__ import annotations

import hashlib
import json
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

PREFIX = "Shadow image evidence: "
FIXTURE_ID = "street-directional-shadow-quality-synthetic-v1"
REVISION = re.compile(r"[0-9a-f]{40}")
BASE_IMAGES = [
    "edge-off.ppm", "edge-hard.ppm", "edge-filtered.ppm",
    "tire-off.ppm", "tire-hard.ppm", "tire-filtered.ppm",
    "doorway-off.ppm", "doorway-hard.ppm", "doorway-filtered.ppm",
]
IMAGE_NAMES = BASE_IMAGES + [
    f"motion-{index:02d}-{kind}.ppm"
    for index in range(17) for kind in ("hard", "filtered")
]
POSITIVE_MARKERS = (
    "Filtered edge:",
    "Near-contact hard/filtered drops:",
    "Synthetic vehicle tire vicinity:",
    "Synthetic room doorway:",
    "Shadow image quality checks passed.",
)
NEGATIVE_MARKERS = (
    "Contact, excessive-bias, and outside-volume controls passed.",
    "Narrow doorway hard/filtered drops:",
    "Local point-light contribution remains independent of directional shadowing.",
)


class EvidenceError(ValueError):
    pass


def validate_control_output(output: str) -> None:
    for marker in POSITIVE_MARKERS + NEGATIVE_MARKERS:
        if marker not in output:
            raise EvidenceError(f"shadow check omitted required control: {marker}")


def validate_manifest(manifest: dict) -> None:
    expected = {
        "version": 1,
        "content": "original synthetic offscreen fixtures",
        "pixelEncoding": "RGB8 sRGB PPM",
        "edgePixels": [256, 256],
        "tirePixels": [512, 512],
        "doorwayPixels": [256, 256],
        "shadowMap": [512, 512],
        "filteredMaximumRadiusTexels": 1,
        "motionFrames": 17,
        "motionPixels": [256, 256],
        "motionStepMeters": 0.01,
        "edgeRadiusMeters": 8,
        "doorwayRadiusMeters": 24,
    }
    for key, value in expected.items():
        if manifest.get(key) != value:
            raise EvidenceError(f"unexpected shadow fixture field: {key}")


def ppm_dimensions(data: bytes) -> tuple[int, int]:
    lines = data.split(b"\n", 3)
    if len(lines) != 4 or lines[0] != b"P6" or lines[2] != b"255":
        raise EvidenceError("malformed RGB8 PPM evidence")
    match = re.fullmatch(rb"([0-9]+) ([0-9]+)", lines[1])
    if match is None:
        raise EvidenceError("malformed PPM dimensions")
    width, height = (int(part) for part in match.groups())
    if len(lines[3]) != width * height * 3:
        raise EvidenceError("PPM payload length does not match its dimensions")
    return width, height


def build_packet(directory: Path, revision: str, output: str) -> dict:
    if REVISION.fullmatch(revision) is None:
        raise EvidenceError("engine revision must be a 40-character lowercase SHA")
    validate_control_output(output)
    manifest_path = directory / "manifest.json"
    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise EvidenceError("shadow fixture manifest is missing or invalid") from error
    validate_manifest(manifest)

    expected_names = set(IMAGE_NAMES) | {"manifest.json"}
    actual_names = {path.name for path in directory.iterdir()}
    if actual_names != expected_names:
        raise EvidenceError("shadow image evidence file set is incomplete or unexpected")
    files = []
    for name in IMAGE_NAMES:
        data = (directory / name).read_bytes()
        side = 512 if name.startswith("tire-") else 256
        if ppm_dimensions(data) != (side, side):
            raise EvidenceError(f"unexpected image dimensions: {name}")
        files.append({"name": name, "bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()})
    canonical_files = json.dumps(files, sort_keys=True, separators=(",", ":")).encode("utf-8")
    canonical_manifest = json.dumps(manifest, allow_nan=False, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return {
        "schemaVersion": 1,
        "engineRevision": revision,
        "fixtureID": FIXTURE_ID,
        "fixtureSHA256": hashlib.sha256(canonical_manifest).hexdigest(),
        "result": "passed",
        "qualificationScope": "synthetic_shadow_image_quality_only",
        "imageEvidence": {
            "fileCount": len(files),
            "filesSHA256": hashlib.sha256(canonical_files).hexdigest(),
            "files": files,
        },
        "positiveControls": {
            "partialFilteredEdge": True,
            "nearContactShadowRetained": True,
            "syntheticTireContactShadow": True,
            "roomDoorwayShadowRetained": True,
        },
        "negativeControls": {
            "excessiveReceiverBiasClearsContactShadow": True,
            "outsideVolumeRemainsUnshadowed": True,
            "narrowDoorwayClearSidePreserved": True,
            "localPointLightUnaffectedByDirectionalShadow": True,
        },
    }


class EvidenceValidationTests(unittest.TestCase):
    def test_accepts_fixed_fixture_manifest(self):
        validate_manifest({
            "version": 1, "content": "original synthetic offscreen fixtures", "pixelEncoding": "RGB8 sRGB PPM",
            "edgePixels": [256, 256], "tirePixels": [512, 512], "doorwayPixels": [256, 256],
            "shadowMap": [512, 512], "filteredMaximumRadiusTexels": 1, "motionFrames": 17,
            "motionPixels": [256, 256], "motionStepMeters": 0.01, "edgeRadiusMeters": 8,
            "doorwayRadiusMeters": 24,
        })

    def test_rejects_changed_fixture_resolution(self):
        manifest = {
            "version": 1, "content": "original synthetic offscreen fixtures", "pixelEncoding": "RGB8 sRGB PPM",
            "edgePixels": [256, 256], "tirePixels": [512, 512], "doorwayPixels": [256, 256],
            "shadowMap": [512, 512], "filteredMaximumRadiusTexels": 1, "motionFrames": 17,
            "motionPixels": [256, 256], "motionStepMeters": 0.01, "edgeRadiusMeters": 8,
            "doorwayRadiusMeters": 24,
        }
        manifest["edgePixels"] = [64, 64]
        with self.assertRaisesRegex(EvidenceError, "edgePixels"):
            validate_manifest(manifest)

    def test_validates_ppm_dimensions_and_payload(self):
        self.assertEqual(ppm_dimensions(b"P6\n1 1\n255\n\x10\x20\x30"), (1, 1))
        with self.assertRaisesRegex(EvidenceError, "payload length"):
            ppm_dimensions(b"P6\n1 1\n255\n\x10\x20")

    def test_rejects_missing_negative_control_receipt(self):
        output = "\n".join(POSITIVE_MARKERS + NEGATIVE_MARKERS[:-1])
        with self.assertRaisesRegex(EvidenceError, "point-light contribution"):
            validate_control_output(output)


def run_benchmark(executable: Path, revision: str) -> int:
    if REVISION.fullmatch(revision) is None:
        raise SystemExit("engine revision must be a 40-character lowercase SHA")
    with tempfile.TemporaryDirectory(prefix="aegis-shadow-image-") as temporary:
        directory = Path(temporary)
        completed = subprocess.run(
            [str(executable), "--shadow-image-check", "--evidence-dir", str(directory)],
            capture_output=True, text=True, check=False,
        )
        if completed.stdout:
            print(completed.stdout, end="")
        if completed.stderr:
            print(completed.stderr, end="", file=sys.stderr)
        if completed.returncode != 0:
            return completed.returncode
        try:
            packet = build_packet(directory, revision, completed.stdout)
        except EvidenceError as error:
            raise SystemExit(f"Shadow image evidence: {error}") from error
        print(PREFIX + json.dumps(packet, allow_nan=False, sort_keys=True, separators=(",", ":")))
    return 0


if __name__ == "__main__":
    if len(sys.argv) == 2 and sys.argv[1] == "--self-test":
        result = unittest.TextTestRunner(verbosity=2).run(
            unittest.defaultTestLoader.loadTestsFromTestCase(EvidenceValidationTests)
        )
        raise SystemExit(0 if result.wasSuccessful() else 1)
    if len(sys.argv) != 3:
        raise SystemExit(f"Usage: {Path(sys.argv[0]).name} AEGIS_BENCHMARK ENGINE_REVISION | --self-test")
    raise SystemExit(run_benchmark(Path(sys.argv[1]), sys.argv[2]))
