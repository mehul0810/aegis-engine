"""Exercise the physical-Mac report gate using public-safe synthetic evidence."""

from __future__ import annotations

import csv
from datetime import datetime, timedelta, timezone
from functools import lru_cache
import hashlib
import importlib.util
import json
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zlib

ROOT = Path(__file__).resolve().parents[1]
TOOL = ROOT / "Scripts/report-physical-mac-captures.py"
PRODUCER = ROOT / "Scripts/produce-physical-mac-frame-ledger.py"
FRAME_EVENT_FIXTURE = ROOT / "Tests/Fixtures/PhysicalMacFrameLedger/synthetic-events.jsonl"
ADAPTIVE_FRAME_EVENT_FIXTURE = ROOT / "Tests/Fixtures/PhysicalMacFrameLedger/synthetic-adaptive-events.jsonl"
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


def make_bundle(parent: Path, profile_name: str = "m1_max_32gb", hardware_report_version: int = 1) -> Path:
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
            "schemaVersion": hardware_report_version,
            "macOSVersion": "15.6",
            "activeLogicalCPUCount": 8,
            "physicalMemoryBytes": memory,
            "thermalState": "nominal",
            "gpu": {"name": gpu_name, "maximumBufferBytes": 268435456,
                    "recommendedWorkingSetBytes": 20000000000, "unifiedMemory": True,
                    **({"supportsMetal4Family": True, "supportsMetal4FXSpatial": False,
                        "supportsMetal4FXTemporal": True} if hardware_report_version == 2 else {})},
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


def make_reconstructed_m1_max_4k60(bundle: Path) -> None:
    """Turn the synthetic M1 Max bundle into the normalized adaptive-candidate target."""
    for run_name in reporter.RUN_NAMES:
        run_root = bundle / run_name
        settings_path = run_root / "settings.json"
        settings = json.loads(settings_path.read_text(encoding="utf-8"))
        settings["renderMode"] = "reconstructed"
        settings["internalWidth"] = 2560
        settings["internalHeight"] = 1440
        settings["reconstructionSettings"] = {"method": "synthetic-spatial-upscale"}
        settings_bytes = json.dumps(settings, sort_keys=True, separators=(",", ":"),
                                    ensure_ascii=False).encode("utf-8")
        settings_path.write_bytes(settings_bytes)

        internal_png = _png(2560, 1440, (18, 86, 140, 255))
        (run_root / "pixels/internal.png").write_bytes(internal_png)
        with (run_root / "rendered-frames.csv").open(encoding="utf-8", newline="") as handle:
            rows = list(csv.DictReader(handle))
        for row in rows:
            row["internal_width"] = "2560"
            row["internal_height"] = "1440"
        rows[0]["internal_pixel_sha256"] = _pixel_sha(2560, 1440, (18, 86, 140, 255))
        _write_csv(run_root / "rendered-frames.csv", reporter.CSV_HEADERS["rendered-frames.csv"],
                   [[row[key] for key in reporter.CSV_HEADERS["rendered-frames.csv"]] for row in rows])

        manifest_path = run_root / "run.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        manifest["capture"]["outputMode"] = "reconstructed"
        manifest["capture"]["internalWidth"] = 2560
        manifest["capture"]["internalHeight"] = 1440
        manifest["capture"]["reconstructionMethod"] = "synthetic-spatial-upscale"
        manifest["workload"]["settingsSha256"] = hashlib.sha256(settings_bytes).hexdigest()
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")


def add_frame_ledger(bundle: Path, evidence_scope: str = "physical",
                     run_names: tuple[str, ...] = reporter.RUN_NAMES) -> None:
    """Attach a bounded synthetic ledger fixture matching each run's report inputs."""
    for run_name in run_names:
        run_root = bundle / run_name
        ledger_root = run_root / "frame-ledger"
        ledger_root.mkdir()
        for filename in ("rendered-frames.csv", "presentations.csv"):
            (ledger_root / filename).write_bytes((run_root / filename).read_bytes())
        with (ledger_root / "rendered-frames.csv").open(encoding="utf-8", newline="") as handle:
            rendered_rows = list(csv.DictReader(handle))
        with (ledger_root / "presentations.csv").open(encoding="utf-8", newline="") as handle:
            presentation_rows = list(csv.DictReader(handle))
        route_digests = {
            int(row["frame_id"]): hashlib.sha256(f"synthetic-route-frame-{row['frame_id']}".encode()).hexdigest()
            for row in rendered_rows
        }
        identities = [["render", row["frame_id"], row["frame_id"], route_digests[int(row["frame_id"])] ]
                      for row in rendered_rows]
        identities.extend([
            ["presentation", row["presentation_id"], row["frame_id"], route_digests[int(row["frame_id"])] ]
            for row in presentation_rows
        ])
        _write_csv(ledger_root / "route-frame-identities.csv", reporter.CSV_HEADERS["route-frame-identities.csv"],
                   identities)

        manifest_path = run_root / "run.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        manifest["frameLedgerPath"] = "frame-ledger"
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        capture = manifest["capture"]
        capture_evidence = manifest["captureEvidence"]
        repeated = sum(
            left["frame_id"] == right["frame_id"]
            for left, right in zip(presentation_rows, presentation_rows[1:])
        )
        ledger_counts = {
            "acceptedSubmissions": capture_evidence["acceptedSubmissions"],
            "excludedSubmissions": capture_evidence["excludedSubmissions"],
            "invalidTimestamps": capture_evidence["invalidTimestamps"],
            "invalidPairs": capture_evidence["invalidPairs"],
            "segmentBreaks": capture_evidence["segmentBreaks"],
            "offscreenSamples": capture_evidence["offscreenSamples"],
            "renderedFrames": len(rendered_rows),
            "presentationRequests": capture_evidence["acceptedSubmissions"],
            "callbacksReceived": capture_evidence["callbacksReceived"],
            "callbacksJoined": len(presentation_rows),
            "callbacksMissing": capture_evidence["callbacksMissing"],
            "callbackReceiptOrderDisorderCount": 0,
            "presentations": len(presentation_rows),
            "repeatedFramePresentations": repeated,
        }
        hardware_path = run_root / manifest["hardwareReportPath"]
        outputs = {
            "renderedFrames": "rendered-frames.csv",
            "presentations": "presentations.csv",
            "routeFrameIdentities": "route-frame-identities.csv",
        }
        evidence = {
            "schemaVersion": 1,
            "inputSha256": hashlib.sha256(manifest["runId"].encode()).hexdigest(),
            "evidenceScope": evidence_scope,
            "hostProfile": manifest["hostProfile"],
            "source": {key: manifest["source"][key] for key in ("commit", "buildId", "binarySha256", "toolchain")},
            "hardwareReportSha256": hashlib.sha256(hardware_path.read_bytes()).hexdigest(),
            "routeSha256": manifest["route"]["sha256"],
            "workloadSha256": manifest["workload"]["settingsSha256"],
            "protocol": {"warmupSeconds": 60, "measuredSeconds": 180},
            "target": {key: capture[key] for key in (
                "targetFPS", "outputMode", "internalWidth", "internalHeight", "outputWidth", "outputHeight")},
            "clockDomains": reporter.FRAME_LEDGER_CLOCK_DOMAINS,
            "window": {"startSeconds": 60, "endSeconds": 240},
            "counts": ledger_counts,
            "diagnostics": [],
            "captureEvidenceComplete": True,
            "performanceTargets": "unverified",
            "outputSha256": {
                key: hashlib.sha256((ledger_root / filename).read_bytes()).hexdigest()
                for key, filename in outputs.items()
            },
        }
        evidence_path = ledger_root / "producer-evidence.json"
        evidence_path.write_text(
            json.dumps(evidence, sort_keys=True, separators=(",", ":"), ensure_ascii=False) + "\n",
            encoding="utf-8",
        )


def add_produced_frame_ledger(bundle: Path) -> None:
    """Run the actual JSONL producer against the synthetic fixture for each bundle run."""
    fixture_events = [json.loads(line) for line in FRAME_EVENT_FIXTURE.read_text(encoding="utf-8").splitlines()]
    for index, run_name in enumerate(reporter.RUN_NAMES):
        run_root = bundle / run_name
        manifest_path = run_root / "run.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        capture = manifest["capture"]

        # The fixture exercises physical-profile dimensions and reporter wiring only. Its generated
        # reports remain synthetic test artifacts and do not establish real host measurements.
        events = [dict(event) for event in fixture_events]
        header = events[0]
        header["evidenceScope"] = "physical"
        header["hostProfile"] = manifest["hostProfile"]
        header["source"] = {key: manifest["source"][key]
                            for key in ("commit", "buildId", "binarySha256", "toolchain")}
        header["hardwareReportSha256"] = hashlib.sha256(
            (run_root / manifest["hardwareReportPath"]).read_bytes()).hexdigest()
        header["routeSha256"] = manifest["route"]["sha256"]
        header["workloadSha256"] = manifest["workload"]["settingsSha256"]
        header["target"] = {key: capture[key] for key in (
            "targetFPS", "outputMode", "internalWidth", "internalHeight", "outputWidth", "outputHeight")}

        with (run_root / "rendered-frames.csv").open(encoding="utf-8", newline="") as handle:
            frame_one = next(row for row in csv.DictReader(handle) if row["frame_id"] == "1")
        for event in events[1:]:
            if event["type"] in {"render", "repeat"}:
                event["drawableWidth"] = capture["outputWidth"]
                event["drawableHeight"] = capture["outputHeight"]
            if event["type"] == "render":
                event["internalWidth"] = capture["internalWidth"]
                event["internalHeight"] = capture["internalHeight"]
                event["outputWidth"] = capture["outputWidth"]
                event["outputHeight"] = capture["outputHeight"]
                # Shift the synthetic host clock without changing durations or pixels.
                for key in ("cpuStartSeconds", "cpuEndSeconds"):
                    event[key] += index / 1024
                if event["frameId"] == 1:
                    event["internalPixelSha256"] = frame_one["internal_pixel_sha256"]
                    event["outputPixelSha256"] = frame_one["output_pixel_sha256"]

        event_path = run_root / "synthetic-frame-events.jsonl"
        event_path.write_text("".join(json.dumps(event, sort_keys=True, separators=(",", ":")) + "\n"
                                        for event in events), encoding="utf-8")
        ledger_root = run_root / "frame-ledger"
        produced = subprocess.run([sys.executable, "-B", str(PRODUCER), str(event_path), str(ledger_root)],
                                  capture_output=True, text=True, check=False)
        if produced.returncode != 0:
            raise AssertionError(f"frame-ledger producer failed: {produced.stderr}")

        producer_evidence = json.loads((ledger_root / "producer-evidence.json").read_text(encoding="utf-8"))
        counts = producer_evidence["counts"]
        manifest["frameLedgerPath"] = "frame-ledger"
        manifest["captureEvidence"].update({
            "acceptedSubmissions": counts["acceptedSubmissions"],
            "callbacksReceived": counts["callbacksReceived"],
            "callbacksMissing": counts["callbacksMissing"],
            "presentationIntervals": counts["presentations"] - 1,
            "renderedFrames": counts["renderedFrames"],
            "offscreenSamples": counts["offscreenSamples"],
        })
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        (run_root / "offscreen.csv").unlink()


def resource_fixture_events(events: list[dict]) -> list[dict]:
    """One measured frame per second and a final tier switch in a synthetic run."""
    first, _, last = [event for event in events if event.get("type") == "render"]
    samples = [event for event in events if event.get("type") == "visualSample"]
    renders, callbacks = [], []
    for number in range(1, 181):
        second = number + 59
        frame = dict(last if number == 180 else first)
        frame.update(frameId=number, routeFrameId=f"route-{100 + number}", presentationToken=f"present-{number}",
                     elapsedSeconds=second, cpuStartSeconds=second + 40, cpuEndSeconds=second + 40.004,
                     gpuStartSeconds=second, gpuEndSeconds=second + 0.003)
        if number == 2:
            frame["cpuStartSeconds"] -= 0.03
        if 1 < number < 180:
            frame["transitionReason"] = None
        renders.append(frame)
        callbacks.append(dict(type="presented", callbackId=f"callback-{number}", observedIndex=number,
                              presentationToken=frame["presentationToken"], presentedAtSeconds=second + 0.05))
    samples[-1].update(frameId=180, routeFrameId="route-280", presentationToken="present-180")
    summary = dict(events[-1], acceptedSubmissions=180, callbacksReceived=180,
                   presentationRequests=180, renderedFrames=180)
    return [events[0], *renders, *callbacks, *samples, summary]


