#!/usr/bin/env python3
"""Check the three fixed lighting grids, then exercise the native weather lab offscreen."""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import runpy
import struct
import subprocess
import tempfile

CHECK = runpy.run_path(str(Path(__file__).with_name("test-ibl-hdr-heldout.py")))
MOVING_HASHES, _ = CHECK["fixture_matrix"]("--tent-moving")
VIEWS = {
    "street": (4.3, "city-dusk", MOVING_HASHES["city-dusk"]),
    "threshold": (-1.0, "threshold", "4a86d7f1dcfe19b7e410340a3bebe8db02e6e13cb517c836afc6d620cd22aa59"),
    "inside": (-2.75, "gallery-panels", MOVING_HASHES["gallery-panels"]),
}


# Projected front face minus one pixel on every side.
PROTECTED_PIXELS = {"street": 95, "threshold": 766, "inside": 3019}

# SHA-256 of nine little-endian RGBA32F rows. Independent solid-angle
# summation over the same texels, including the half-energy blend.
DIFFUSE = {
    "street": "39b77a6a95be4381557de2590c57770ae21b1795203da5581d8f63cba5a1935b",
    "threshold": "1d50d064b921dea47069f12886e3dafb16f6fa57b9c3cdc72cd206258d3f5a94",
    "inside": "4c8fab470332fd7df8e967dd597ad3d0441be094c3b702c663348499f4fe5108",
}


def require(condition, reason):
    if not condition:
        raise SystemExit(reason)


