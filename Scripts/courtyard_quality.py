"""Bounded, local Courtyard House checks. All evidence is scoped to this route."""
from hashlib import sha256
import json
from pathlib import Path
import re
import subprocess

SCRIPTS = Path(__file__).resolve().parent
FIXTURES = SCRIPTS.parent / "Samples/NativeWindow/HouseFixtures"
VIEWS = ("approach garden street parking cockpit passenger living lounge kitchen suite "
         "evening night rain deck open pool hero partner partnerSwap portraitF portraitM smileF smileM").split()
FACES = ("portraitF", "portraitM", "smileF", "smileM")
PHOTO_VIEWS = ("garden", "parking", "lounge", "kitchen")
LIMITS = dict(rgbMAE=0.01, blockSSIM=0.97, centerMAE=0.02)
UHD = (3840, 2160)
SMALL = (960, 540)


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def check_paths(root, output, baseline):
    require(root not in output.parents and root != output, "output must be outside this checkout")
    if baseline:
        require(baseline.is_dir() and output not in baseline.resolve().parents and baseline.resolve() != output,
                "supply an existing independent baseline")


def digest(path, limit):
    require(not path.is_symlink() and path.is_file() and 0 < path.stat().st_size <= limit,
            f"missing or oversized {path.name}")
    with path.open("rb") as handle:
        data = handle.read(limit+1)
    require(0 < len(data) <= limit, f"size changed for {path.name}")
    return sha256(data).hexdigest()