def add_adaptive_produced_frame_ledger(bundle: Path, *,
                                       run_names: tuple[str, ...] = reporter.RUN_NAMES,
                                       reuse_capture_id: bool = False, bind_resources: bool = False) -> None:
    """Attach bounded v2 ledgers and sparse post-completion samples to adaptive runs."""
    fixture_events = json.loads(ADAPTIVE_FRAME_EVENT_FIXTURE.read_text(encoding="utf-8")) \
        if ADAPTIVE_FRAME_EVENT_FIXTURE.suffix == ".json" else [
            json.loads(line) for line in ADAPTIVE_FRAME_EVENT_FIXTURE.read_text(encoding="utf-8").splitlines()
        ]
    # The fixture contains a post-window sample at 244.5 seconds. Leave
    # enough room between route starts for the declared drain to finish.
    for run_name in reporter.RUN_NAMES:
        manifest_path = bundle / run_name / "run.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        manifest["capturedAtUTC"] = f"2026-12-03T10:{5 * reporter.RUN_NAMES.index(run_name):02d}:00Z"
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
    for run_name in run_names:
        run_root = bundle / run_name
        manifest_path = run_root / "run.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        capture = manifest["capture"]
        capture.update({"targetFPS": 60, "outputMode": "reconstructed", "internalWidth": 2560,
                        "internalHeight": 1440, "outputWidth": 3840, "outputHeight": 2160,
                        "reconstructionMethod": "qualified-metalfx-v1"})
        settings = {"contentVersion": "synthetic-route-v1", "renderMode": "reconstructed",
                    "targetFPS": 60, "internalWidth": 2560, "internalHeight": 1440,
                    "outputWidth": 3840, "outputHeight": 2160,
                    "qualityOptions": {"qualityTier": "synthetic-baseline"},
                    "reconstructionSettings": {"method": "qualified-metalfx-v1"}}
        settings_bytes = json.dumps(settings, sort_keys=True, separators=(",", ":"),
                                    ensure_ascii=False).encode("utf-8")
        (run_root / manifest["workload"]["settingsPath"]).write_bytes(settings_bytes)
        manifest["workload"]["settingsSha256"] = hashlib.sha256(settings_bytes).hexdigest()

        capture_id = ("00000000-0000-4000-8000-000000000093" if reuse_capture_id else
                      f"00000000-0000-4000-8000-0000000000{reporter.RUN_NAMES.index(run_name) + 1:02d}")
        events = json.loads(json.dumps(fixture_events))
        if bind_resources:
            events = resource_fixture_events(events)
        header = events[0]
        header.update({
            "evidenceScope": "physical",
            "hostProfile": manifest["hostProfile"],
            "captureId": capture_id,
            "source": {key: manifest["source"][key]
                       for key in ("commit", "buildId", "binarySha256", "toolchain")},
            "hardwareReportSha256": hashlib.sha256(
                (run_root / manifest["hardwareReportPath"]).read_bytes()).hexdigest(),
            "routeSha256": manifest["route"]["sha256"],
            "workloadSha256": manifest["workload"]["settingsSha256"],
            "target": {key: capture[key] for key in
                       ("targetFPS", "outputMode", "outputWidth", "outputHeight", "reconstructionMethod")},
        })
        sample_dimensions = {
            "visual-quality": ((2560, 1440), (18, 86, 140, 255)),
            "visual-balanced": ((1920, 1080), (72, 126, 174, 255)),
        }
        sample_root = run_root / "pixels/visual-samples"
        sample_root.mkdir(parents=True, exist_ok=True)
        for event in events[1:]:
            if event["type"] == "render":
                event["outputMode"] = capture["outputMode"]
                event["reconstructionMethod"] = capture["reconstructionMethod"]
                event["gpuCompletedAtRouteSeconds"] = event["elapsedSeconds"] + 0.02
                event["internalPixelSha256"] = None
                event["outputPixelSha256"] = None
            elif event["type"] == "visualSample":
                event["captureId"] = capture_id
                dimensions, color = sample_dimensions[event["sampleId"]]
                output_color = (60, 110, 170, 255)
                event["internalPixelSha256"] = _pixel_sha(*dimensions, color)
                event["outputPixelSha256"] = _pixel_sha(3840, 2160, output_color)
                sample_root.joinpath(f"{event['sampleId']}.internal.png").write_bytes(
                    _png(*dimensions, color))
                sample_root.joinpath(f"{event['sampleId']}.output.png").write_bytes(
                    _png(3840, 2160, output_color))

        first_sample = "visual-quality"
        manifest["pixelEvidence"] = {
            "frameId": 1,
            "internalPNG": f"pixels/visual-samples/{first_sample}.internal.png",
            "outputPNG": f"pixels/visual-samples/{first_sample}.output.png",
        }
        event_path = run_root / "synthetic-adaptive-frame-events.jsonl"
        event_path.write_text("".join(
            json.dumps(event, sort_keys=True, separators=(",", ":"), ensure_ascii=False) + "\n"
            for event in events), encoding="utf-8")
        ledger_root = run_root / "frame-ledger"
        produced = subprocess.run([sys.executable, "-B", str(PRODUCER), str(event_path), str(ledger_root)],
                                  capture_output=True, text=True, check=False)
        if produced.returncode != 0:
            raise AssertionError(f"adaptive frame-ledger producer failed: {produced.stderr}")

        producer_evidence = json.loads((ledger_root / "producer-evidence.json").read_text(encoding="utf-8"))
        if bind_resources:
            csv_path = run_root / "resource-samples.csv"
            _write_csv(csv_path, reporter.CSV_HEADERS[csv_path.name],
                       [[i, i + 59.001, (900000 if i == 90 else 500000) + manifest["runIndex"], 500, "nominal"] for i in range(1, 181)])
            binding = {"schemaVersion": 1, "inputSha256": producer_evidence["inputSha256"],
                       "resourceSamplesSha256": hashlib.sha256(csv_path.read_bytes()).hexdigest(),
                       "frames": [{"frameId": i, "routeFrameIdSha256": hashlib.sha256(
                           f"route-{100+i}".encode()).hexdigest()} for i in range(1, 181)]}
            (run_root / "resource-binding.json").write_text(json.dumps(binding), encoding="utf-8")
        counts = producer_evidence["counts"]
        manifest["frameLedgerPath"] = "frame-ledger"
        manifest["captureEvidence"].update({
            "acceptedSubmissions": counts["acceptedSubmissions"],
            "callbacksReceived": counts["callbacksReceived"],
            "callbacksMissing": counts["callbacksMissing"],
            "invalidTimestamps": counts["invalidTimestamps"],
            "invalidPairs": counts["invalidPairs"],
            "segmentBreaks": counts["segmentBreaks"],
            "excludedSubmissions": counts["excludedSubmissions"],
            "presentationIntervals": counts["presentations"] - 1,
            "renderedFrames": counts["renderedFrames"],
            "offscreenSamples": counts["offscreenSamples"],
        })
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        offscreen_path = run_root / "offscreen.csv"
        if offscreen_path.exists():
            offscreen_path.unlink()