def verify_grid(camera, report):
    eye_z, name, digest = VIEWS[camera]

    def direction(column, row):
        return CHECK["normalize"]([0.29 + 0.14 * (column - 2), 0.89 + 0.05 * (row - 2), eye_z + 4.504])

    poses = {}
    for index in range(25):
        v = direction(index % 5, index // 5)
        poses[f"{camera}-{index}"] = ([0, 0, 1], v, v[2])
    CHECK["verify_matrix"](report, "--tent", {name: digest}, poses, [0.35])
    profile = next(p for p in report["metalProfile"]["profiles"] if p["samplesPerProposal"] == 1024)
    gpu = profile["tent"]["shiftedValues"]
    checks = report.get("interleaved")
    require(isinstance(checks, list) and len(checks) == 16, "missing interleaved directions")
    worst = 0.0
    for index, point in enumerate(checks):
        row, column = divmod(index, 4)
        expected = direction(column + 0.5, row + 0.5)
        require(CHECK["finite_rgb"](point.get("viewDirection"))
                and math.dist(expected, point["viewDirection"]) < 1e-8, "cell orientation changed")
        require(all(CHECK["finite_rgb"](point.get(k)) for k in ("coarseOracle", "fineOracle", "reference"))
                and CHECK["verify_oracle_agreement"](point["fineOracle"], point["reference"]),
                "cell reference did not converge")
        start = 5 * row + column
        for values in gpu:
            for component, reference in enumerate(point["reference"]):
                estimate = sum(values[start + j][component] for j in (0, 1, 5, 6)) / 4
                fraction = abs(estimate - reference) / max(0.01, 0.03 * abs(reference))
                require(fraction <= 1, f"{camera} cell {index} interpolation used {fraction:.3%} of limit")
                worst = max(worst, fraction)
    print(f"{camera} 16 cell centers × 8 shifts matched. Peak interpolation error {worst:.3%} of limit.")
    # Exactly one measured shift, never an average or an oracle sample.
    diffuse = report.get("diffuseCoefficients")
    require(isinstance(diffuse, list) and len(diffuse) == 9
            and all(isinstance(c, list) and len(c) == 4 and c[3] == 0
                    and CHECK["finite_rgb"](c[:3]) and max(map(abs, c)) <= 256 for c in diffuse),
            "invalid diffuse coefficients")
    coefficients = b"".join(struct.pack("<ffff", *value) for value in diffuse)
    require(sha(coefficients) == DIFFUSE[camera], "diffuse and specular maps differ")
    return b"".join(struct.pack("<fff", *value) for value in gpu[0]) + coefficients


def verify_lighting(document):
    require(isinstance(document, dict) and document.keys() == VIEWS.keys(), "missing fixed camera")
    payload = b"".join(verify_grid(name, document[name]) for name in VIEWS)
    require(len(payload) == 1332, "unexpected storefront payload")
    return payload


def reference_grid(document, payload):
    # Use the converged midpoint integral, never the candidate's CPU or
    # GPU shifts. Take the diffuse coefficients from the verified input.
    result = bytearray()
    for index, camera in enumerate(VIEWS):
        references = {row["view"]: row["reference"] for row in document[camera]["measurements"]}
        for j in range(25):
            result.extend(struct.pack("<fff", *references[f"{camera}-{j}"]))
        end = (index + 1) * (25 * 3 + 9 * 4) * 4
        result.extend(payload[end - 9 * 16:end])
    require(len(result) == len(payload) and result != payload, "missing independent lighting reference")
    return bytes(result)


def compare_images(reference, candidate, directory, env):
    names = list(candidate["imageSHA256"])
    checker = directory / "compare"
    subprocess.run(["swiftc", "-j", "2", "-O", Path(__file__).with_name("compare-route-png.swift"),
                    "-o", checker], check=True, timeout=120, env=env)

    def inspect(mode, *paths):
        result = json.loads(subprocess.check_output([checker, mode, "960", "540", *paths, *names],
                                                    timeout=30, env=env))
        frames = result["frames"]
        require([row["name"] for row in frames] == names, "reordered image report")
        return {frame["name"]: frame for frame in frames}

    ref_frames = directory / "reference" / "frames"
    candidate_frames = directory / "frames"
    for report, folder in ((reference, ref_frames), (candidate, candidate_frames)):
        hashes = inspect("--inspect-bgra", folder)
        for view in report["views"]:
            for variant in ("filtered", "sky"):
                name = f"{view['camera']}-{variant}.png"
                require(hashes[name]["bgra"] == view[f"{variant}Digest"], f"{name} decoded bytes differ")
    scores = inspect("--quality", ref_frames, candidate_frames)
    for view in candidate["views"]:
        name = view["camera"]
        require(scores[f"{name}-sky.png"]["matched"], f"{name} control changed")
        delta = scores[f"{name}-filtered.png"]["difference"]
        # A tiny receiver must not get a full screen's error allowance.
        per_receiver = delta["rgbMAE"] * 960 * 540 * 255 / view["changed"]
        require(0 <= per_receiver <= 1 and 0.9999 <= delta["blockSSIM"] <= 1,
                f"{name} reference error {per_receiver:.6g} codes, SSIM {delta['blockSSIM']:.8f}")
        print(f"{name} reference {per_receiver:.6g} codes per changed pixel channel, "
              f"full-frame SSIM {delta['blockSSIM']:.8f}")
    return scores


def metrics(samples):
    require(isinstance(samples, list) and len(samples) == 60 and all(
        CHECK["finite_rgb"](values) and min(values) > 0 and values[2] >= values[0]
        for values in samples), "invalid frame times")
    summary = {}
    for column, name in enumerate(("cpu", "gpu", "wall")):
        ordered = sorted(row[column] for row in samples)
        summary[name] = [ordered[math.ceil(f * len(samples)) - 1] for f in (0.5, 0.95, 0.99)]
    require(summary["cpu"][1] < 5 and summary["gpu"][1] < 33.34, f"p95 over budget {summary}")
    return summary


def sha(data):
    return hashlib.sha256(data).hexdigest()


def verify_scene(scene, digest, device, captures, *, reference=False):
    require(scene.get("device") == device and device and scene.get("inputSHA256") == digest,
            "different device or lighting")
    require((scene.get("width"), scene.get("height"), scene.get("meshCount"),
             scene.get("frames"), scene.get("liveLeases")) == (960, 540, 15, 454, 0),
            "workload or drain mismatch")
    require(scene.get("shader") == "source", "unmatched scene shader")
    require(scene.get("rejectedReplacement") is True and scene.get("recoveredReplacement") is True,
            "missing live replacement control")
    for key, limit in [("peakLogicalBytes", 256), ("peakEstimatedBytes", 256),
                       ("peakStagingBytes", 64), ("rendererBytes", 48)]:
        require(type(scene.get(key)) is int and 0 < scene[key] <= limit << 20, f"{key} exceeded")
    require(type(scene.get("peakRSSBytes")) is int and 0 < scene["peakRSSBytes"] <= 512 << 20
            and type(scene.get("peakSampledMetalBytes")) is int and scene["peakSampledMetalBytes"] > 0,
            "invalid process peak or device allocation")
    rows = scene.get("views")
    require(isinstance(rows, list) and [v["camera"] for v in rows] == list(VIEWS),
            "missing or reordered camera")
    images = set()
    seen = set()
    for row in rows:
        name = row["camera"]
        require(all(type(row[k]) is int for k in ("changed", "white", "maximumCodeChange", "linearPixels"))
                and 32 <= row["changed"] <= 960 * 540 and 0 <= row["white"] * 100 <= row["changed"]
                and 2 <= row["maximumCodeChange"] <= 255 and 32 <= row["linearPixels"] <= 960 * 540
                and type(row["maximumLinearFraction"]) in (float, int)
                and type(row["maximumLinearError"]) in (float, int)
                and 0 <= row["maximumLinearFraction"] <= 1
                and 0 <= row["maximumLinearError"] <= 0.96, f"{name} receiver")
        require(type(row["wet"]) is int and 0 <= row["wet"] <= 960 * 540, "missing dry control")
        if name == "street":
            require(row["wet"] >= 32, "rain did not cover exposed paving")
        else:
            require(row["wet"] == 0, f"wetness leaked at {name}")
        print(f"{name} wet vs dry {row['wet']} pixels. Without shelter {row['unmasked']} pixels.")
        # The side glass is outside the two closer cameras. With no
        # exposed water, reflection-panel extents cannot affect the dry view.
        for control in ("panel", "glass"):
            require(type(row[control]) is int and 0 <= row[control] <= 960 * 540
                    and (row[control] > 0) == (name == "street"), f"{name} {control} coverage")
        # The two inward views see sheltered geometry. Require a positive
        # directional response at the same camera with the blocker removed.
        require(type(row["sun"]) is int and 0 <= row["sun"] <= 960 * 540
                and (row["sun"] > 0) == (name == "street")
                and type(row["doorOpen"]) is int and 1 <= row["doorOpen"] <= 9
                and type(row["protectedPixels"]) is int
                and row["protectedPixels"] == row["linearPixels"] == PROTECTED_PIXELS[name]
                and isinstance(row["sunRows"], list)
                and all(type(y) is int and 0 <= y < 540 for y in row["sunRows"])
                and sorted(set(row["sunRows"])) == row["sunRows"]
                and len(row["sunRows"]) <= row["sun"] <= len(row["sunRows"]) * 960,
                f"{name} directional visibility")
        print(f"{name} covered sun {row['sun']}, open sun {row['sunOpen']}, "
              f"open oak {row['doorOpen']}/9, protected {row['protectedPixels']}")
        for control in ("local", "diffuse", "shadow", "unmasked", "dimmer", "sunOpen", "haze", "bounce"):
            require(type(row[control]) is int and 0 < row[control] <= 960 * 540,
                    f"{name} unchanged {control} control")
        print(f"{name} {row['changed']} receiver pixels, {row['white']} white, "
              f"linear peak error {row['maximumLinearError']:.6g} over {row['linearPixels']} pixels, "
              f"at most {row['maximumLinearFraction']:.3%} of limit")
        for variant, field in (("sky", "baselineMS"), ("filtered", "filteredMS")):
            timing = metrics(row[field])
            if not reference:
                print(f"{name} {variant} ms p50, p95, p99 {timing}")
            label = f"{name}-{variant}.png"
            images.add(label)
            pixels = row[f"{variant}Digest"]
            require(len(pixels) == 64 and all(c in "0123456789abcdef" for c in pixels)
                    and pixels not in seen, f"{label} invalid or repeated raw frame digest")
            seen.add(pixels)
            file = captures / label
            require(file.is_file() and not file.is_symlink() and 0 < file.stat().st_size <= 4 * 960 * 540,
                    f"{label} invalid capture")
            image = file.read_bytes()
            require(scene["imageSHA256"].get(label) == sha(image), f"{label} changed after capture")
            require(image.startswith(b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR" + struct.pack(">II", 960, 540)),
                    f"{label} image type or size")
            print(label, sha(image))
    require({p.name for p in captures.iterdir()} == images == scene["imageSHA256"].keys(),
            "unexpected files in capture directory or report")
    print(f"{device} {scene['frames']} offscreen Metal frames. Peak ledger estimate "
          f"{scene['peakEstimatedBytes']} bytes, peak RSS {scene['peakRSSBytes']} bytes.")


def exercise(executable, payload, directory, captures, environment):
    path = directory / "lighting.f32"
    path.write_bytes(payload)
    digest = sha(payload)

    def command(file, key):
        return [executable, "--snapshot-weather-check", "--specular", file, key]

    env = dict(environment, AEGIS_WEATHER_EVIDENCE_DIR=str(captures))
    for name, data in (
        ("truncated", payload[:-1]), ("oversized", payload + b"\0"),
        ("symlink", payload), ("stale", payload),
        ("nonfinite", struct.pack("<f", math.nan) + payload[4:]),
        ("negative", struct.pack("<f", -1) + payload[4:]),
        ("excess", struct.pack("<f", 33) + payload[4:]),
        ("malformed-sh", payload[:-4] + struct.pack("<f", 1)),
    ):
        invalid = directory / name
        if name == "symlink":
            invalid.symlink_to(path)
        else:
            invalid.write_bytes(data)
        result = subprocess.run(command(invalid, "0" * 64 if name == "stale" else sha(data)),
                                env=env, capture_output=True, timeout=10)
        require(result.returncode == 1 and b"Invalid lighting" in result.stderr
                and os.fsencode(invalid) not in result.stderr and not result.stdout
                and not any(captures.iterdir()), f"{name} was not safely rejected")
    print("Eight invalid replacements were rejected before capture.")
    return subprocess.check_output(command(path, digest), env=env, timeout=90)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("benchmark", type=Path)
    parser.add_argument("demo", type=Path)
    parser.add_argument("--evidence", type=Path, help="new directory for reports, lighting and paired PNGs")
    args = parser.parse_args()
    if args.evidence:
        require(not os.path.lexists(args.evidence), "evidence directory already exists")
    env = {k: v for k, v in os.environ.items() if not k.startswith("AEGIS_")}
    with tempfile.TemporaryDirectory() as temp:
        directory = Path(temp)
        captures = directory / "frames"
        captures.mkdir()
        lighting = subprocess.check_output([args.benchmark.resolve(), "--ibl-hdr-storefront-report"],
                                           env=env, timeout=240)
        document = json.loads(lighting)
        payload = verify_lighting(document)
        devices = {row["metalProfile"]["deviceName"] for row in document.values()}
        require(len(devices) == 1, "mismatched lighting devices")
        device = devices.pop()
        result = exercise(args.demo.resolve(), payload, directory, captures, env)
        scene = json.loads(result)
        verify_scene(scene, sha(payload), device, captures)
        oracle = reference_grid(document, payload)
        reference = directory / "reference"
        ref_frames = reference / "frames"
        ref_frames.mkdir(parents=True)
        print("Independent quadrature at the same grid nodes")
        ref_result = exercise(args.demo.resolve(), oracle, reference, ref_frames, env)
        ref_scene = json.loads(ref_result)
        verify_scene(ref_scene, sha(oracle), device, ref_frames, reference=True)
        scores = compare_images(ref_scene, scene, directory, env)
        if args.evidence:
            args.evidence.mkdir(mode=0o700)
            (args.evidence / "reference").mkdir()
            reports = {"lighting.json": lighting, "lighting.f32": payload, "scene.json": result,
                       "reference/scene.json": ref_result, "reference/lighting.f32": oracle,
                       "comparison.json": (json.dumps(scores, indent=2, sort_keys=True) + "\n").encode()}
            for name, data in reports.items():
                with (args.evidence / name).open("xb") as file:
                    file.write(data)
            for folder, prefix in ((captures, args.evidence), (ref_frames, args.evidence / "reference")):
                for source in folder.iterdir():
                    with (prefix / source.name).open("xb") as file:
                        file.write(source.read_bytes())


if __name__ == "__main__":
    main()
