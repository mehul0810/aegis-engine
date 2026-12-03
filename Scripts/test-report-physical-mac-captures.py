"""Exercise the physical-Mac report gate using public-safe synthetic evidence."""

from __future__ import annotations

import csv
from functools import lru_cache
import hashlib
import importlib.util
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest
import zlib

ROOT = Path(__file__).resolve().parents[1]
TOOL = ROOT / "Scripts/report-physical-mac-captures.py"
SPEC = importlib.util.spec_from_file_location("physical_mac_report", TOOL)
assert SPEC is not None and SPEC.loader is not None
reporter = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(reporter)


def _png_chunk(kind: bytes, data: bytes) -> bytes:
    return (struct.pack(">I", len(data)) + kind + data
            + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF))


@lru_cache(maxsize=8)
def _png(width: int, height: int, color: tuple[int, int, int, int], compression_level: int = 6,
         metadata: bytes | None = None) -> bytes:
    compressor = zlib.compressobj(compression_level)
    compressed = bytearray()
    row = b"\0" + bytes(color) * width
    for _ in range(height):
        compressed.extend(compressor.compress(row))
    compressed.extend(compressor.flush())
    header = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    metadata_chunk = _png_chunk(b"tEXt", metadata) if metadata is not None else b""
    return (b"\x89PNG\r\n\x1a\n" + _png_chunk(b"IHDR", header) + metadata_chunk
            + _png_chunk(b"IDAT", bytes(compressed)) + _png_chunk(b"IEND", b""))


@lru_cache(maxsize=8)
def _pixel_sha(width: int, height: int, color: tuple[int, int, int, int]) -> str:
    digest = hashlib.sha256()
    row = bytes(color) * width
    for _ in range(height):
        digest.update(row)
    return digest.hexdigest()


def _write_csv(path: Path, header: list[str], rows: list[list[object]]) -> None:
    with path.open("w", encoding="utf-8", newline="") as handle:
        writer = csv.writer(handle, lineterminator="\n")
        writer.writerow(header)
        writer.writerows(rows)