def make_profile(report: dict[str, object], evidence_scope: str = "synthetic") -> dict[str, object]:
    run = report["runs"][0]  # type: ignore[index]
    source = report["source"]  # type: ignore[index]
    profile: dict[str, object] = {
        "schemaVersion": 1,
        "evidenceScope": evidence_scope,
        "profileId": report["hostProfile"],  # type: ignore[index]
        "profileVersion": 1,
        "acceptedBy": "Synthetic fixture reviewer",
        "acceptedAtUTC": "2026-12-03T09:30:00Z",
        "frozenAtUTC": "2026-12-03T09:45:00Z",
        "baseline": {"reportSha256": "b" * 64, "description": "Synthetic-only fixture baseline.",
                     "observedThroughUTC": "2026-12-03T09:15:00Z"},
        "target": {
            "hostProfile": report["hostProfile"],  # type: ignore[index]
            "source": {key: source[key] for key in ("commit", "buildId", "binarySha256", "toolchain")},  # type: ignore[index]
            "route": dict(report["route"]),  # type: ignore[arg-type,index]
            "workload": dict(report["workload"]),  # type: ignore[arg-type,index]
            "renderTarget": dict(report["target"]),  # type: ignore[arg-type,index]
            "protocol": dict(report["protocol"]),  # type: ignore[arg-type,index]
        },
        "budgets": {
            "renderCPUms": {key: run["timingMs"]["renderCPU"][key] for key in ("p95", "p99", "max")},  # type: ignore[index]
            "renderGPUms": {key: run["timingMs"]["renderGPU"][key] for key in ("p95", "p99", "max")},  # type: ignore[index]
            "presentationIntervalMs": {key: run["timingMs"]["presentationInterval"][key]
                                       for key in ("p95", "p99", "max")},  # type: ignore[index]
            "minimumObservedPresentationFPS": run["observedDistinctPresentedFrameFPS"],  # type: ignore[index]
            "hitches": {"overTargetBudget": run["hitches"]["overTargetBudget"],
                        "overOneAndHalfTargetBudget": run["hitches"]["overOneAndHalfTargetBudget"]},  # type: ignore[index]
            "memoryBytes": {"processPhysicalFootprint": run["memoryHighWaterBytes"]["processPhysicalFootprint"],
                            "metalAllocation": run["memoryHighWaterBytes"]["metalAllocation"]},  # type: ignore[index]
            "maximumThermalState": run["thermal"]["highest"],  # type: ignore[index]
        },
        "visualReview": {"criteriaId": "synthetic-pixel-review-v1"},
    }
    canonical = json.dumps(profile, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    profile["profileSha256"] = hashlib.sha256(canonical).hexdigest()
    return profile


def refresh_profile_digest(profile: dict[str, object]) -> None:
    digest_payload = {key: value for key, value in profile.items() if key != "profileSha256"}
    profile["profileSha256"] = hashlib.sha256(
        json.dumps(digest_payload, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    ).hexdigest()


def write_profile(path: Path, profile: dict[str, object]) -> None:
    path.write_text(json.dumps(profile, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def add_visual_reviews(bundle: Path, report: dict[str, object], profile: dict[str, object],
                       runs: tuple[int, ...] = (1, 2, 3), decision: str = "pass") -> None:
    for index in runs:
        run = report["runs"][index - 1]  # type: ignore[index]
        captured = datetime.fromisoformat(run["capturedAtUTC"].replace("Z", "+00:00"))  # type: ignore[index]
        reviewed = captured + timedelta(minutes=5)
        common = {
            "profileId": profile["profileId"],
            "profileVersion": profile["profileVersion"],
            "profileSha256": profile["profileSha256"],
            "runId": run["runId"],  # type: ignore[index]
            "criteriaId": profile["visualReview"]["criteriaId"],  # type: ignore[index]
            "reviewer": "Synthetic fixture reviewer",
            "reviewedAtUTC": reviewed.astimezone(timezone.utc).isoformat().replace("+00:00", "Z"),
        }
        if run.get("frameLedgerEvidence", {}).get("schemaVersion") == 2:  # type: ignore[union-attr]
            review = {
                "schemaVersion": 2,
                **common,
                "samples": [{
                    "sampleId": sample["sampleId"],
                    "frameId": sample["frameId"],
                    "internalTierId": sample["internalTierId"],
                    "outputPixelSha256": sample["outputPixelSha256"],
                    "decision": decision,
                } for sample in run["visualSamples"]],  # type: ignore[index]
            }
        else:
            review = {
                "schemaVersion": 1,
                **common,
                "outputPixelSha256": run["pixelEvidence"]["output"]["pixelSha256"],  # type: ignore[index]
                "decision": decision,
            }
        run_name = f"run-{index:02d}"
        (bundle / run_name / "visual-review.json").write_text(json.dumps(review), encoding="utf-8")


def make_adaptive_profile(report: dict[str, object], *, evidence_scope: str = "synthetic",
                          profile_id: str = "m1_max_32gb_adaptive_4k60") -> dict[str, object]:
    profile = make_profile(report, evidence_scope=evidence_scope)
    profile["profileId"] = profile_id
    target = profile["target"]
    assert isinstance(target, dict)
    target["renderTarget"] = dict(report["target"])  # type: ignore[arg-type]
    if profile_id == "m1_max_32gb_8gib_game_footprint":
        budgets = profile["budgets"]
        assert isinstance(budgets, dict)
        memory = budgets["memoryBytes"]
        assert isinstance(memory, dict)
        memory["processPhysicalFootprint"] = 8 * 1024 ** 3
    refresh_profile_digest(profile)
    return profile


def refresh_ledger_output_hash(ledger_root: Path, evidence_key: str, file_name: str) -> None:
    evidence_path = ledger_root / "producer-evidence.json"
    evidence = json.loads(evidence_path.read_text(encoding="utf-8"))
    evidence["outputSha256"][evidence_key] = hashlib.sha256((ledger_root / file_name).read_bytes()).hexdigest()
    evidence_path.write_text(json.dumps(evidence, sort_keys=True, separators=(",", ":")) + "\n",
                             encoding="utf-8")


def write_run_cadence(run_root: Path, callback_fps: int, rendered_fps: int) -> None:
    """Write bounded regular callback samples and independently paced rendered frame IDs."""
    if callback_fps < rendered_fps or callback_fps % rendered_fps != 0:
        raise ValueError("callback_fps must be an integer multiple of rendered_fps")
    manifest_path = run_root / "run.json"
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    capture = manifest["capture"]
    with (run_root / "rendered-frames.csv").open(encoding="utf-8", newline="") as handle:
        original = list(csv.DictReader(handle))
    first = original[0]
    measured_seconds = reporter.MEASURED_SECONDS
    window_start = reporter.WARMUP_SECONDS
    rendered_count = rendered_fps * measured_seconds + 1
    callback_count = callback_fps * measured_seconds + 1

    with (run_root / "rendered-frames.csv").open("w", encoding="utf-8", newline="") as handle:
        writer = csv.writer(handle, lineterminator="\n")
        writer.writerow(reporter.CSV_HEADERS["rendered-frames.csv"])
        for offset in range(rendered_count):
            frame_id = offset + 1
            writer.writerow([
                frame_id, f"{window_start + offset / rendered_fps:.9f}", 3.6, 4.6,
                capture["internalWidth"], capture["internalHeight"],
                capture["outputWidth"], capture["outputHeight"],
                first["internal_pixel_sha256"], first["output_pixel_sha256"],
            ])

    with (run_root / "presentations.csv").open("w", encoding="utf-8", newline="") as handle:
        writer = csv.writer(handle, lineterminator="\n")
        writer.writerow(reporter.CSV_HEADERS["presentations.csv"])
        for offset in range(callback_count):
            frame_id = min((offset * rendered_fps) // callback_fps + 1, rendered_count)
            writer.writerow([offset + 1, frame_id, f"{window_start + offset / callback_fps:.9f}"])

    evidence = manifest["captureEvidence"]
    evidence["acceptedSubmissions"] = callback_count
    evidence["callbacksReceived"] = callback_count
    evidence["presentationIntervals"] = callback_count - 1
    evidence["renderedFrames"] = rendered_count
    manifest_path.write_text(json.dumps(manifest), encoding="utf-8")


def make_fixed_input(parent: Path, *, split_surface: bool = False) -> Path:
    """Exercise the real v1 producer. All host and event declarations here are synthetic."""
    root = make_bundle(parent) / "run-01"
    manifest = json.loads((root / "run.json").read_bytes())
    manifest["hostProfile"] = "current_device"
    manifest["source"]["buildId"] = "streamed-sector-native-sdr-readback-v2"
    manifest["machine"]["modelIdentifier"] = "MacBookPro18,2"
    manifest["frameLedgerPath"] = "frame-ledger"
    dimensions = {"internalWidth": 32, "internalHeight": 24, "outputWidth": 32, "outputHeight": 24}
    manifest["capture"].update(dimensions)
    settings = json.loads((root / "settings.json").read_bytes())
    settings.update(dimensions)
    settings["qualityOptions"].update(sampleFrameID=180, sampleRouteFrameID=3780)
    encoded = json.dumps(settings, sort_keys=True, separators=(",", ":")).encode()
    (root / "settings.json").write_bytes(encoded)
    manifest["workload"]["settingsSha256"] = hashlib.sha256(encoded).hexdigest()
    for key in ("captureEvidence", "pixelEvidence"):
        del manifest[key]
    (root / "run-input.json").write_text(json.dumps(manifest))
    (root / "run.json").unlink()
    (root / "offscreen.csv").unlink()
    pixels = root / "pixels/visual-samples"
    pixels.mkdir()
    color = (61, 120, 210, 255)
    output_color = (120, 30, 211, 255) if split_surface else color
    for kind, rgba in (("internal", color), ("output", output_color)):
        (pixels / f"fixed-180.{kind}.png").write_bytes(_png(32, 24, rgba))
    header, render, *_, summary = [json.loads(line) for line in FRAME_EVENT_FIXTURE.read_text().splitlines()]
    header.update(hostProfile="current_device", evidenceScope="physical",
                  source={k: v for k, v in manifest["source"].items() if k != "dirtyTree"},
                  routeSha256=manifest["route"]["sha256"], workloadSha256=manifest["workload"]["settingsSha256"],
                  hardwareReportSha256=hashlib.sha256((root / "hardware-report.json").read_bytes()).hexdigest(),
                  target=dict(dimensions, outputMode="native", targetFPS=60))
    render.update(dimensions, drawableWidth=32, drawableHeight=24,
                  internalPixelSha256=_pixel_sha(32, 24, color), outputPixelSha256=_pixel_sha(32, 24, output_color))
    events = root / "capture-events.jsonl"
    with events.open("w") as stream:
        print(json.dumps(header), file=stream)
        for i in range(10800):
            elapsed = 60 + i / 60
            token = f"p-{i}"
            print(json.dumps(dict(render, frameId=i+1, routeFrameId=f"route-{3601+i}", presentationToken=token,
                                  elapsedSeconds=elapsed, cpuStartSeconds=elapsed, cpuEndSeconds=elapsed+0.004,
                                  gpuStartSeconds=elapsed, gpuEndSeconds=elapsed+0.003)), file=stream)
            print(json.dumps(dict(type="presented", presentationToken=token, callbackId=f"c-{i}",
                                  observedIndex=i+1, presentedAtSeconds=elapsed+0.01)), file=stream)
        summary.update(acceptedSubmissions=10800, presentationRequests=10800, callbacksReceived=10800, renderedFrames=10800)
        print(json.dumps(summary), file=stream)
    subprocess.run([sys.executable, "-B", str(PRODUCER), str(events), str(root / "frame-ledger")],
                   check=True, stdout=subprocess.DEVNULL)
    csv = root / "resource-samples.csv"
    _write_csv(csv, reporter.CSV_HEADERS[csv.name], [[i+1, 60.001+i, 500000, 500, "nominal"] for i in range(180)])
    binding = {"schemaVersion": 1, "inputSha256": hashlib.sha256(events.read_bytes()).hexdigest(),
               "resourceSamplesSha256": hashlib.sha256(csv.read_bytes()).hexdigest(),
               "frames": [{"frameId": 1+60*i, "routeFrameIdSha256": hashlib.sha256(
                   f"route-{3601+60*i}".encode()).hexdigest()} for i in range(180)]}
    (root / "resource-binding.json").write_text(json.dumps(binding))
    (root / "route-start.json").write_text(json.dumps({
        "schemaVersion": 1, "inputSha256": binding["inputSha256"], "capturedAtUTC": manifest["capturedAtUTC"]}))
    return root


def make_run_input(root: Path) -> dict[str, object]:
    path = root / "run.json"
    expected = json.loads(path.read_bytes())
    draft = {key: value for key, value in expected.items() if key not in {"captureEvidence", "pixelEvidence"}}
    (root / "run-input.json").write_text(json.dumps(draft), encoding="utf-8")
    (root / "synthetic-adaptive-frame-events.jsonl").rename(root / "capture-events.jsonl")
    path.unlink()
    return expected

def check_swift_resource_binding(root: Path) -> None:
    """Read the real Swift export. Missing visual samples must still prevent a complete ledger."""
    checks = unittest.TestCase()
    with tempfile.TemporaryDirectory() as directory:
        ledger = Path(directory) / "ledger"
        result = subprocess.run([sys.executable, "-B", str(PRODUCER), str(root / "capture-events.jsonl"),
                                 str(ledger)], text=True, capture_output=True, timeout=60)
        checks.assertEqual(result.returncode, 2, result.stderr)
        evidence = json.loads((ledger / "producer-evidence.json").read_bytes())
        checks.assertFalse(evidence["captureEvidenceComplete"])
        checks.assertIn("visual_sample_missing_for_presented_tier", [d["code"] for d in evidence["diagnostics"]])
        with (ledger / "rendered-frames.csv").open() as handle:
            rendered = {int(row["frame_id"]): {"elapsedSeconds": float(row["elapsed_seconds"]),
                                               "cpuMs": float(row["cpu_ms"]),
                                               "gpuCompletedAtRouteSeconds": float(row["gpu_completed_at_route_seconds"])}
                        for row in csv.DictReader(handle)}
        identities = {int(row["frame_id"]): row["route_frame_id_sha256"]
                      for row in reporter._read_csv(ledger, "route-frame-identities.csv")
                      if row["record_type"] == "render"}
        rows, digest = reporter._resource_samples(root, {"evidence": evidence}, rendered, identities)
        checks.assertEqual(len(rendered), 10800)
        checks.assertEqual(len(rows), 180)
        checks.assertEqual(digest, hashlib.sha256((root / "resource-samples.csv").read_bytes()).hexdigest())


def check_synthetic_replay_resources(exported_csv: bytes, *, adaptive: bool = False) -> None:
    """Exercise the ordinary three-run reporter with the Swift test's synthetic resource stream."""
    with tempfile.TemporaryDirectory(prefix="aegis-replay-resources-") as directory:
        bundle = make_bundle(Path(directory))
        if adaptive:
            add_adaptive_produced_frame_ledger(bundle)
        (bundle / "run-02/resource-samples.csv").write_bytes(exported_csv)
        if adaptive:
            root = bundle / "run-02"
            make_run_input(root)
            subprocess.run([sys.executable, "-B", str(TOOL), "--prepare-adaptive-run", str(root)],
                           check=True, capture_output=True, text=True, timeout=60)
            # The executable adds qualification status after assembling the report.
            result = subprocess.run([sys.executable, "-B", str(TOOL), str(bundle)],
                                    check=True, capture_output=True, text=True, timeout=60)
            report = json.loads(result.stdout)
        else:
            report = reporter.build_report(bundle)
    run = report["runs"][1]
    checks = unittest.TestCase()
    if adaptive:
        checks.assertEqual(run["frameLedgerEvidence"]["schemaVersion"], 2)
        checks.assertEqual(report["qualification"]["status"], "diagnostic_only")
    checks.assertEqual(run["samples"]["resource"], 180)
    checks.assertEqual(run["memoryHighWaterBytes"], {"processPhysicalFootprint": 900_000, "metalAllocation": 17_900})
    checks.assertEqual(run["thermal"], {"start": "nominal", "highest": "serious", "finish": "nominal"})
    checks.assertEqual(report["performanceTargets"]["status"], "unverified")


class PhysicalMacReportTests(unittest.TestCase):
    @staticmethod
    def _preflight(path: Path, *extra: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run([sys.executable, "-B", str(TOOL), "--preflight-m1-max-4k60", str(path), *extra],
                              capture_output=True, text=True, check=False, timeout=10)

    def test_current_device_preflight_does_not_relax_fixed_profile(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = make_bundle(Path(directory)) / "run-01/hardware-report.json"
            hardware = json.loads(path.read_text())
            hardware["display"].update(modeWidthPixels=3456, modeHeightPixels=2234,
                                       modeRefreshHz=60, advertisedMaximumFPS=120)
            path.write_text(json.dumps(hardware))
            command = [sys.executable, "-B", str(TOOL), "--preflight-current-device", str(path)]
            result = subprocess.run(command + ["3456", "2160", "60"], capture_output=True, check=True)
            report = json.loads(result.stdout)
            self.assertEqual(report["hostProfile"], "current_device")
            self.assertEqual(report["performanceTargets"]["status"], "unverified")
            self.assertEqual(self._preflight(path).returncode, 2)
            for args in ("3457 2160 60", "3456 2161 60", "1024 576 120", "1024 576 45", "0 576 30",
                         "nan 576 30", "1024 576 30 --output unused"):
                with self.subTest(args=args):
                    self.assertEqual(subprocess.run(command + args.split(), capture_output=True).returncode, 2)

    def test_fixed_host_preflight_checks_only_reported_eligibility(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = make_bundle(Path(directory)) / "run-01/hardware-report.json"
            hardware = json.loads(path.read_text())
            for version in (1, 2):
                with self.subTest(version=version):
                    hardware["schemaVersion"] = version
                    if version == 2:
                        hardware["gpu"].update(supportsMetal4Family=True, supportsMetal4FXSpatial=True,
                                               supportsMetal4FXTemporal=True)
                    before = json.dumps(hardware)
                    path.write_text(before)
                    result = self._preflight(path)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(path.read_text(), before)
                    report = json.loads(result.stdout)
                    self.assertEqual(report["status"], "eligible")
                    self.assertEqual(report["evidenceScope"], "hardware_preflight_only")
                    self.assertEqual(report["hostProfile"], "m1_max_32gb")
                    self.assertEqual(report["target"], {"outputMode": "native", "targetFPS": 60,
                                                       "outputPixels": {"width": 3840, "height": 2160}})
                    self.assertEqual(report["performanceTargets"]["status"], "unverified")
                    self.assertNotIn("qualification", report)
                    self.assertNotIn("runs", report)

    def test_fixed_host_preflight_rejects_unsupported_or_missing_capabilities(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = make_bundle(Path(directory), hardware_report_version=2) / "run-01/hardware-report.json"
            valid = path.read_text()
            for field, value, reason in (
                ("modeWidthPixels", 3456, "3456x2234"),
                ("modeHeightPixels", 2159, "3840x2160"),
                ("modeRefreshHz", 59.94, "59.94 Hz"),
                ("modeRefreshHz", None, "modeRefreshHz"),
                ("advertisedMaximumFPS", 59, "advertised maximum 59 FPS"),
                ("displayID", 0, "displayID"),
                ("gpu", "Apple M1", "does not match"),
                ("physicalMemoryBytes", 16 << 30, "32 GiB"),
                ("schemaVersion", True, "schemaVersion"),
            ):
                with self.subTest(field=field, value=value):
                    hardware = json.loads(valid)
                    display = hardware["display"]
                    if field == "modeWidthPixels":
                        display.update(modeHeightPixels=2234, advertisedMaximumFPS=120, modeRefreshHz=120)
                    if value is None:
                        del display[field]
                    elif field == "gpu":
                        hardware["gpu"]["name"] = value
                    elif field in display:
                        display[field] = value
                    else:
                        hardware[field] = value
                    path.write_text(json.dumps(hardware))
                    result = self._preflight(path)
                    self.assertEqual(result.returncode, 2)
                    self.assertIn(reason, result.stderr)
                    self.assertEqual(result.stdout, "")

    def test_fixed_host_preflight_labels_unavailable_device_and_display_as_missing_evidence(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = make_bundle(Path(directory), hardware_report_version=2) / "run-01/hardware-report.json"
            original = json.loads(path.read_text())
            for field, reason in (("gpu", "Metal device access"), ("display", "active macOS session")):
                with self.subTest(field=field):
                    hardware = dict(original)
                    hardware.pop(field)
                    path.write_text(json.dumps(hardware))
                    result = self._preflight(path)
                    self.assertEqual(result.returncode, 2)
                    self.assertEqual(result.stdout, "")
                    self.assertIn("Hardware preflight missing evidence:", result.stderr)
                    self.assertIn(reason, result.stderr)

            hardware = dict(original)
            hardware.pop("gpu")
            hardware.pop("display")
            path.write_text(json.dumps(hardware))
            result = self._preflight(path)
            self.assertEqual(result.returncode, 2)
            self.assertIn("Metal device access", result.stderr)
            self.assertIn("active macOS session", result.stderr)

    def test_fixed_host_preflight_still_rejects_malformed_device_and_display_values(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = make_bundle(Path(directory), hardware_report_version=2) / "run-01/hardware-report.json"
            original = json.loads(path.read_text())
            for field in ("gpu", "display"):
                with self.subTest(field=field):
                    hardware = dict(original)
                    hardware[field] = "unavailable"
                    path.write_text(json.dumps(hardware))
                    result = self._preflight(path)
                    self.assertEqual(result.returncode, 2)
                    self.assertIn(f"hardware.{field} must be an object", result.stderr)

    def test_fixed_host_preflight_is_read_only_and_uses_bounded_json(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            path = root / "hardware.json"
            output = root / "output.json"
            for contents, reason in (('{"a":1,"a":2}', "duplicate JSON"),
                                     (" " * (reporter.MAX_JSON_BYTES + 1), "exceeds 1 MiB")):
                path.write_text(contents)
                result = self._preflight(path)
                self.assertEqual(result.returncode, 2)
                self.assertIn(reason, result.stderr)
            link = root / "link.json"
            link.symlink_to(path)
            self.assertIn("symlink", self._preflight(link).stderr)
            for extra in (("--profile", str(path)), ("--output", str(output)), (str(root),)):
                with self.subTest(extra=extra):
                    result = self._preflight(path, *extra)
                    self.assertEqual(result.returncode, 2)
                    self.assertIn("usage:", result.stderr)
                    self.assertFalse(output.exists())

    def test_current_device_diagnostic_requires_physical_fixed_v1_evidence(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-current-device-") as directory:
            bundle = make_bundle(Path(directory))
            for name in reporter.RUN_NAMES:
                run = bundle / name
                manifest_path = run / "run.json"
                manifest = json.loads(manifest_path.read_text())
                manifest["hostProfile"] = "current_device"
                manifest["machine"]["modelIdentifier"] = "MacBookPro18,2"
                for dimension, value in (("internalWidth", 64), ("internalHeight", 48),
                                         ("outputWidth", 64), ("outputHeight", 48)):
                    manifest["capture"][dimension] = value
                settings = json.loads((run / "settings.json").read_text())
                settings.update({key: manifest["capture"][key] for key in (
                    "internalWidth", "internalHeight", "outputWidth", "outputHeight")})
                settings_bytes = json.dumps(settings, sort_keys=True, separators=(",", ":")).encode()
                (run / "settings.json").write_bytes(settings_bytes)
                manifest["workload"]["settingsSha256"] = hashlib.sha256(settings_bytes).hexdigest()
                manifest_path.write_text(json.dumps(manifest))
                hardware_path = run / "hardware-report.json"
                hardware = json.loads(hardware_path.read_text())
                hardware["gpu"]["name"] = "Apple M3"
                hardware["physicalMemoryBytes"] = 24 * 1024 ** 3
                hardware["display"].update({"modeWidthPixels": 1920, "modeHeightPixels": 1080})
                hardware_path.write_text(json.dumps(hardware))
                (run / "pixels/internal.png").write_bytes(_png(64, 48, (18, 86, 140, 255)))
                (run / "pixels/output.png").write_bytes(_png(64, 48, (60, 110, 170, 255)))
                with (run / "rendered-frames.csv").open(newline="") as handle:
                    rows = list(csv.DictReader(handle))
                for row in rows:
                    row.update({"internal_width": "64", "internal_height": "48",
                                "output_width": "64", "output_height": "48"})
                rows[0]["internal_pixel_sha256"] = _pixel_sha(64, 48, (18, 86, 140, 255))
                rows[0]["output_pixel_sha256"] = _pixel_sha(64, 48, (60, 110, 170, 255))
                _write_csv(run / "rendered-frames.csv", reporter.CSV_HEADERS["rendered-frames.csv"],
                           [[row[key] for key in reporter.CSV_HEADERS["rendered-frames.csv"]] for row in rows])
            # The test events and hardware values remain simulated fixtures.
            add_produced_frame_ledger(bundle)
            report = reporter.build_report(bundle)
            self.assertEqual(report["hostProfile"], "current_device")
            self.assertEqual(report["target"]["outputPixels"], {"width": 64, "height": 48})
            self.assertEqual(report["performanceTargets"]["status"], "unverified")
            first = report["runs"][0]
            keys = ("machineModelIdentifier", "gpu", "gpuCapabilities", "memoryBytes",
                    "activeLogicalCPUCount", "macOSVersion", "displayID", "displayMode")
            canonical = json.dumps({key: first[key] for key in keys}, sort_keys=True,
                                   separators=(",", ":"), ensure_ascii=False).encode("utf-8")
            self.assertEqual(report["hardwareScopeSha256"], hashlib.sha256(canonical).hexdigest())
            profile = make_profile(report, evidence_scope="physical")
            profile["target"]["hardwareScopeSha256"] = report["hardwareScopeSha256"]
            profile["budgets"]["minimumObservedPresentationFPS"] = 60
            refresh_profile_digest(profile)
            reporter._validate_profile(profile)
            self.assertEqual(reporter._profile_mismatches(report, profile), [])
            add_visual_reviews(bundle, report, profile)
            # The fixture has three sparse frames, so it cannot meet 60 FPS.
            self.assertEqual(reporter._evaluate_profile(report, bundle, profile)["status"], "failed")
            simulated_passing_report = json.loads(json.dumps(report))
            for run in simulated_passing_report["runs"]:
                run["observedDistinctPresentedFrameFPS"] = 60
            self.assertEqual(reporter._evaluate_profile(simulated_passing_report, bundle, profile)["status"],
                             "qualified")
            different = json.loads(json.dumps(profile))
            different["target"]["hardwareScopeSha256"] = "f" * 64
            refresh_profile_digest(different)
            self.assertIn("hardwareScopeSha256 does not match the frozen profile",
                          reporter._profile_mismatches(report, reporter._validate_profile(different)))
            self.assertEqual(reporter._evaluate_profile(report, bundle, different)["status"], "invalid_evidence")
            different_target = json.loads(json.dumps(profile))
            different_target["target"]["renderTarget"]["targetFPS"] = 30
            different_target["budgets"]["minimumObservedPresentationFPS"] = 30
            refresh_profile_digest(different_target)
            self.assertIn("target does not match the frozen profile",
                          reporter._profile_mismatches(report, reporter._validate_profile(different_target)))
            invalid_profiles = []
            missing = json.loads(json.dumps(profile))
            del missing["target"]["hardwareScopeSha256"]
            invalid_profiles.append(missing)
            synthetic = json.loads(json.dumps(profile))
            synthetic["evidenceScope"] = "synthetic"
            invalid_profiles.append(synthetic)
            for invalid in invalid_profiles:
                refresh_profile_digest(invalid)
                with self.assertRaises(reporter.BundleError):
                    reporter._validate_profile(invalid)

            evidence_path = bundle / "run-01/frame-ledger/producer-evidence.json"
            evidence = json.loads(evidence_path.read_text())
            forged_scope = json.loads(json.dumps(evidence))
            forged_scope["evidenceScope"] = "synthetic"
            evidence_path.write_text(json.dumps(forged_scope))
            with self.assertRaisesRegex(reporter.BundleError, "physical v1"):
                reporter.build_report(bundle)
            evidence_path.write_text(json.dumps(evidence))

            hardware_path = bundle / "run-01/hardware-report.json"
            hardware = json.loads(hardware_path.read_text())
            for key, value in (("advertisedMaximumFPS", 59), ("modeRefreshHz", 59),
                               ("modeWidthPixels", 63), ("modeHeightPixels", 47)):
                with self.subTest(key=key):
                    changed = json.loads(json.dumps(hardware))
                    changed["display"][key] = value
                    hardware_path.write_text(json.dumps(changed))
                    with self.assertRaises(reporter.BundleError):
                        reporter.build_report(bundle)
            changed = json.loads(json.dumps(hardware))
            changed["gpu"]["unifiedMemory"] = False
            hardware_path.write_text(json.dumps(changed))
            with self.assertRaisesRegex(reporter.BundleError, "unifiedMemory"):
                reporter.build_report(bundle)
            hardware_path.write_text(json.dumps(hardware))
            manifest_path = bundle / "run-02/run.json"
            manifest = json.loads(manifest_path.read_text())
            manifest["machine"]["modelIdentifier"] = "MacBookPro18,3"
            manifest_path.write_text(json.dumps(manifest))
            with self.assertRaisesRegex(reporter.BundleError, "all three runs must share identical"):
                reporter.build_report(bundle)

    def test_replay_resource_window_and_gap_at_the_report_boundary(self) -> None:
        header = ",".join(reporter.CSV_HEADERS["resource-samples.csv"])

        def exported(skip: set[int]) -> bytes:
            rows = [header]
            for offset in range(180):
                if offset in skip:
                    continue
                process = 900_000 if offset == 45 else 500_000
                thermal = "serious" if offset == 60 else "nominal"
                rows.append(f"{len(rows)},{60 + offset + 1 / 512},{process},{offset * 100},{thermal}")
            return ("\n".join(rows) + "\n").encode()

        check_synthetic_replay_resources(exported(set()))
        with self.assertRaisesRegex(reporter.MissingEvidenceError, "resource sample gaps"):
            check_synthetic_replay_resources(exported({90, 91}))
        for missing in ({0}, {179}):
            with self.subTest(missing=missing), self.assertRaisesRegex(
                    reporter.MissingEvidenceError, "resource samples must cover"):
                check_synthetic_replay_resources(exported(missing))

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
        self.assertEqual(run["cadenceMeasurementSeconds"], 180)
        self.assertAlmostEqual(run["observedDistinctPresentedFrameFPS"], 3 / 180)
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

    def test_frozen_profile_checks_exact_boundaries_but_keeps_synthetic_results_non_qualifying(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            report = reporter.build_report(bundle)
            profile = make_profile(report)
            add_visual_reviews(bundle, report, profile)
            evaluation = reporter._evaluate_profile(report, bundle, reporter._validate_profile(profile))
        self.assertEqual(evaluation["status"], "synthetic_only")
        self.assertEqual(len(evaluation["runs"]), 3)
        for run in evaluation["runs"]:
            self.assertEqual(run["evidenceValidity"], "valid")
            self.assertEqual(run["verdict"], "pass")
            self.assertTrue(all(check["measured"] == check["threshold"] for check in run["checks"]))

    def test_physical_profile_cannot_pass_a_legacy_bundle_without_producer_scope(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            root = Path(directory)
            bundle = make_bundle(root, "base_m1_8gb")
            for run_name in reporter.RUN_NAMES:
                run_root = bundle / run_name
                write_run_cadence(run_root, callback_fps=30, rendered_fps=30)
                manifest_path = run_root / "run.json"
                manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
                manifest["machine"]["modelIdentifier"] = "MacBookAir10,1"
                manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
            report = reporter.build_report(bundle)
            profile = make_profile(report, evidence_scope="physical")
            profile["budgets"]["minimumObservedPresentationFPS"] = 30.0  # type: ignore[index]
            refresh_profile_digest(profile)
            add_visual_reviews(bundle, report, profile)
            profile_path = root / "synthetic-physical-profile.json"
            write_profile(profile_path, profile)
            result = subprocess.run([sys.executable, str(TOOL), str(bundle), "--profile", str(profile_path)],
                                    capture_output=True, text=True, check=False)
        self.assertEqual(result.returncode, 3, result.stderr)
        evaluation = json.loads(result.stdout)["qualification"]
        self.assertEqual(evaluation["status"], "missing_evidence")
        for run in evaluation["runs"]:
            self.assertEqual(run["missingEvidence"], ["producer frame-ledger scope is required for a physical profile"])
            self.assertTrue(run["checks"])
            self.assertTrue(all(check["verdict"] == "pass" for check in run["checks"]))

    def test_virtual_or_synthetic_model_conflicts_with_a_physical_producer_label(self) -> None:
        profile = {"evidenceScope": "physical", "profileId": "base_m1_8gb", "frozenAtUTC": "2026-12-03T09:45:00Z"}
        for model in ("VirtualMac2,1", "Synthetic-Mac1,1"):
            with self.subTest(model=model):
                run = {"capturedAtUTC": "2026-12-03T10:00:00Z", "machineModelIdentifier": model,
                       "frameLedgerEvidence": {"evidenceScope": "physical"}}
                evaluation = reporter._evaluate_run(Path("."), run, profile, [])
                self.assertEqual(evaluation["verdict"], "invalid_evidence")
                self.assertEqual(evaluation["reasons"], [f"machine model {model!r} identifies a virtual or synthetic host"])

    def test_qualification_gates_distinct_presented_frame_ids_not_callback_rate(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            root = Path(directory)
            bundle = make_bundle(root, "base_m1_8gb")
            for run_name in reporter.RUN_NAMES:
                write_run_cadence(bundle / run_name, callback_fps=30, rendered_fps=30)
            write_run_cadence(bundle / "run-02", callback_fps=60, rendered_fps=10)
            report = reporter.build_report(bundle)
            slow_run = report["runs"][1]
            self.assertGreater(slow_run["observedSampledPresentationFPS"], 59.9)
            self.assertLess(slow_run["observedDistinctPresentedFrameFPS"], 11)
            profile = make_profile(report)
            profile["budgets"]["minimumObservedPresentationFPS"] = 30.0  # type: ignore[index]
            refresh_profile_digest(profile)
            add_visual_reviews(bundle, report, profile)
            profile_path = root / "synthetic-profile.json"
            write_profile(profile_path, profile)
            result = subprocess.run([sys.executable, str(TOOL), str(bundle), "--profile", str(profile_path)],
                                    capture_output=True, text=True, check=False)
        self.assertEqual(result.returncode, 4, result.stderr)
        evaluation = json.loads(result.stdout)["qualification"]
        self.assertEqual(evaluation["status"], "failed")
        run = evaluation["runs"][1]
        cadence_check = next(check for check in run["checks"]
                             if check["metric"] == "observedDistinctPresentedFrameFPS")
        self.assertEqual(cadence_check["threshold"], 30.0)
        self.assertEqual(cadence_check["verdict"], "fail")

    def test_deliberately_slow_qualifying_format_run_fails_the_frozen_tail_budget(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            root = Path(directory)
            bundle = make_bundle(root)
            baseline_report = reporter.build_report(bundle)
            profile = make_profile(baseline_report)
            add_visual_reviews(bundle, baseline_report, profile)
            profile_path = root / "synthetic-profile.json"
            write_profile(profile_path, profile)
            path = bundle / "run-02/presentations.csv"
            lines = path.read_text(encoding="utf-8").splitlines()
            lines[2] = "2,2,160.05"
            path.write_text("\n".join(lines) + "\n", encoding="utf-8")
            output_path = root / "qualified-report.json"
            result = subprocess.run([sys.executable, str(TOOL), str(bundle), "--profile", str(profile_path),
                                     "--output", str(output_path)], capture_output=True, text=True, check=False)
            output_exists = output_path.is_file()
            output_size = output_path.stat().st_size if output_exists else reporter.MAX_REPORT_BYTES
        self.assertEqual(result.returncode, 4, result.stderr)
        evaluation = json.loads(result.stdout)["qualification"]
        self.assertEqual(evaluation["status"], "failed")
        failed_run = evaluation["runs"][1]
        self.assertEqual(failed_run["verdict"], "failed")
        tail_check = next(check for check in failed_run["checks"] if check["metric"] == "timingMs.presentationInterval.max")
        self.assertEqual(tail_check["verdict"], "fail")
        self.assertEqual(tail_check["unit"], "ms")
        self.assertTrue(output_exists)
        self.assertLess(output_size, reporter.MAX_REPORT_BYTES)

    def test_frozen_profile_rejects_a_wrong_pinned_build(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            report = reporter.build_report(bundle)
            for mismatch, value in (("buildId", "other-build"), ("sceneId", "other-scene")):
                with self.subTest(mismatch=mismatch):
                    profile = make_profile(report)
                    if mismatch == "buildId":
                        profile["target"]["source"]["buildId"] = value  # type: ignore[index]
                    else:
                        profile["target"]["workload"]["sceneId"] = value  # type: ignore[index]
                    refresh_profile_digest(profile)
                    evaluation = reporter._evaluate_profile(report, bundle, reporter._validate_profile(profile))
                    self.assertEqual(evaluation["status"], "invalid_evidence")
                    self.assertTrue(all(run["verdict"] == "invalid_evidence" for run in evaluation["runs"]))
                    expected = "source.buildId" if mismatch == "buildId" else "workload"
                    self.assertTrue(any(expected in reason for reason in evaluation["runs"][0]["reasons"]))

    def test_missing_visual_review_is_missing_evidence_and_signals_non_pass(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            root = Path(directory)
            bundle = make_bundle(root)
            report = reporter.build_report(bundle)
            profile = make_profile(report)
            add_visual_reviews(bundle, report, profile, runs=(1, 3))
            profile_path = root / "synthetic-profile.json"
            write_profile(profile_path, profile)
            result = subprocess.run([sys.executable, str(TOOL), str(bundle), "--profile", str(profile_path)],
                                    capture_output=True, text=True, check=False)
        self.assertEqual(result.returncode, 3)
        evaluation = json.loads(result.stdout)["qualification"]
        self.assertEqual(evaluation["status"], "missing_evidence")
        self.assertEqual(evaluation["runs"][1]["verdict"], "missing_evidence")
        self.assertIn("visual-review.json", evaluation["runs"][1]["missingEvidence"][0])

    def test_malformed_visual_review_is_invalid_evidence(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            root = Path(directory)
            bundle = make_bundle(root)
            report = reporter.build_report(bundle)
            profile = make_profile(report)
            add_visual_reviews(bundle, report, profile)
            review_path = bundle / "run-02/visual-review.json"
            review = json.loads(review_path.read_text(encoding="utf-8"))
            review["profileVersion"] = True
            review_path.write_text(json.dumps(review), encoding="utf-8")
            profile_path = root / "synthetic-profile.json"
            write_profile(profile_path, profile)
            result = subprocess.run([sys.executable, str(TOOL), str(bundle), "--profile", str(profile_path)],
                                    capture_output=True, text=True, check=False)
        self.assertEqual(result.returncode, 2)
        evaluation = json.loads(result.stdout)["qualification"]
        self.assertEqual(evaluation["status"], "invalid_evidence")
        self.assertEqual(evaluation["runs"][1]["evidenceValidity"], "invalid")
        self.assertIn("visual-review.json is invalid", evaluation["runs"][1]["reasons"][0])

    def test_capture_timestamp_near_datetime_max_is_invalid_evidence_not_a_crash(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            root = Path(directory)
            bundle = make_bundle(root)
            report = reporter.build_report(bundle)
            profile = make_profile(report)
            add_visual_reviews(bundle, report, profile)
            profile = reporter._validate_profile(profile)
            report_with_late_capture = dict(report)
            report_with_late_capture["runs"] = list(report["runs"])
            late_run = dict(report["runs"][0])
            late_run["capturedAtUTC"] = "9999-12-31T23:59:00Z"
            report_with_late_capture["runs"][0] = late_run
            evaluation = reporter._evaluate_profile(report_with_late_capture, bundle, profile)
        self.assertEqual(evaluation["status"], "invalid_evidence")
        self.assertEqual(evaluation["runs"][0]["evidenceValidity"], "invalid")
        self.assertIn("too late to represent completion", evaluation["runs"][0]["reasons"][0])

    def test_missing_thermal_stream_has_a_distinct_non_pass_exit(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            root = Path(directory)
            bundle = make_bundle(root)
            report = reporter.build_report(bundle)
            profile = make_profile(report)
            profile_path = root / "synthetic-profile.json"
            write_profile(profile_path, profile)
            (bundle / "run-02/resource-samples.csv").unlink()
            diagnostic = subprocess.run([sys.executable, str(TOOL), str(bundle)], capture_output=True,
                                         text=True, check=False)
            qualification = subprocess.run([sys.executable, str(TOOL), str(bundle), "--profile", str(profile_path)],
                                           capture_output=True, text=True, check=False)
        self.assertEqual(diagnostic.returncode, 2)
        self.assertIn("Capture bundle incomplete", diagnostic.stderr)
        self.assertIn("resource-samples.csv is missing", diagnostic.stderr)
        self.assertEqual(qualification.returncode, 3)
        self.assertIn("Capture bundle incomplete", qualification.stderr)

    def test_missing_bundle_preserves_diagnostic_exit_code_and_profile_missing_status(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            root = Path(directory)
            bundle = make_bundle(root)
            profile = make_profile(reporter.build_report(bundle))
            profile_path = root / "synthetic-profile.json"
            write_profile(profile_path, profile)
            missing_bundle = root / "missing-bundle"
            diagnostic = subprocess.run([sys.executable, str(TOOL), str(missing_bundle)], capture_output=True,
                                        text=True, check=False)
            qualification = subprocess.run([sys.executable, str(TOOL), str(missing_bundle), "--profile",
                                            str(profile_path)], capture_output=True, text=True, check=False)
        self.assertEqual(diagnostic.returncode, 2)
        self.assertIn("Capture bundle incomplete", diagnostic.stderr)
        self.assertEqual(qualification.returncode, 3)
        self.assertIn("Capture bundle incomplete", qualification.stderr)

    def test_mixed_mode_run_is_rejected_as_invalid_bundle(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            path = bundle / "run-02/run.json"
            manifest = json.loads(path.read_text(encoding="utf-8"))
            manifest["capture"]["outputMode"] = "reconstructed"
            path.write_text(json.dumps(manifest), encoding="utf-8")
            with self.assertRaisesRegex(reporter.BundleError, "adaptive M1 Max capture must start in a declared internal tier"):
                reporter.build_report(bundle)

    def test_missing_profile_and_malformed_profile_have_distinct_statuses(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            root = Path(directory)
            bundle = make_bundle(root)
            missing = subprocess.run([sys.executable, str(TOOL), str(bundle), "--profile",
                                      str(root / "missing-profile.json")], capture_output=True, text=True, check=False)
            self.assertEqual(missing.returncode, 3)
            self.assertEqual(json.loads(missing.stdout)["qualification"]["status"], "missing_evidence")

            report = reporter.build_report(bundle)
            malformed_profile = make_profile(report)
            malformed_profile["profileSha256"] = "0" * 64
            profile_path = root / "malformed-profile.json"
            write_profile(profile_path, malformed_profile)
            malformed = subprocess.run([sys.executable, str(TOOL), str(bundle), "--profile", str(profile_path)],
                                        capture_output=True, text=True, check=False)
        self.assertEqual(malformed.returncode, 2)
        self.assertEqual(json.loads(malformed.stdout)["qualification"]["status"], "invalid_profile")
        self.assertIn("profileSha256", json.loads(malformed.stdout)["qualification"]["reason"])

    def test_unhashable_profile_values_are_invalid_profiles_without_tracebacks(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            root = Path(directory)
            bundle = make_bundle(root)
            report = reporter.build_report(bundle)
            for field, invalid_value in (("evidenceScope", []), ("maximumThermalState", {})):
                with self.subTest(field=field):
                    profile = make_profile(report)
                    if field == "evidenceScope":
                        profile[field] = invalid_value
                    else:
                        profile["budgets"]["maximumThermalState"] = invalid_value  # type: ignore[index]
                    refresh_profile_digest(profile)
                    profile_path = root / f"invalid-{field}.json"
                    write_profile(profile_path, profile)
                    result = subprocess.run([sys.executable, str(TOOL), str(bundle), "--profile",
                                             str(profile_path)], capture_output=True, text=True, check=False)
                    self.assertEqual(result.returncode, 2, result.stderr)
                    self.assertNotIn("Traceback", result.stderr)
                    self.assertEqual(json.loads(result.stdout)["qualification"]["status"], "invalid_profile")

    def test_diagnostic_mode_remains_unverified_without_a_profile(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            result = subprocess.run([sys.executable, str(TOOL), str(bundle)], capture_output=True,
                                    text=True, check=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(result.stdout)
        self.assertEqual(report["performanceTargets"]["status"], "unverified")
        self.assertEqual(report["qualification"]["status"], "diagnostic_only")
        self.assertNotIn("frameLedgerEvidence", report["runs"][0])
        self.assertLess(len(result.stdout.encode("utf-8")), reporter.MAX_REPORT_BYTES)

    def test_native_hardware_report_v2_is_accepted_by_physical_capture_reader(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-v2-") as directory:
            bundle = make_bundle(Path(directory), hardware_report_version=2)
            result = subprocess.run([sys.executable, "-B", str(TOOL), str(bundle)], capture_output=True,
                                    text=True, check=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(result.stdout)
        self.assertEqual(report["qualification"]["status"], "diagnostic_only")
        self.assertEqual(report["performanceTargets"]["status"], "unverified")

    def test_frame_ledger_cli_binds_complete_producer_sidecars_and_keeps_targets_unverified(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            add_frame_ledger(bundle)
            result = subprocess.run([sys.executable, str(TOOL), str(bundle)], capture_output=True,
                                    text=True, check=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(result.stdout)
        self.assertEqual(report["qualification"]["status"], "diagnostic_only")
        self.assertEqual(report["performanceTargets"]["status"], "unverified")
        self.assertEqual(report["runs"][0]["frameLedgerEvidence"]["evidenceScope"], "physical")
        self.assertRegex(report["runs"][0]["frameLedgerEvidence"]["producerEvidenceSha256"], r"^[0-9a-f]{64}$")

    def test_complete_ledger_requires_presentation_of_each_rendered_frame(self) -> None:
        for second_frame in (2, 1):
            with self.subTest(second_frame=second_frame), tempfile.TemporaryDirectory() as directory:
                bundle = make_bundle(Path(directory))
                run_root = bundle / "run-01"
                _write_csv(run_root / "presentations.csv", reporter.CSV_HEADERS["presentations.csv"], [
                    [1, 1, 60.05], [2, second_frame, 150.05], [3, 3, 239.95], [4, 3, 240.0],
                ])
                manifest_path = run_root / "run.json"
                manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
                manifest["captureEvidence"].update(acceptedSubmissions=4, callbacksReceived=4, presentationIntervals=3)
                manifest_path.write_text(json.dumps(manifest), encoding="utf-8")

                if second_frame == 1:
                    legacy = reporter.build_report(bundle)
                    self.assertEqual(legacy["runs"][0]["unpresentedRenderedFrames"], 1)

                add_frame_ledger(bundle, evidence_scope="synthetic")
                result = subprocess.run([sys.executable, str(TOOL), str(bundle)], capture_output=True,
                                        text=True, check=False)
                if second_frame == 2:
                    self.assertEqual(result.returncode, 0, result.stderr)
                    report = json.loads(result.stdout)
                    self.assertEqual(report["runs"][0]["repeatedFramePresentations"], 1)
                    self.assertEqual(report["runs"][0]["unpresentedRenderedFrames"], 0)
                    self.assertEqual(report["qualification"]["status"], "diagnostic_only")
                else:
                    self.assertEqual(result.returncode, 2)
                    self.assertIn("complete producer frame-ledger has rendered frames without a presentation callback",
                                  result.stderr)

    def test_fixed_report_rejects_reused_event_stream_and_recovers(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            add_produced_frame_ledger(bundle)
            original = bundle / "run-03/frame-ledger"
            saved = bundle / "run-03/original-ledger"
            original.rename(saved)
            shutil.copytree(bundle / "run-01/frame-ledger", original)
            result = subprocess.run([sys.executable, "-B", str(TOOL), str(bundle)],
                                    capture_output=True, text=True, check=False)
            self.assertEqual(result.returncode, 2, result.stdout[:200])
            self.assertIn("unique producer inputSha256", result.stderr)
            original.rename(bundle / "run-03/copied-ledger")
            saved.rename(original)
            self.assertEqual(len(reporter.build_report(bundle)["runs"]), 3)

    def test_actual_frame_ledger_producer_and_reporter_accept_zero_offscreen_samples(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            add_produced_frame_ledger(bundle)
            # A capture wrapper may omit offscreen.csv or leave its header when no diagnostic samples exist.
            _write_csv(bundle / "run-02/offscreen.csv", reporter.CSV_HEADERS["offscreen.csv"], [])
            result = subprocess.run([sys.executable, "-B", str(TOOL), str(bundle)], capture_output=True,
                                    text=True, check=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(result.stdout)
        self.assertEqual(report["qualification"]["status"], "diagnostic_only")
        self.assertEqual(report["performanceTargets"]["status"], "unverified")
        for run in report["runs"]:
            self.assertEqual(run["samples"]["offscreen"], 0)
            self.assertFalse(run["offscreenTimingAvailable"])
            self.assertIsNone(run["timingMs"]["offscreenCPU"])
            self.assertIsNone(run["timingMs"]["offscreenGPU"])
            self.assertEqual(run["frameLedgerEvidence"]["counts"]["offscreenSamples"], 0)

    def prepare_run(self, root: Path, *extra: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run([sys.executable, "-B", str(TOOL), "--prepare-adaptive-run", str(root), *extra],
                              capture_output=True, text=True, check=False)

    def test_fixed_sample_rejects_shifted_steps_repeats_and_wrong_selection(self) -> None:
        ids = list(range(1, 5401))
        digests = {i: hashlib.sha256(f"route-{1800+i}".encode()).hexdigest() for i in ids}
        options = {"sampleFrameID": 90, "sampleRouteFrameID": 1890}
        self.assertEqual(reporter._fixed_pixel_evidence(options, digests, 30, ids)["frameId"], 90)
        for bad in (True, 0, 5401, "90", None):
            with self.assertRaises(reporter.BundleError):
                reporter._fixed_pixel_evidence(dict(options, sampleFrameID=bad), digests, 30, ids)
        with self.assertRaisesRegex(reporter.BundleError, "selected route"):
            reporter._fixed_pixel_evidence(dict(options, sampleRouteFrameID=1891), digests, 30, ids)
        with self.assertRaisesRegex(reporter.BundleError, "per tick"):
            reporter._fixed_pixel_evidence(options, digests, 30, ids[:-1])
        with self.assertRaisesRegex(reporter.BundleError, "scheduled route"):
            reporter._fixed_pixel_evidence(options, digests, 30, [1, *ids[:-1]])
        with self.assertRaisesRegex(reporter.BundleError, "scheduled route"):
            reporter._fixed_pixel_evidence(options, {**digests, 345: digests[344]}, 30, ids)

    def test_fixed_direct_sdr_rejects_individually_valid_but_different_images(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = make_fixed_input(Path(directory), split_surface=True)
            result = subprocess.run([sys.executable, "-B", str(TOOL), "--prepare-current-device-run", str(root)],
                                    capture_output=True, text=True, check=False)
            self.assertEqual(result.returncode, 2, result.stdout)
            self.assertIn("same surface", result.stderr)
            self.assertFalse((root / "run.json").exists())

    def test_prepare_current_device_run(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = make_fixed_input(Path(directory))
            dest = root / "run.json"

            def prepare(*extra: str) -> subprocess.CompletedProcess[str]:
                return subprocess.run([sys.executable, "-B", str(TOOL), "--prepare-current-device-run", str(root), *extra],
                                      capture_output=True, text=True, check=False)

            self.assertEqual(prepare("--profile", "unused").returncode, 2)
            self.assertIn("v2 adaptive", self.prepare_run(root).stderr)
            for name, damage, expected in (
                ("run-input.json", lambda b: json.dumps(dict(json.loads(b), pixelEvidence={})).encode(), "unknown"),
                ("run-input.json", lambda b: b.replace(b'"dirtyTree": false', b'"dirtyTree": true'), "dirtyTree"),
                ("capture-events.jsonl", lambda b: b + b"\n", "frame ledger input"),
                ("route-start.json", lambda b: None, "route-start"),
                ("route-start.json", lambda b: json.dumps(dict(json.loads(b), schemaVersion=True)).encode(), "route-start"),
                ("route-start.json", lambda b: json.dumps(dict(json.loads(b), inputSha256="a"*64)).encode(), "route-start"),
                ("route-start.json", lambda b: json.dumps(dict(json.loads(b), capturedAtUTC="2026-12-03T10:00:01Z")).encode(), "route-start"),
                ("resource-binding.json", lambda b: None, "resource-binding"),
                ("pixels/visual-samples/fixed-180.output.png", lambda b: _png(32, 24, (9, 9, 9, 255)), "pixel artifact"),
            ):
                path = root / name
                original = path.read_bytes()
                damaged = damage(original)
                if damaged is None:
                    path.unlink()
                else:
                    path.write_bytes(damaged)
                result = prepare()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(expected, result.stderr)
                self.assertFalse(dest.exists())
                path.write_bytes(original)
            result = prepare()
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(json.loads(result.stdout)["performanceTargets"], "unverified")
            before = dest.read_bytes()
            run = json.loads(before)
            self.assertEqual(run["captureEvidence"]["presentationIntervals"], 10799)
            self.assertEqual(run["pixelEvidence"]["frameId"], 180)
            self.assertEqual(reporter._validate_run(root, root.name)["distinctPresentedFrameCount"], 10800)
            self.assertEqual(prepare().returncode, 2)
            self.assertEqual(dest.read_bytes(), before)
            run["capturedAtUTC"] = "2026-12-03T10:00:02Z"
            dest.write_text(json.dumps(run))
            with self.assertRaisesRegex(reporter.BundleError, "route-start"):
                reporter._validate_run(root, root.name)

    def test_bound_resources_reject_swaps_bad_joins_and_recover(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            bundle = make_bundle(Path(directory))
            add_adaptive_produced_frame_ledger(bundle, bind_resources=True)
            root = bundle / "run-01"
            make_run_input(root)
            csv_path = root / "resource-samples.csv"
            binding_path = root / "resource-binding.json"
            csv_bytes, original = csv_path.read_bytes(), binding_path.read_bytes()
            csv_path.write_bytes((bundle / "run-02" / csv_path.name).read_bytes())
            self.assertIn("does not match resource-binding", self.prepare_run(root).stderr)
            binding_path.write_bytes((bundle / "run-02" / binding_path.name).read_bytes())
            self.assertIn("does not match the frame ledger input", self.prepare_run(root).stderr)
            csv_path.write_bytes(csv_bytes)
            for key, value in (("frameId", 1), ("routeFrameIdSha256", "0" * 64)):
                binding = json.loads(original)
                binding["frames"][1][key] = value
                binding_path.write_text(json.dumps(binding))
                self.assertIn("resource frame", self.prepare_run(root).stderr)
            # Dropping the peak still leaves a legal two-second gap and contiguous CSV IDs.
            lines = csv_bytes.splitlines(keepends=True)
            del lines[90]
            trimmed = lines[0] + b"".join(str(i).encode() + b"," + line.split(b",", 1)[1]
                                          for i, line in enumerate(lines[1:], 1))
            csv_path.write_bytes(trimmed)
            binding = json.loads(original)
            del binding["frames"][89]
            binding["resourceSamplesSha256"] = hashlib.sha256(trimmed).hexdigest()
            binding_path.write_text(json.dumps(binding))
            self.assertIn("occupied request second", self.prepare_run(root).stderr)
            # The second frame has a long CPU interval but completed on the GPU by 61.020.
            for late in (csv_bytes.replace(b"60.001", b"60.100"), csv_bytes.replace(b"61.001", b"61.025")):
                self.assertNotEqual(late, csv_bytes)
                csv_path.write_bytes(late)
                binding = json.loads(original)
                binding["resourceSamplesSha256"] = hashlib.sha256(late).hexdigest()
                binding_path.write_text(json.dumps(binding))
                self.assertIn("sample time", self.prepare_run(root).stderr)
            self.assertFalse((root / "run.json").exists())
            csv_path.write_bytes(csv_bytes)
            binding_path.write_bytes(original)
            result = self.prepare_run(root)
            self.assertEqual(result.returncode, 0, result.stderr)
            report = reporter.build_report(bundle)
            self.assertEqual(report["runs"][0]["frameLedgerEvidence"]["resourceSamplesSha256"],
                             hashlib.sha256(csv_bytes).hexdigest())
            profile = make_adaptive_profile(report, evidence_scope="physical")
            run = dict(report["runs"][0], machineModelIdentifier="MacBookPro18,2")
            run["frameLedgerEvidence"] = dict(run["frameLedgerEvidence"])
            message = "physical adaptive qualification requires resource-binding.json"
            self.assertNotIn(message, reporter._evaluate_run(root, run, profile, [])["missingEvidence"])
            del run["frameLedgerEvidence"]["resourceSamplesSha256"]
            self.assertIn(message, reporter._evaluate_run(root, run, profile, [])["missingEvidence"])
            csv_path.write_bytes(late)
            with self.assertRaisesRegex(reporter.BundleError, "does not match resource-binding"):
                reporter.build_report(bundle)

    def test_prepare_adaptive_run_round_trip_and_no_overwrite(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            bundle = make_bundle(Path(directory))
            add_adaptive_produced_frame_ledger(bundle)
            for name in reporter.RUN_NAMES:
                root = bundle / name
                expected = make_run_input(root)
                result = self.prepare_run(root)
                self.assertEqual(result.returncode, 0, result.stderr)
                receipt = json.loads(result.stdout)
                self.assertEqual(receipt["performanceTargets"], "unverified")
                self.assertEqual(receipt["visualSamples"], 2)
                data = (root / "run.json").read_bytes()
                self.assertEqual(receipt["manifestSha256"], hashlib.sha256(data).hexdigest())
                self.assertEqual(json.loads(data), expected)
                self.assertEqual(self.prepare_run(root).returncode, 2)
                self.assertEqual((root / "run.json").read_bytes(), data)
            report = reporter.build_report(bundle)
            self.assertEqual(len(report["runs"]), 3)
            self.assertEqual(report["performanceTargets"]["status"], "unverified")

    def test_prepare_adaptive_run_rejects_mixed_or_incomplete_evidence_and_recovers(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            bundle = make_bundle(Path(directory))
            root = bundle / "run-02"
            add_adaptive_produced_frame_ledger(bundle, run_names=(root.name,))
            make_run_input(root)
            draft = root / "run-input.json"
            original = draft.read_bytes()
            for path in (draft, root / "frame-ledger"):
                saved_path = path.rename(root / "saved")
                path.symlink_to(path.name)
                error = self.prepare_run(root)
                self.assertEqual(error.returncode, 2, error.stderr)
                self.assertNotIn("Traceback", error.stderr)
                self.assertFalse((root / "run.json").exists())
                path.unlink()
                saved_path.rename(path)
            for field, value in (("captureEvidence", {}), ("pixelEvidence", {}), ("runIndex", 1)):
                draft.write_text(json.dumps({**json.loads(original), field: value}), encoding="utf-8")
                self.assertEqual(self.prepare_run(root).returncode, 2)
                self.assertFalse((root / "run.json").exists())
            draft.write_bytes(original)
            self.assertEqual(self.prepare_run(root, "--profile", "unused").returncode, 2)
            events = root / "capture-events.jsonl"
            raw = events.read_bytes()
            events.write_bytes(raw + b" ")
            error = self.prepare_run(root)
            self.assertEqual(error.returncode, 2)
            self.assertIn("does not match the frame ledger", error.stderr)
            events.write_bytes(raw)
            for filename in ("resource-samples.csv", "pixels/visual-samples/visual-balanced.output.png"):
                path = root / filename
                saved = path.read_bytes()
                path.unlink()
                error = self.prepare_run(root)
                self.assertEqual(error.returncode, 3, error.stderr)
                self.assertFalse((root / "run.json").exists())
                path.write_bytes(saved)
            destination = root / "run.json"
            destination.symlink_to(draft)
            self.assertEqual(self.prepare_run(root).returncode, 2)
            self.assertEqual(draft.read_bytes(), original)
            destination.unlink()
            self.assertEqual(self.prepare_run(root).returncode, 0)

    def test_adaptive_mixed_tier_report_requires_samples_and_stays_diagnostic_only(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            add_adaptive_produced_frame_ledger(bundle)
            result = subprocess.run([sys.executable, "-B", str(TOOL), str(bundle)], capture_output=True,
                                    text=True, check=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(result.stdout)
        self.assertEqual(report["schemaVersion"], 2)
        self.assertEqual(report["performanceTargets"]["status"], "unverified")
        self.assertEqual(report["qualification"]["status"], "diagnostic_only")
        for run in report["runs"]:
            self.assertEqual(run["frameLedgerEvidence"]["schemaVersion"], 2)
            self.assertEqual(len(run["visualSamples"]), 2)
            self.assertEqual({sample["internalTierId"] for sample in run["visualSamples"]},
                             {"quality_2560x1440", "balanced_1920x1080"})
            tiers = run["tierMeasurements"]
            self.assertEqual(tiers["quality_2560x1440"]["renderedFrames"], 2)
            self.assertEqual(tiers["quality_2560x1440"]["distinctPresentedFrames"], 2)
            self.assertEqual(tiers["balanced_1920x1080"]["renderedFrames"], 1)
            self.assertEqual(tiers["balanced_1920x1080"]["distinctPresentedFrames"], 1)
            self.assertGreater(tiers["quality_2560x1440"]["freshPresentationFPSContribution"], 0)
            self.assertGreater(tiers["balanced_1920x1080"]["freshPresentationFPSContribution"], 0)

    def test_adaptive_game_footprint_profile_is_separate_and_fixed_at_8_gib(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            add_adaptive_produced_frame_ledger(bundle)
            report = reporter.build_report(bundle)
            profile = make_profile(report)
            profile["profileId"] = "m1_max_32gb_8gib_game_footprint"
            target = profile["target"]
            budgets = profile["budgets"]
            assert isinstance(target, dict) and isinstance(budgets, dict)
            target["renderTarget"] = report["target"]
            memory = budgets["memoryBytes"]
            assert isinstance(memory, dict)
            memory["processPhysicalFootprint"] = 8 * 1024 ** 3
            refresh_profile_digest(profile)

            validated = reporter._validate_profile(profile)
            self.assertEqual(validated["target"]["hostProfile"], "m1_max_32gb")
            self.assertEqual(validated["budgets"]["memoryBytes"]["processPhysicalFootprint"],
                             8 * 1024 ** 3)

            memory["processPhysicalFootprint"] -= 1
            refresh_profile_digest(profile)
            with self.assertRaisesRegex(reporter.BundleError, "owner-set 8 GiB process limit"):
                reporter._validate_profile(profile)

    def test_adaptive_profile_pass_and_failed_visual_decisions_use_every_sample(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            root = Path(directory)
            bundle = make_bundle(root)
            add_adaptive_produced_frame_ledger(bundle)
            report = reporter.build_report(bundle)
            profile = make_adaptive_profile(report)
            add_visual_reviews(bundle, report, profile)
            profile_path = root / "adaptive-profile.json"
            write_profile(profile_path, profile)

            passing = subprocess.run([sys.executable, "-B", str(TOOL), str(bundle), "--profile",
                                      str(profile_path)], capture_output=True, text=True, check=False)
            self.assertEqual(passing.returncode, 3, passing.stderr)
            pass_qualification = json.loads(passing.stdout)["qualification"]
            self.assertEqual(pass_qualification["status"], "synthetic_only")
            self.assertTrue(all(run["verdict"] == "pass" for run in pass_qualification["runs"]))
            for run in pass_qualification["runs"]:
                visual = next(check for check in run["checks"] if check["metric"] == "visualReview.decision")
                self.assertEqual(visual["measured"], "pass")
                self.assertEqual(visual["verdict"], "pass")

            for run_name in reporter.RUN_NAMES:
                review_path = bundle / run_name / "visual-review.json"
                review = json.loads(review_path.read_text(encoding="utf-8"))
                review["samples"][1]["decision"] = "fail"
                review_path.write_text(json.dumps(review), encoding="utf-8")
            failed = subprocess.run([sys.executable, "-B", str(TOOL), str(bundle), "--profile",
                                    str(profile_path)], capture_output=True, text=True, check=False)
        self.assertEqual(failed.returncode, 4, failed.stderr)
        fail_qualification = json.loads(failed.stdout)["qualification"]
        self.assertEqual(fail_qualification["status"], "failed")
        self.assertTrue(all(run["verdict"] == "failed" for run in fail_qualification["runs"]))
        self.assertTrue(all(any(check["metric"] == "visualReview.decision" and check["measured"] == "fail"
                                and check["verdict"] == "fail" for check in run["checks"])
                            for run in fail_qualification["runs"]))

    def test_adaptive_profile_requires_visual_review_and_rejects_identity_or_drain_errors(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            root = Path(directory)
            bundle = make_bundle(root)
            add_adaptive_produced_frame_ledger(bundle)
            report = reporter.build_report(bundle)
            profile = make_adaptive_profile(report)
            add_visual_reviews(bundle, report, profile, runs=(1, 3))
            profile_path = root / "adaptive-profile.json"
            write_profile(profile_path, profile)
            review_path = bundle / "run-02/visual-review.json"

            missing = subprocess.run([sys.executable, "-B", str(TOOL), str(bundle), "--profile",
                                      str(profile_path)], capture_output=True, text=True, check=False)
            self.assertEqual(missing.returncode, 3, missing.stderr)
            missing_qualification = json.loads(missing.stdout)["qualification"]
            self.assertEqual(missing_qualification["status"], "missing_evidence")
            self.assertEqual(missing_qualification["runs"][1]["verdict"], "missing_evidence")

            add_visual_reviews(bundle, report, profile)
            original_review = json.loads(review_path.read_text(encoding="utf-8"))

            malformed_ids: tuple[object, ...] = (True, 1.0)
            for frame_id in malformed_ids:
                with self.subTest(frame_id=frame_id):
                    review = json.loads(json.dumps(original_review))
                    review["samples"][0]["frameId"] = frame_id
                    review_path.write_text(json.dumps(review), encoding="utf-8")
                    result = subprocess.run([sys.executable, "-B", str(TOOL), str(bundle), "--profile",
                                             str(profile_path)], capture_output=True, text=True, check=False)
                    self.assertEqual(result.returncode, 2, result.stderr)
                    qualification = json.loads(result.stdout)["qualification"]
                    self.assertEqual(qualification["status"], "invalid_evidence")
                    self.assertIn("frameId must be an integer", qualification["runs"][1]["reasons"][0])

            mismatched = json.loads(json.dumps(original_review))
            mismatched["samples"][0]["frameId"] = 99
            review_path.write_text(json.dumps(mismatched), encoding="utf-8")
            mismatch_result = subprocess.run([sys.executable, "-B", str(TOOL), str(bundle), "--profile",
                                              str(profile_path)], capture_output=True, text=True, check=False)
            self.assertEqual(mismatch_result.returncode, 2, mismatch_result.stderr)
            mismatch_qualification = json.loads(mismatch_result.stdout)["qualification"]
            self.assertEqual(mismatch_qualification["status"], "invalid_evidence")
            self.assertIn("sample identity or pixel digest does not match",
                          mismatch_qualification["runs"][1]["reasons"][0])

            early = json.loads(json.dumps(original_review))
            captured = datetime.fromisoformat(report["runs"][1]["capturedAtUTC"].replace("Z", "+00:00"))
            early["reviewedAtUTC"] = (captured + timedelta(seconds=244)).isoformat().replace("+00:00", "Z")
            review_path.write_text(json.dumps(early), encoding="utf-8")
            early_result = subprocess.run([sys.executable, "-B", str(TOOL), str(bundle), "--profile",
                                           str(profile_path)], capture_output=True, text=True, check=False)
            self.assertEqual(early_result.returncode, 2, early_result.stderr)
            early_qualification = json.loads(early_result.stdout)["qualification"]
            self.assertEqual(early_qualification["status"], "invalid_evidence")
            self.assertIn("after capture and all sampled pixels are available",
                          early_qualification["runs"][1]["reasons"][0])

    def test_adaptive_profile_rejects_a_missing_tier_sample(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            root = Path(directory)
            bundle = make_bundle(root)
            add_adaptive_produced_frame_ledger(bundle)
            report = reporter.build_report(bundle)
            profile = make_adaptive_profile(report)
            add_visual_reviews(bundle, report, profile)
            profile_path = root / "adaptive-profile.json"
            write_profile(profile_path, profile)

            ledger_root = bundle / "run-02/frame-ledger"
            evidence_path = ledger_root / "producer-evidence.json"
            evidence = json.loads(evidence_path.read_text(encoding="utf-8"))
            sample_path = ledger_root / "visual-samples.csv"
            with sample_path.open(encoding="utf-8", newline="") as handle:
                rows = list(csv.DictReader(handle))
            rows = [row for row in rows if row["internal_tier_id"] != "balanced_1920x1080"]
            _write_csv(sample_path, reporter.VISUAL_SAMPLE_CSV_HEADERS, [[row[key] for key in
                        reporter.VISUAL_SAMPLE_CSV_HEADERS] for row in rows])
            evidence["counts"]["visualSamples"] = len(rows)
            evidence["outputSha256"]["visualSamples"] = hashlib.sha256(sample_path.read_bytes()).hexdigest()
            evidence_path.write_text(json.dumps(evidence, sort_keys=True, separators=(",", ":")) + "\n",
                                     encoding="utf-8")

            result = subprocess.run([sys.executable, "-B", str(TOOL), str(bundle), "--profile",
                                     str(profile_path)], capture_output=True, text=True, check=False)
        self.assertEqual(result.returncode, 3)
        self.assertIn("one post-completion visual sample per presented internal tier", result.stderr)

    def test_adaptive_profile_fails_a_slow_render_measurement(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            root = Path(directory)
            bundle = make_bundle(root)
            add_adaptive_produced_frame_ledger(bundle)
            report = reporter.build_report(bundle)
            profile = make_adaptive_profile(report)
            add_visual_reviews(bundle, report, profile)
            profile_path = root / "adaptive-profile.json"
            write_profile(profile_path, profile)

            ledger_root = bundle / "run-02/frame-ledger"
            frame_path = ledger_root / "rendered-frames.csv"
            with frame_path.open(encoding="utf-8", newline="") as handle:
                rows = list(csv.DictReader(handle))
            gpu_budget = profile["budgets"]["renderGPUms"]["max"]  # type: ignore[index]
            rows[0]["gpu_ms"] = f"{gpu_budget + 1.0:.6f}"
            _write_csv(frame_path, reporter.ADAPTIVE_CSV_HEADERS["rendered-frames.csv"],
                       [[row[key] for key in reporter.ADAPTIVE_CSV_HEADERS["rendered-frames.csv"]]
                        for row in rows])
            refresh_ledger_output_hash(ledger_root, "renderedFrames", "rendered-frames.csv")

            result = subprocess.run([sys.executable, "-B", str(TOOL), str(bundle), "--profile",
                                     str(profile_path)], capture_output=True, text=True, check=False)
        self.assertEqual(result.returncode, 4, result.stderr)
        qualification = json.loads(result.stdout)["qualification"]
        self.assertEqual(qualification["status"], "failed")
        failed_run = qualification["runs"][1]
        self.assertEqual(failed_run["verdict"], "failed")
        gpu_check = next(check for check in failed_run["checks"]
                         if check["metric"] == "timingMs.renderGPU.max")
        self.assertEqual(gpu_check["verdict"], "fail")

    def test_adaptive_8gib_profile_fails_over_limit_process_footprint_measurement(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            root = Path(directory)
            bundle = make_bundle(root)
            add_adaptive_produced_frame_ledger(bundle)
            report = reporter.build_report(bundle)
            profile = make_adaptive_profile(report, profile_id="m1_max_32gb_8gib_game_footprint")
            add_visual_reviews(bundle, report, profile)
            profile_path = root / "adaptive-8gib-profile.json"
            write_profile(profile_path, profile)

            resource_path = bundle / "run-02/resource-samples.csv"
            with resource_path.open(encoding="utf-8", newline="") as handle:
                rows = list(csv.DictReader(handle))
            rows[len(rows) // 2]["process_bytes"] = str(8 * 1024 ** 3 + 1)
            _write_csv(resource_path, reporter.CSV_HEADERS["resource-samples.csv"],
                       [[row[key] for key in reporter.CSV_HEADERS["resource-samples.csv"]] for row in rows])

            result = subprocess.run([sys.executable, "-B", str(TOOL), str(bundle), "--profile",
                                     str(profile_path)], capture_output=True, text=True, check=False)
        self.assertEqual(result.returncode, 4, result.stderr)
        qualification = json.loads(result.stdout)["qualification"]
        self.assertEqual(qualification["status"], "failed")
        self.assertEqual(qualification["tier"], "m1_max_32gb_8gib_game_footprint")
        failed_run = qualification["runs"][1]
        footprint = next(check for check in failed_run["checks"]
                         if check["metric"] == "memoryHighWaterBytes.processPhysicalFootprint")
        self.assertEqual(footprint["threshold"], 8 * 1024 ** 3)
        self.assertEqual(footprint["measured"], 8 * 1024 ** 3 + 1)
        self.assertEqual(footprint["verdict"], "fail")

    def test_adaptive_report_rejects_a_copied_capture_ledger_across_runs(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            add_adaptive_produced_frame_ledger(bundle, reuse_capture_id=True)
            with self.assertRaisesRegex(reporter.BundleError, "unique producer captureId"):
                reporter.build_report(bundle)

    def test_adaptive_report_rejects_reused_input_digest_despite_unique_capture_ids(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            add_adaptive_produced_frame_ledger(bundle, bind_resources=True)
            original = bundle / "run-01/frame-ledger/producer-evidence.json"
            changed = bundle / "run-03/frame-ledger/producer-evidence.json"
            binding_path = bundle / "run-03/resource-binding.json"
            first = json.loads(original.read_bytes())
            third = json.loads(changed.read_bytes())
            binding = json.loads(binding_path.read_bytes())
            self.assertNotEqual(first["captureId"], third["captureId"])
            saved = third["inputSha256"]
            third["inputSha256"] = binding["inputSha256"] = first["inputSha256"]
            changed.write_text(json.dumps(third), encoding="utf-8")
            binding_path.write_text(json.dumps(binding), encoding="utf-8")
            with self.assertRaisesRegex(reporter.BundleError, "unique producer inputSha256"):
                reporter.build_report(bundle)
            third["inputSha256"] = binding["inputSha256"] = saved
            changed.write_text(json.dumps(third), encoding="utf-8")
            binding_path.write_text(json.dumps(binding), encoding="utf-8")
            self.assertEqual(len(reporter.build_report(bundle)["runs"]), 3)

    def test_adaptive_report_rejects_overlap_with_post_window_visual_drain(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            add_adaptive_produced_frame_ledger(bundle)
            path = bundle / "run-02/run.json"
            manifest = json.loads(path.read_bytes())
            for stamp in ("2026-12-03T10:04:00Z", "2026-12-03T10:04:04.499999Z"):
                with self.subTest(stamp=stamp):
                    manifest["capturedAtUTC"] = stamp
                    path.write_text(json.dumps(manifest), encoding="utf-8")
                    with self.assertRaisesRegex(reporter.BundleError, "overlap or are out of order"):
                        reporter.build_report(bundle)
            manifest["capturedAtUTC"] = "2026-12-03T10:04:04.5Z"
            path.write_text(json.dumps(manifest), encoding="utf-8")
            self.assertEqual(len(reporter.build_report(bundle)["runs"]), 3)

    def test_reporter_rejects_mixed_frame_ledger_schema_versions_explicitly(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            add_adaptive_produced_frame_ledger(bundle, run_names=("run-01", "run-02"))
            add_frame_ledger(bundle, run_names=("run-03",))
            with self.assertRaisesRegex(reporter.BundleError, "same schemaVersion"):
                reporter.build_report(bundle)

    def test_adaptive_report_does_not_accept_timing_only_bundle(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            add_adaptive_produced_frame_ledger(bundle)
            ledger_root = bundle / "run-01/frame-ledger"
            evidence_path = ledger_root / "producer-evidence.json"
            evidence = json.loads(evidence_path.read_text(encoding="utf-8"))
            sample_path = ledger_root / "visual-samples.csv"
            with sample_path.open(encoding="utf-8", newline="") as handle:
                rows = list(csv.DictReader(handle))
            rows = [row for row in rows if row["internal_tier_id"] != "balanced_1920x1080"]
            _write_csv(sample_path, reporter.VISUAL_SAMPLE_CSV_HEADERS, [[row[key] for key in
                        reporter.VISUAL_SAMPLE_CSV_HEADERS] for row in rows])
            evidence["counts"]["visualSamples"] = len(rows)
            evidence["outputSha256"]["visualSamples"] = hashlib.sha256(sample_path.read_bytes()).hexdigest()
            evidence_path.write_text(json.dumps(evidence, sort_keys=True, separators=(",", ":")) + "\n",
                                     encoding="utf-8")
            with self.assertRaisesRegex(reporter.MissingEvidenceError, "one post-completion visual sample"):
                reporter.build_report(bundle)

    def test_adaptive_report_reconciles_producer_tier_usage(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            add_adaptive_produced_frame_ledger(bundle)
            path = bundle / "run-01/frame-ledger/producer-evidence.json"
            evidence = json.loads(path.read_bytes())
            tier = evidence["tierUsage"]["balanced_1920x1080"]
            for field, invalid in (("renderedFrames", 2), ("distinctPresentedFrames", True),
                                   ("presentedFreshFrameFPS", 60.0), ("transitionsIntoTier", 0)):
                with self.subTest(field=field):
                    original = tier[field]
                    tier[field] = invalid
                    path.write_text(json.dumps(evidence), encoding="utf-8")
                    with self.assertRaisesRegex(reporter.BundleError, "tierUsage"):
                        reporter.build_report(bundle)
                    tier[field] = original
            path.write_text(json.dumps(evidence), encoding="utf-8")
            reporter.build_report(bundle)

    def test_adaptive_visual_sample_extent_is_bound_to_its_frame(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            add_adaptive_produced_frame_ledger(bundle)
            ledger_root = bundle / "run-01/frame-ledger"
            evidence_path = ledger_root / "producer-evidence.json"
            evidence = json.loads(evidence_path.read_text(encoding="utf-8"))
            sample_path = ledger_root / "visual-samples.csv"
            with sample_path.open(encoding="utf-8", newline="") as handle:
                rows = list(csv.DictReader(handle))
            rows[1]["output_width"] = "4000"
            _write_csv(sample_path, reporter.VISUAL_SAMPLE_CSV_HEADERS, [[row[key] for key in
                        reporter.VISUAL_SAMPLE_CSV_HEADERS] for row in rows])
            evidence["outputSha256"]["visualSamples"] = hashlib.sha256(sample_path.read_bytes()).hexdigest()
            evidence_path.write_text(json.dumps(evidence, sort_keys=True, separators=(",", ":")) + "\n",
                                     encoding="utf-8")
            with self.assertRaisesRegex(reporter.BundleError, "pixel sample extent does not match rendered frame"):
                reporter.build_report(bundle)

    def test_producer_and_manifest_offscreen_counts_must_match(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            add_produced_frame_ledger(bundle)
            run_root = bundle / "run-01"
            _write_csv(run_root / "offscreen.csv", reporter.CSV_HEADERS["offscreen.csv"],
                       [[1, 61.0, 2.0, 3.0]])
            manifest_path = run_root / "run.json"
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            manifest["captureEvidence"]["offscreenSamples"] = 1
            manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
            result = subprocess.run([sys.executable, "-B", str(TOOL), str(bundle)], capture_output=True,
                                    text=True, check=False)
        self.assertEqual(result.returncode, 2)
        self.assertIn("producer evidence.counts.offscreenSamples does not match capture evidence", result.stderr)
        self.assertNotIn('"status": "qualified"', result.stdout)

    def test_legacy_capture_still_requires_offscreen_samples(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            _write_csv(bundle / "run-01/offscreen.csv", reporter.CSV_HEADERS["offscreen.csv"], [])
            with self.assertRaisesRegex(reporter.MissingEvidenceError, "offscreen.csv contains no samples"):
                reporter.build_report(bundle)

    def test_frame_ledger_sidecar_rejects_mismatched_identity_and_output_digest(self) -> None:
        for mismatch in ("route", "output"):
            with self.subTest(mismatch=mismatch), tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
                bundle = make_bundle(Path(directory))
                add_frame_ledger(bundle)
                ledger_root = bundle / "run-01/frame-ledger"
                evidence_path = ledger_root / "producer-evidence.json"
                evidence = json.loads(evidence_path.read_text(encoding="utf-8"))
                if mismatch == "route":
                    evidence["routeSha256"] = "f" * 64
                    expected_error = "routeSha256 does not match run.json"
                else:
                    output_path = ledger_root / "rendered-frames.csv"
                    output_path.write_bytes(output_path.read_bytes() + b"\n")
                    expected_error = "outputSha256.renderedFrames does not match"
                evidence_path.write_text(json.dumps(evidence), encoding="utf-8")
                with self.assertRaisesRegex(reporter.BundleError, expected_error):
                    reporter.build_report(bundle)

    def test_frame_ledger_rejects_csv_replacement_after_digest_preflight(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            bundle = make_bundle(Path(directory))
            add_frame_ledger(bundle)
            original = reporter._read_frame_ledger

            def replace_after_preflight(*args, **kwargs):
                result = original(*args, **kwargs)
                path = result["directory"] / "rendered-frames.csv"
                rows = path.read_bytes().splitlines(keepends=True)
                # A valid-looking numeric row must still match the producer's
                # digest, not merely have the same record count and format.
                fields = rows[1].rstrip(b"\r\n").split(b",")
                fields[2] = b"0.125"
                rows[1] = b",".join(fields) + b"\n"
                path.write_bytes(b"".join(rows))
                return result

            with patch.object(reporter, "_read_frame_ledger", side_effect=replace_after_preflight):
                with self.assertRaisesRegex(reporter.BundleError, "outputSha256.renderedFrames"):
                    reporter.build_report(bundle)

    def test_bounded_artifact_read_rejects_oversize_and_final_symlink(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "artifact"
            path.write_bytes(b"abcd")
            self.assertEqual(reporter._read_bounded(path, 4), b"abcd")
            with self.assertRaisesRegex(reporter.BundleError, "exceeds"):
                reporter._sha256(path, 3)
            link = path.with_name("link")
            link.symlink_to(path)
            with self.assertRaises(reporter.BundleError):
                reporter._read_bounded(link, 4)

    def test_frame_ledger_missing_or_malformed_sidecar_cannot_pass(self) -> None:
        for contents in (None, "{malformed"):
            with self.subTest(contents=contents), tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
                bundle = make_bundle(Path(directory))
                add_frame_ledger(bundle)
                evidence_path = bundle / "run-01/frame-ledger/producer-evidence.json"
                if contents is None:
                    evidence_path.unlink()
                    expected_error = "producer-evidence.json is missing"
                    error_type = reporter.MissingEvidenceError
                else:
                    evidence_path.write_text(contents, encoding="utf-8")
                    expected_error = "not valid UTF-8 JSON"
                    error_type = reporter.BundleError
                with self.assertRaisesRegex(error_type, expected_error):
                    reporter.build_report(bundle)

    def test_synthetic_ledger_sidecar_cannot_bind_to_physical_host_capture(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            root = Path(directory)
            bundle = make_bundle(root)
            add_frame_ledger(bundle)
            report = reporter.build_report(bundle)
            profile = make_profile(report, evidence_scope="physical")
            profile["budgets"]["minimumObservedPresentationFPS"] = 60.0  # type: ignore[index]
            refresh_profile_digest(profile)
            profile_path = root / "physical-profile.json"
            write_profile(profile_path, profile)
            for run_name in reporter.RUN_NAMES:
                evidence_path = bundle / run_name / "frame-ledger/producer-evidence.json"
                evidence = json.loads(evidence_path.read_text(encoding="utf-8"))
                evidence["evidenceScope"] = "synthetic"
                evidence_path.write_text(json.dumps(evidence), encoding="utf-8")
            result = subprocess.run([sys.executable, str(TOOL), str(bundle), "--profile", str(profile_path)],
                                    capture_output=True, text=True, check=False)
        self.assertEqual(result.returncode, 2)
        qualification = json.loads(result.stdout)["qualification"]
        self.assertEqual(qualification["status"], "invalid_evidence")
        self.assertIn("producer frame-ledger evidence is synthetic and cannot satisfy a physical profile",
                      qualification["runs"][0]["reasons"])

    def test_incomplete_frame_ledger_sidecar_is_missing_evidence(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            add_frame_ledger(bundle)
            evidence_path = bundle / "run-01/frame-ledger/producer-evidence.json"
            evidence = json.loads(evidence_path.read_text(encoding="utf-8"))
            evidence["captureEvidenceComplete"] = False
            evidence["diagnostics"] = [{"code": "missing_callbacks", "count": 1}]
            evidence_path.write_text(json.dumps(evidence), encoding="utf-8")
            with self.assertRaisesRegex(reporter.MissingEvidenceError, "producer frame-ledger evidence is incomplete"):
                reporter.build_report(bundle)

    def test_frame_ledger_path_is_required_for_every_run_once_selected(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            add_frame_ledger(bundle)
            manifest_path = bundle / "run-02/run.json"
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            del manifest["frameLedgerPath"]
            manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
            with self.assertRaisesRegex(reporter.MissingEvidenceError, "frameLedgerPath must be present for all three runs"):
                reporter.build_report(bundle)

    def test_reconstructed_m1_max_4k60_requires_v2_sidecars_even_when_all_are_absent(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            make_reconstructed_m1_max_4k60(bundle)
            with self.assertRaisesRegex(reporter.MissingEvidenceError,
                                        "reconstructed M1 Max 4K/60 requires adaptive frame-ledger schema v2"):
                reporter.build_report(bundle)

    def test_reconstructed_m1_max_4k60_requires_v2_sidecars_when_one_is_absent(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            make_reconstructed_m1_max_4k60(bundle)
            add_frame_ledger(bundle)
            manifest_path = bundle / "run-02/run.json"
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            del manifest["frameLedgerPath"]
            manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
            with self.assertRaisesRegex(reporter.MissingEvidenceError,
                                        "reconstructed M1 Max 4K/60 requires adaptive frame-ledger schema v2"):
                reporter.build_report(bundle)

    def test_reconstructed_m1_max_4k60_rejects_v1_sidecars(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-physical-capture-") as directory:
            bundle = make_bundle(Path(directory))
            make_reconstructed_m1_max_4k60(bundle)
            add_frame_ledger(bundle)
            with self.assertRaisesRegex(reporter.BundleError,
                                        "reconstructed M1 Max 4K/60 requires adaptive frame-ledger schema v2"):
                reporter.build_report(bundle)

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
        self.assertIn("frameLedgerPath", schema["properties"])
        self.assertNotIn("frameLedgerPath", schema["required"])
        self.assertEqual(set(schema["properties"]["hostProfile"]["enum"]),
                         {"m1_max_32gb", "base_m1_8gb", "current_device"})
        capture_schema = schema["properties"]["capture"]["properties"]
        self.assertEqual(capture_schema["targetFPS"]["enum"], [30, 60, 120])
        self.assertEqual(capture_schema["outputWidth"], {"type": "integer", "minimum": 1, "maximum": 3840})
        self.assertEqual(capture_schema["outputHeight"], {"type": "integer", "minimum": 1, "maximum": 2160})
        current_rule = next(rule for rule in schema["allOf"] if
                            rule.get("if", {}).get("properties", {}).get("hostProfile") ==
                            {"const": "current_device"})
        self.assertIn("frameLedgerPath", current_rule["then"]["required"])
        current_capture = current_rule["then"]["properties"]["capture"]
        self.assertEqual(current_capture["properties"]["outputMode"], {"const": "native"})
        self.assertEqual(current_capture["properties"]["reconstructionMethod"], {"type": "null"})
        self.assertEqual(current_capture["properties"]["internalWidth"]["maximum"], 3840)
        self.assertEqual(current_capture["properties"]["internalHeight"]["maximum"], 2160)
        self.assertIn("equal internal and output dimensions", current_capture["description"])
        legacy_rule = next(rule for rule in schema["allOf"] if
                           rule.get("if", {}).get("properties", {}).get("hostProfile") ==
                           {"enum": ["m1_max_32gb", "base_m1_8gb"]})
        legacy_capture = legacy_rule["then"]["properties"]["capture"]["properties"]
        self.assertEqual(legacy_capture["outputWidth"], {"const": 3840})
        self.assertEqual(legacy_capture["outputHeight"], {"const": 2160})
        base_rule = next(rule for rule in schema["allOf"] if
                         rule.get("if", {}).get("properties", {}).get("hostProfile") ==
                         {"const": "base_m1_8gb"})
        self.assertEqual(base_rule["then"]["properties"]["capture"]["properties"]["targetFPS"], {"const": 30})
        self.assertEqual(base_rule["then"]["properties"]["capture"]["properties"]["outputMode"],
                         {"const": "reconstructed"})
        self.assertEqual(schema["properties"]["captureEvidence"]["properties"]["offscreenSamples"]["minimum"], 0)
        self.assertEqual(schema["allOf"][-1]["else"]["properties"]["captureEvidence"]["properties"]
                         ["offscreenSamples"]["minimum"], 1)
        adaptive_rule = next(
            rule for rule in schema["allOf"]
            if rule.get("if", {}).get("properties", {}).get("capture", {}).get("properties", {})
            .get("outputMode") == {"const": "reconstructed"}
        )
        self.assertIn("frameLedgerPath", adaptive_rule["then"]["required"])
        self.assertEqual(adaptive_rule["then"]["properties"]["capture"]["properties"]["targetFPS"],
                         {"const": 60})
        self.assertEqual(
            {(pair["properties"]["capture"]["properties"]["internalWidth"]["const"],
              pair["properties"]["capture"]["properties"]["internalHeight"]["const"])
             for pair in adaptive_rule["then"]["oneOf"]},
            {(1920, 1080), (2560, 1440)},
        )


if __name__ == "__main__":
    unittest.main()