def compare(reader, first, second, views, size, sequence=False):
    # Keep each process below the checkpoint reader's 64 MP limit.
    n = min(32, (64 << 20) // (size[0]*size[1]))
    require(not sequence or len(views) <= n, "sequence cannot cross a batch boundary")
    frames = []
    for i in range(0, len(views), n):
        command = [reader, "--sequence" if sequence else "--quality", *map(str, size),
                   first, second, *(v+".png" for v in views[i:i+n])]
        frames.extend(json.loads(subprocess.check_output(command, timeout=180))["frames"])
    return frames


def regressions(frames, exact=False):
    failures = []
    for frame in frames:
        view = Path(frame["name"]).stem
        values = frame["difference"]
        if exact and not frame["matched"]:
            failures.append(f"{view} replay changed at {frame['firstChange']}")
        if values["rgbMAE"] > LIMITS["rgbMAE"] or values["blockSSIM"] < LIMITS["blockSSIM"]:
            failures.append(f"{view} color or structure")
        if view in FACES and values["centerMAE"] > LIMITS["centerMAE"]:
            failures.append(f"{view} face detail")
    return failures


def photos(reader, references, current, size):
    # Operator-supplied registered photos stay outside the repository and CI.
    # The manifest records the source and usage basis, never a realism score.
    path = references / "references.json"
    pin = digest(path, 16384)
    packet = json.loads(path.read_bytes())
    require(isinstance(packet, dict) and set(packet) == set(PHOTO_VIEWS), "incomplete photo set")
    for view, entry in packet.items():
        require(isinstance(entry, dict) and entry.get("kind") == "registered photograph"
                and all(isinstance(entry.get(k), str) and entry[k].strip() for k in ("source", "rights", "alignment"))
                and entry.get("sha256") == digest(references / (view+".png"), 32 << 20),
                f"missing provenance or changed photo for {view}")
    frames = compare(reader, references, current, PHOTO_VIEWS, size)
    for frame in frames:
        require(not frame["matched"] and frame["reference"]["pngSHA256"] ==
                packet[Path(frame["name"]).stem]["sha256"], "render reused or changed photo")
    return {"manifestSHA256": pin, "frames": frames, "status": "manual review required"}


def views_for(size):
    return VIEWS + ["poolTrace", "poolTraceSRGB"] + ([] if size == UHD else ["frontTrace"])


def distinct(hashes):
    for group in (FACES, ("partner", "partnerSwap"), ("evening", "night", "rain", "garden")):
        require(len({hashes[v] for v in group}) == len(group), "duplicate character or lighting capture")


def inspect_small(directory):
    # Hosted smoke uses the same strict PNG decoder as the full replay.
    frames = json.loads(subprocess.check_output(
        ["swift", SCRIPTS/"compare-route-png.swift", "--inspect", *map(str, SMALL), directory,
         *(v+".png" for v in views_for(SMALL))], timeout=90))["frames"]
    distinct({Path(f["name"]).stem: f["rgba"] for f in frames})


def check_route(directory, log, size):
    require("Home route passed" in log and "16 frames with readback" in log and
            f"{size[0]}x{size[1]} raster" in log, "incomplete route")
    durations = re.findall(r"12 pan frames with synchronous readback ([0-9.]+) seconds", log)
    require(len(durations) == 1 and 0 < float(durations[0]) < 420, "missing pan measurement")
    memory = re.findall(r"House logical renderer resources: (\d+) bytes", log)
    require(len(memory) == 1 and 0 < int(memory[0]) <= 64 << 20, "renderer budget")
    coverage = {}
    counts = re.findall(r"Greeting lower face: (\d+)/(\d+) pixels", log)
    area = (2*(size[1]//20))**2
    require(len(counts) == 2 and all(int(b) == area and area//20 <= int(a) <= area
                                    for a, b in counts), "greeting coverage")
    for return_type in ("floor return", "deck sky"):
        entries = re.findall(r"Portrait " + return_type + r": (\d+)/(\d+) pixels", log)
        require(len(entries) == 2 and all(int(b) == area and area//4 <= int(a) <= area
                                          for a, b in entries), f"invalid {return_type} coverage")
        coverage[return_type] = [int(a)/area for a, _ in entries]
    hashes = {v: digest(directory / (v+".png"), 32 << 20) for v in views_for(size)}
    distinct(hashes)
    return {"rendererBytes": int(memory[0]), "panReadbackMS": float(durations[0])*1000,
            "lightingCoverage": coverage,
            "expressionCoverage": [int(a)/area for a, _ in counts], "pngSHA256": hashes}


def check_assets(root=FIXTURES):
    """Audit the packaged assets, independent of the offline Blender application."""
    import base64
    import math

    result = {}
    for sex in ("female", "male"):
        for pose in ("portrait", "greeting", "distant"):
            name = f"{sex}-{pose}"
            file = root / (name+".mesh.json")
            pin = digest(file, 768*1024)
            data = json.loads(file.read_bytes())
            points, indices = data["vertices"], data["indices"]
            require(0 < len(points) <= 4096 and 0 < len(indices) <= 12288 and len(indices)%3 == 0
                    and all(type(i) is int and 0 <= i < len(points) for i in indices), f"{name} topology")
            require(all(len(p) == 8 and all(math.isfinite(v) for v in p)
                        and abs(math.hypot(*p[3:6])-1) < .001 and 0 <= min(p[6:]) <= max(p[6:]) <= 1
                        for p in points), f"{name} normals or UV")
            materials = data["materials"]
            require([m["id"] for m in materials] == [0, 1, 2, 3] and
                    [s["material"] for s in data["submeshes"]] == [0, 1, 2, 3], f"{name} material slots")
            cursor = 0
            for part in data["submeshes"]:
                length = part["indexCount"]
                require(part["indexStart"] == cursor and type(length) is int and length > 0 and length%3 == 0,
                        f"{name} invalid submesh")
                cursor += length
            require(cursor == len(indices), f"{name} incomplete submeshes")
            for slot, width in ((0, 256), (1, 64), (3, 128)):
                tex = materials[slot]["baseColor"]
                rgba = base64.b64decode(tex["srgbRGBA"], validate=True)
                require(tex["width"] == tex["height"] == width and len(rgba) == width*width*4
                        and max(rgba[::4])-min(rgba[::4]) > 8, f"{name} texture {slot}")
            result[name] = {"sha256": pin, "triangles": len(indices)//3}
            if pose == "portrait":
                idle = data
            if pose == "greeting":
                require(all(data[k] == idle[k] for k in ("indices", "materials", "submeshes"))
                        and len(points) == len(idle["vertices"]), f"{name} binding")
                distances = []
                for p, q in zip(points, idle["vertices"]):
                    require(p[6:] == q[6:] and (q[1] > 0 or p == q), f"{name} UV or neck moved")
                    distances.append(math.dist(p[:3], q[:3]))
                for part in data["submeshes"][1::2]:
                    start = part["indexStart"]
                    require(all(points[i] == idle["vertices"][i] for i in indices[start:start+part["indexCount"]]),
                            f"{name} eye or hair moved")
                require(.4 <= max(distances) <= .8, f"{name} expression range")
                result[name]["peakMM"] = max(distances)*10
    return result


TEMPORAL = (0, 15, 16, 17, 18, 19, 20, 21)
FX_LIMITS = dict(rgbMAE=.035, blockSSIM=.85, temporalResidualMAE=.045)


def temporal_failures(frames):
    failures = []
    for frame in frames:
        values = frame["difference"]
        if values["rgbMAE"] > FX_LIMITS["rgbMAE"] or values["blockSSIM"] < FX_LIMITS["blockSSIM"]:
            failures.append(frame["name"] + " reconstruction")
        if values.get("temporalResidualMAE", 0) > FX_LIMITS["temporalResidualMAE"]:
            failures.append(frame["name"] + " temporal residual")
    return failures


def temporal(reader, output):
    # Move only this invocation's new outputs. Keep paired names identical
    # so the existing bounded PNG reader can compare them without aliases.
    raw = output / "paired"
    for channel in ("native", "metalFX"):
        destination = output / channel
        destination.mkdir()
        for i in TEMPORAL:
            (raw / f"{channel}{i}.png").rename(destination / f"{i}.png")
    first, second = output / "native", output / "metalFX"
    frames = compare(reader, first, second, ["0", "15", "16"], UHD)
    # Never difference across cuts or skipped frames.
    frames += compare(reader, first, second, ["17", "18", "19", "20"], UHD, sequence=True)
    frames += compare(reader, first, second, ["21"], UHD)
    by_number = {int(Path(f["name"]).stem): f for f in frames}
    failures = temporal_failures(frames)
    for key in ("reference", "candidate"):
        for a, b in ((0, 16), (17, 21)):
            if by_number[a][key+"RGBA"] != by_number[b][key+"RGBA"]:
                failures.append(f"{key} cut replay {a} to {b}")
    if by_number[19]["referenceRGBA"] != by_number[20]["referenceRGBA"]:
        failures.append("stationary native drift")
    return frames, failures


def physical_report(bundle, profile, revision, binary):
    """Only the canonical evaluator may interpret a three-run capture."""
    import sys
    command = [sys.executable, "-B", SCRIPTS/"report-physical-mac-captures.py", bundle, "--profile", profile]
    run = subprocess.run(command, capture_output=True, timeout=240)
    require(run.returncode in (0, 3, 4) and run.stdout, "physical evidence rejected or incomplete")
    report = json.loads(run.stdout)
    target = report["target"]
    require(report["source"]["commit"] == revision and report["source"]["binarySha256"] == binary
            and report["workload"]["sceneId"] == "courtyard-house"
            and target["outputPixels"] == {"width": 3840, "height": 2160} and target["targetFPS"] == 60,
            "physical source, workload or target mismatch")
    return {"profileStatus": report["qualification"]["status"], "target": target,
            "profileSHA256": digest(profile, 1 << 20), "route": report["route"],
            "workload": report["workload"], "protocol": report["protocol"],
            "runs": [{k: r[k] for k in ("timingMs", "observedDistinctPresentedFrameFPS",
                       "memoryHighWaterBytes", "hitches", "thermal", "repeatedFramePresentations")}
                     for r in report["runs"]]}


def hardware(demo, output):
    import sys
    raw = subprocess.check_output([demo, "--hardware-report"], timeout=30)
    path = output/"hardware.json"
    path.write_bytes(raw)
    info = json.loads(raw)
    status = subprocess.run([sys.executable, "-B", SCRIPTS/"report-physical-mac-captures.py",
                             "--preflight-m1-max-4k60", path], capture_output=True, text=True, timeout=30)
    require(status.returncode in (0, 2), "hardware preflight failed")
    return {"display": info["display"], "gpu": info["gpu"]["name"], "os": info["macOSVersion"],
            "preflight": "eligible" if status.returncode == 0 else "ineligible",
            "detail": status.stderr.strip(), "thermal": info["thermalState"]}


def package_pins(demo, root):
    pins = {}
    for source, glob, bundle, prefix in (
            (FIXTURES, "*", "AegisDemo", "HouseFixtures"),
            (root/"Shaders", "*/*.metal", "AegisMetal", "")):
        directory = demo.parent / f"AegisEngine_{bundle}.bundle/Contents/Resources" / prefix
        for path in sorted(source.glob(glob)):
            if path.name.endswith((".mesh.json", ".surface", ".metal")):
                pin = digest(path, 16 << 20)
                require(digest(directory/path.relative_to(source), 16 << 20) == pin, f"stale bundle {path.name}")
                pins[str(path.relative_to(root))] = pin
    return pins