def make_bundle(parent: Path, profile_name: str = "m1_max_32gb") -> Path:
    profile = reporter.PROFILES[profile_name]
    bundle = parent / f"synthetic-{profile_name}"
    bundle.mkdir()
    internal_size = (3840, 2160) if profile_name == "m1_max_32gb" else (1920, 1080)
    gpu_name = "Apple M1 Max" if profile_name == "m1_max_32gb" else "Apple M1"
    memory = profile["memory_gib"] * (1024 ** 3)
    binary_sha = hashlib.sha256(b"synthetic original fixture executable").hexdigest()

    for index, run_name in enumerate(reporter.RUN_NAMES, start=1):
        run_root = bundle / run_name
        (run_root / "pixels").mkdir(parents=True)
        hardware = {
            "schemaVersion": 1,
            "macOSVersion": "15.6",
            "activeLogicalCPUCount": 8,
            "physicalMemoryBytes": memory,
            "thermalState": "nominal",
            "gpu": {"name": gpu_name, "maximumBufferBytes": 268435456,
                    "recommendedWorkingSetBytes": 20000000000, "unifiedMemory": True},
            "display": {"displayID": 1, "advertisedMaximumFPS": 60, "modeWidthPixels": 3840,
                        "modeHeightPixels": 2160, "modeRefreshHz": 60.0},
        }
        (run_root / "hardware-report.json").write_text(json.dumps(hardware), encoding="utf-8")
        route = {
            "schemaVersion": 1,
            "routeId": "synthetic-crossing-v1",
            "inputSource": "fixed-time-trace",
            "durationSeconds": reporter.WARMUP_SECONDS + reporter.MEASURED_SECONDS,
            "events": [
                {"atSeconds": 0, "buttons": []},
                {"atSeconds": 60, "buttons": ["d"]},
                {"atSeconds": 120, "buttons": []},
                {"atSeconds": 240, "buttons": []},
            ],
        }
        route_bytes = (json.dumps(route, sort_keys=True, separators=(",", ":")) + "\n").encode()
        (run_root / "route.json").write_bytes(route_bytes)
        settings = {"contentVersion": "synthetic-route-v1", "renderMode": profile["output_mode"],
                    "targetFPS": profile["target_fps"], "internalWidth": internal_size[0],
                    "internalHeight": internal_size[1], "outputWidth": 3840, "outputHeight": 2160,
                    "qualityOptions": {"qualityTier": "synthetic-baseline"},
                    "reconstructionSettings": None if profile["output_mode"] == "native" else
                        {"method": "synthetic-spatial-upscale"}}
        settings_bytes = json.dumps(settings, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
        (run_root / "settings.json").write_bytes(settings_bytes)
        internal_png = _png(*internal_size, (18, 86, 140, 255))
        output_png = _png(3840, 2160, (60, 110, 170, 255))
        (run_root / "pixels/internal.png").write_bytes(internal_png)
        (run_root / "pixels/output.png").write_bytes(output_png)

        mode = profile["output_mode"]
        manifest = {
            "schemaVersion": 1,
            "runId": f"synthetic-{profile_name}-{index}",
            "runIndex": index,
            "capturedAtUTC": f"2026-12-03T10:{4 * (index - 1):02d}:00Z",
            "hostProfile": profile_name,
            "machine": {"modelIdentifier": "Synthetic-Mac1,1"},
            "capture": {
                "warmupSeconds": 60,
                "measuredSeconds": 180,
                "targetFPS": profile["target_fps"],
                "outputMode": mode,
                "internalWidth": internal_size[0],
                "internalHeight": internal_size[1],
                "outputWidth": 3840,
                "outputHeight": 2160,
                "reconstructionMethod": None if mode == "native" else "synthetic-spatial-upscale",
                "displayID": 1,
            },
            "captureWindow": {"clock": "host-monotonic-seconds-from-route-start",
                              "startSeconds": 60, "endSeconds": 240},
            "captureEvidence": {"acceptedSubmissions": 3, "callbacksReceived": 3, "callbacksMissing": 0,
                                "invalidTimestamps": 0, "invalidPairs": 0, "segmentBreaks": 0,
                                "excludedSubmissions": 0, "presentationIntervals": 2,
                                "renderedFrames": 3, "offscreenSamples": 2},
            "workload": {"sceneId": "synthetic-street-route-v1", "settingsPath": "settings.json",
                         "settingsSha256": hashlib.sha256(settings_bytes).hexdigest()},
            "source": {"commit": "a" * 40, "buildId": "synthetic-build-1",
                       "binarySha256": binary_sha, "dirtyTree": False, "toolchain": "Swift 6 synthetic"},
            "route": {"routeId": route["routeId"], "tracePath": "route.json",
                      "sha256": hashlib.sha256(route_bytes).hexdigest()},
            "hardwareReportPath": "hardware-report.json",
            "pixelEvidence": {"frameId": 1, "internalPNG": "pixels/internal.png",
                              "outputPNG": "pixels/output.png"},
        }
        (run_root / "run.json").write_text(json.dumps(manifest), encoding="utf-8")
        frame_header = reporter.CSV_HEADERS["rendered-frames.csv"]
        frame_rows = []
        for frame_id, elapsed, shade in ((1, 60.05, "18"), (2, 150.05, "19"), (3, 239.95, "20")):
            frame_rows.append([
                frame_id, elapsed, 3.5 + frame_id / 10, 4.5 + frame_id / 10,
                internal_size[0], internal_size[1], 3840, 2160,
                hashlib.sha256((internal_png + shade.encode())).hexdigest(),
                hashlib.sha256((output_png + shade.encode())).hexdigest(),
            ])
        # Store canonical row-major RGBA pixel hashes, independent of PNG compression or metadata.
        frame_rows[0][-2] = _pixel_sha(*internal_size, (18, 86, 140, 255))
        frame_rows[0][-1] = _pixel_sha(3840, 2160, (60, 110, 170, 255))
        _write_csv(run_root / "rendered-frames.csv", frame_header, frame_rows)
        _write_csv(run_root / "presentations.csv", reporter.CSV_HEADERS["presentations.csv"], [
            [1, 1, 60.05], [2, 2, 150.05], [3, 3, 239.95],
        ])
        _write_csv(run_root / "offscreen.csv", reporter.CSV_HEADERS["offscreen.csv"],
                   [[1, 0.01, 2.0, 3.0], [2, 0.02, 2.1, 3.2]])
        resource_samples = []
        for offset in range(reporter.MEASURED_SECONDS + 1):
            elapsed = reporter.WARMUP_SECONDS + offset
            process = 1_000_000_000 + (200_000_000 if offset == 90 else offset * 500_000)
            metal = 800_000_000 + offset * 1_000_000
            thermal = "fair" if offset == 90 else "nominal"
            resource_samples.append([offset + 1, elapsed, process, metal, thermal])
        _write_csv(run_root / "resource-samples.csv", reporter.CSV_HEADERS["resource-samples.csv"], resource_samples)
    return bundle


class PhysicalMacReportTests(unittest.TestCase):
    def test_native_m1_max_report_keeps_three_measurement_lanes_separate(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            report = reporter.build_report(make_bundle(Path(directory), "m1_max_32gb"))
        self.assertEqual(report["evidenceStatus"], "complete")
        self.assertEqual(report["performanceTargets"]["status"], "unverified")
        self.assertTrue(report["protocol"]["routeStartsMustNotOverlap"])
        self.assertEqual(report["target"]["targetFPS"], 60)
        self.assertEqual(report["target"]["outputMode"], "native")
        run = report["runs"][0]
        self.assertEqual(run["samples"]["offscreen"], 2)
        self.assertEqual(run["samples"]["rendered"], 3)
        self.assertEqual(run["samples"]["presented"], 3)
        self.assertEqual(run["memoryHighWaterBytes"]["processPhysicalFootprint"], 1_200_000_000)
        self.assertEqual(run["memoryHighWaterBytes"]["metalAllocation"], 980_000_000)
        self.assertEqual(run["memoryHighWaterBytes"]["metalAllocation"], 980_000_000)
        self.assertEqual(run["thermal"], {"start": "nominal", "highest": "fair", "finish": "nominal"})
        self.assertEqual(run["pixelEvidence"]["output"]["width"], 3840)

    def test_base_m1_target_is_separate_reconstructed_4k_at_30fps(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            report = reporter.build_report(make_bundle(Path(directory), "base_m1_8gb"))
        target = report["target"]
        self.assertEqual(target["targetFPS"], 30)
        self.assertEqual(target["outputMode"], "reconstructed")
        self.assertEqual(target["internalPixels"], {"width": 1920, "height": 1080})
        self.assertEqual(target["outputPixels"], {"width": 3840, "height": 2160})
        self.assertEqual(target["reconstructionMethod"], "synthetic-spatial-upscale")

    def test_reporter_detects_repeated_presented_frame_ids(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            path = bundle / "run-01/presentations.csv"
            with path.open("a", encoding="utf-8") as handle:
                handle.write("4,3,240.0\n")
            manifest_path = bundle / "run-01/run.json"
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            manifest["captureEvidence"]["acceptedSubmissions"] = 4
            manifest["captureEvidence"]["callbacksReceived"] = 4
            manifest["captureEvidence"]["presentationIntervals"] = 3
            manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
            report = reporter.build_report(bundle)
        self.assertEqual(report["runs"][0]["repeatedFramePresentations"], 1)
        self.assertEqual(report["runs"][0]["consecutiveIdenticalOutputPixels"], 1)

    def test_missing_callback_accounting_fails_the_bundle(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            manifest_path = bundle / "run-01/run.json"
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            manifest["captureEvidence"]["callbacksReceived"] = 2
            manifest["captureEvidence"]["callbacksMissing"] = 1
            manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
            with self.assertRaisesRegex(reporter.BundleError, "callbacksMissing must be zero"):
                reporter.build_report(bundle)

    def test_missing_cpu_or_gpu_sample_fails_the_bundle(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            path = bundle / "run-02/rendered-frames.csv"
            lines = path.read_text(encoding="utf-8").splitlines()
            lines[1] = lines[1].replace(",4.6,", ",,")
            path.write_text("\n".join(lines) + "\n", encoding="utf-8")
            with self.assertRaisesRegex(reporter.BundleError, "missing or extra fields"):
                reporter.build_report(bundle)

    def test_missing_rendered_frame_record_is_rejected(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            path = bundle / "run-01/rendered-frames.csv"
            lines = path.read_text(encoding="utf-8").splitlines()
            path.write_text("\n".join([lines[0], lines[1], lines[3]]) + "\n", encoding="utf-8")
            with self.assertRaisesRegex(reporter.BundleError, "frame IDs must be contiguous"):
                reporter.build_report(bundle)

    def test_presentation_cannot_precede_its_rendered_frame(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            path = bundle / "run-01/presentations.csv"
            rows = path.read_text(encoding="utf-8").splitlines()
            rows[1] = "1,1,60.04"
            path.write_text("\n".join(rows) + "\n", encoding="utf-8")
            with self.assertRaisesRegex(reporter.BundleError, "must not precede"):
                reporter.build_report(bundle)

    def test_empty_settings_document_is_rejected(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            settings_path = bundle / "run-01/settings.json"
            settings_path.write_text("{}", encoding="utf-8")
            manifest_path = bundle / "run-01/run.json"
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            manifest["workload"]["settingsSha256"] = hashlib.sha256(b"{}").hexdigest()
            manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
            with self.assertRaisesRegex(reporter.BundleError, "settings missing required fields"):
                reporter.build_report(bundle)

    def test_unrepresentably_large_json_number_is_a_bundle_error(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            manifest_path = bundle / "run-01/run.json"
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            manifest["captureWindow"]["startSeconds"] = int("9" * 4000)
            manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
            with self.assertRaisesRegex(reporter.BundleError, "finite number"):
                reporter.build_report(bundle)

    def test_capture_display_must_match_hardware_report_display(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            manifest_path = bundle / "run-01/run.json"
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            manifest["capture"]["displayID"] = 2
            manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
            with self.assertRaisesRegex(reporter.BundleError, "must match the display"):
                reporter.build_report(bundle)

    def test_route_or_build_drift_across_warm_captures_fails(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            path = bundle / "run-03/run.json"
            manifest = json.loads(path.read_text(encoding="utf-8"))
            manifest["source"]["buildId"] = "synthetic-build-2"
            path.write_text(json.dumps(manifest), encoding="utf-8")
            with self.assertRaisesRegex(reporter.BundleError, "share identical source evidence"):
                reporter.build_report(bundle)

    def test_same_time_overlapping_or_out_of_order_runs_are_rejected(self) -> None:
        for stamp in ("2026-12-03T10:00:00+00:00", "2026-12-03T10:03:59.999999Z",
                      "2026-12-03T09:59:59Z"):
            with self.subTest(stamp=stamp), tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
                bundle = make_bundle(Path(directory))
                run = bundle / "run-02/run.json"
                manifest = json.loads(run.read_text(encoding="utf-8"))
                manifest["capturedAtUTC"] = stamp
                run.write_text(json.dumps(manifest), encoding="utf-8")
                with self.assertRaisesRegex(reporter.BundleError, "overlap or are out of order"):
                    reporter.build_report(bundle)

    def test_json_settings_with_invalid_unicode_has_a_controlled_rejection(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            settings_path = bundle / "run-01/settings.json"
            settings = json.loads(settings_path.read_text(encoding="utf-8"))
            settings["qualityOptions"]["label"] = "\ud800"
            settings_path.write_text(json.dumps(settings, ensure_ascii=True), encoding="utf-8")
            result = subprocess.run([sys.executable, str(TOOL), str(bundle)], capture_output=True,
                                    text=True, check=False)
            self.assertEqual(result.returncode, 2)
            self.assertIn("Capture bundle rejected: settings.json", result.stderr)
            self.assertNotIn("Traceback", result.stderr)

    def test_runs_must_share_hardware_display_and_scene_settings(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            hardware_path = bundle / "run-03/hardware-report.json"
            hardware = json.loads(hardware_path.read_text(encoding="utf-8"))
            hardware["macOSVersion"] = "15.7"
            hardware_path.write_text(json.dumps(hardware), encoding="utf-8")
            with self.assertRaisesRegex(reporter.BundleError, "share identical macOSVersion"):
                reporter.build_report(bundle)

    def test_runs_must_share_hashed_scene_and_render_settings(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            settings_path = bundle / "run-02/settings.json"
            settings = json.loads(settings_path.read_text(encoding="utf-8"))
            settings["qualityTier"] = "synthetic-lower"
            settings_bytes = json.dumps(settings, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()
            settings_path.write_bytes(settings_bytes)
            manifest_path = bundle / "run-02/run.json"
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            manifest["workload"]["settingsSha256"] = hashlib.sha256(settings_bytes).hexdigest()
            manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
            with self.assertRaisesRegex(reporter.BundleError, "share identical workload"):
                reporter.build_report(bundle)

    def test_truncated_png_is_rejected_even_when_it_has_an_ihdr(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            path = bundle / "run-01/pixels/output.png"
            path.write_bytes(path.read_bytes()[:24])
            with self.assertRaisesRegex(reporter.BundleError, "truncated PNG chunk"):
                reporter.build_report(bundle)

    def test_pixel_hash_is_independent_of_png_compression_and_metadata(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            path = bundle / "run-01/pixels/output.png"
            original = path.read_bytes()
            path.write_bytes(_png(3840, 2160, (60, 110, 170, 255), compression_level=1,
                                  metadata=b"Comment\0alternate PNG encoding"))
            self.assertNotEqual(original, path.read_bytes())
            report = reporter.build_report(bundle)
        self.assertEqual(report["evidenceStatus"], "complete")

    def test_deeply_nested_json_is_rejected_with_bundle_error(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            route_path = bundle / "run-01/route.json"
            route_path.write_text("[" * 70 + "0" + "]" * 70, encoding="utf-8")
            manifest_path = bundle / "run-01/run.json"
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            manifest["route"]["sha256"] = hashlib.sha256(route_path.read_bytes()).hexdigest()
            manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
            with self.assertRaisesRegex(reporter.BundleError, "nesting exceeds"):
                reporter.build_report(bundle)

    def test_native_output_cannot_claim_a_smaller_internal_render(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            path = bundle / "run-01/run.json"
            manifest = json.loads(path.read_text(encoding="utf-8"))
            manifest["capture"]["internalWidth"] = 1920
            path.write_text(json.dumps(manifest), encoding="utf-8")
            with self.assertRaisesRegex(reporter.BundleError, "native 4K capture"):
                reporter.build_report(bundle)

    def test_cli_emits_machine_readable_report_and_refuses_overwrite(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            report_path = Path(directory) / "report.json"
            command = [sys.executable, str(TOOL), str(bundle), "--output", str(report_path)]
            first = subprocess.run(command, capture_output=True, text=True, check=False)
            self.assertEqual(first.returncode, 0, first.stderr)
            self.assertEqual(json.loads(first.stdout)["performanceTargets"]["status"], "unverified")
            self.assertTrue(report_path.is_file())
            second = subprocess.run(command, capture_output=True, text=True, check=False)
            self.assertEqual(second.returncode, 2)
            self.assertIn("File exists", second.stderr)

    def test_metric_schema_is_valid_json_and_requires_core_identity(self) -> None:
        schema = json.loads((ROOT / "Documentation/development/physical-mac-capture.schema.json").read_text())
        self.assertEqual(schema["properties"]["schemaVersion"]["const"], 1)
        self.assertIn("source", schema["required"])
        self.assertIn("route", schema["required"])
        self.assertIn("pixelEvidence", schema["required"])
        self.assertIn("captureWindow", schema["required"])
        self.assertIn("captureEvidence", schema["required"])
        self.assertIn("workload", schema["required"])


if __name__ == "__main__":
    unittest.main()
