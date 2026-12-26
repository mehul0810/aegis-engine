"""Black-box native checks using a local Character Lab --detail --wardrobe cook."""
from hashlib import sha256
import json
import math
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile


def check_anatomy(metrics, entry):
    # The cook catalog is a transport oracle, not independent anatomy evidence.
    points = entry["landmarksCM"]
    names = {0: "pelvis", 1: "spine-3", 2: "spine-1", 3: "neck", 4: "head"}
    for base, side in ((5, "l-"), (15, "r-")):
        for offset, joint in enumerate(("upper-leg", "knee", "ankle", "shoulder", "elbow", "hand")):
            names[base + offset] = side + joint
    def vector(key):
        return [metrics[key + axis + "CM"] for axis in "XYZ"]
    for i, name in names.items():
        assert math.dist(vector(f"joint{i}"), points[name]) <= 0.01, name
    total = metrics["authoredMassKG"]
    assert abs(total - 70 * (entry["preset"][0] / 175) ** 3) <= 1e-5
    parts = [i for i in names if i != 3]
    assert abs(sum(metrics[f"segment{i}KG"] for i in parts) - total) <= 1e-5
    def segment(i, fraction, expected):
        assert math.dist(vector(f"segment{i}"), expected) <= .01, i
        assert abs(metrics[f"segment{i}KG"] - fraction * total) <= 1e-5, i

    lengths = [math.dist(points[names[i]], points[names[i+1]]) for i in range(3)]
    for i, length in enumerate(lengths):
        a, b = points[names[i]], points[names[i+1]]
        segment(i, .497 * length / sum(lengths), [(x+y)/2 for x, y in zip(a,b)])
    segment(4, .081, points["head"])
    scale = entry["preset"][0] / 175
    for base in (5, 15):
        x, y, z = points[names[base+2]]
        segment(base+2, .0145, (x, y/2, z + 5*scale))
        x, y, z = points[names[base+5]]
        segment(base+5, .006, (x, y - 4*scale, z + 4*scale))
        for offset, fraction, center in ((0, .1, .433), (1, .0465, .433),
                                         (3, .028, .436), (4, .016, .430)):
            i = base + offset
            start, end = points[names[i]], points[names[i + 1]]
            expected = [a + (b - a) * center for a, b in zip(start, end)]
            segment(i, fraction, expected)
    assert 0 < metrics["restCenterHeightCM"] < entry["preset"][0]


def verify(demo, cast):
    env = os.environ.copy()
    env.pop("AEGIS_WEATHER_EVIDENCE_DIR", None)

    def invoke(*args, reject=False):
        child = subprocess.run([demo, *args], capture_output=True, env=env, timeout=90)
        if reject:
            if child.returncode != 1 or child.stdout or b"private-sentinel" in child.stderr:
                raise RuntimeError(("expected clean rejection", child.returncode))
        elif child.returncode:
            raise RuntimeError(("unexpected failure", child.returncode, child.stderr[:128]))
        return child.stdout

    def take(file, scenario, *args):
        result = json.loads(invoke("--character-lab-check", file, "--scenario", scenario, *args))
        assert result["status"] == "passed" and result["scenario"] == scenario
        assert result["outstandingLeases"] == 0 and result["resetExact"] is True
        assert result["presentedFrames"] == 0 and result["scope"] == "offscreenDiagnostic"
        with file.open("rb") as stream:
            assert result["assetSHA256"] == sha256(stream.read((32 << 20) + 1)).hexdigest()
        return result

    subject = cast / "F00.acl"
    for args in [(), ("bad",), ("movement", "--view", "listener"), ("conversation", "--view", "bad"),
                 ("conversation", "--frames", "exchange", "--view", "listener"),
                 ("population", "--frames", "exchange"), ("population", "--actors", "65"), ("population", "--actors", "0"),
                 ("movement", "--frames", "exchange"), ("movement", "--frames", "all", "--actors", "4"),
                 ("movement", "--frames", "all", "--frames", "all"), ("recovery", "--frames", "all"),
                 ("movement", "--actors", "4"), ("replay", "--light", "night", "--light", "studio"),
                 ("anatomy", "--light", "unknown"), ("sustained", "--cycles", "61"),
                 ("sustained", "--cycles", "0"), ("replay", "--record", "x", "--restore", "y")]:
        invoke("--character-lab-check", subject, "--scenario", *args, reject=True)
    report = invoke("--character-lab-controls", subject)
    assert b"shared-actions=passed catalog=3 wardrobe=swapped" in report
    print(report.decode().strip(), flush=True)
    catalog = json.loads((cast / "catalog.json").read_text())
    # A valid checksum cannot make a knee above its hip a valid rest fit.
    with tempfile.TemporaryDirectory() as tmp:
        inverted = bytearray(subject.read_bytes())
        hip_y = struct.unpack_from("<f", inverted, 12 + 5 * 12 + 4)[0]
        struct.pack_into("<f", inverted, 12 + 6 * 12 + 4, hip_y + 1)
        inverted[-32:] = sha256(inverted[:-32]).digest()
        invalid = Path(tmp) / "F00.acl"
        invalid.write_bytes(inverted)
        invoke("--character-lab-check", invalid, "--scenario", "anatomy", reject=True)
        take(subject, "anatomy")
    for actor in ("M00", "F00", "M01"):
        for suffix in ("", "-alt"):
            file = cast / (actor + suffix + ".acl")
            anatomy = take(file, "anatomy")
            entry = catalog[file.stem]
            assert anatomy["assetSHA256"] == entry["sha256"]
            check_anatomy(anatomy["metrics"], entry)
            movement = take(file, "movement")
            if file == subject:
                full = take(file, "movement", "--frames", "all")
                frames = full["pixelsSHA256"]
                assert full["frameCount"] == 96 and set(frames) == set(map(str, range(96)))
                assert len({frames[t] for t in ("46", "58", "70")}) == 3
                assert movement["frameCount"] == 8 and movement["pixelsSHA256"] == {
                    str(t): frames[str(t)] for t in (0, 12, 34, 52, 62, 77, 86, 95)
                }
                assert full["metrics"] == movement["metrics"]
            course = movement["metrics"]
            grip = take(file, "interaction")["metrics"]
            assert course["maxStanceDriftMM"] <= 5 and course["maxShoePenetrationMM"] < 1
            assert 0 < course["peakPelvisTransferMM"] <= 20 and course["shiftedTicks"] > 0
            assert course["meanLateralCOMGainMM"] > 0 and course["worstLateralCOMGainMM"] >= 0
            assert 5 < course["peakToeLiftDegrees"] <= 7.01
            assert 2 < course["peakToeDipDegrees"] <= 2.51
            assert course["matchedTakes"] == 2
            assert course["searchEvaluated"] + course["searchPruned"] == 270
            assert grip["maxPalmErrorMM"] <= 5 and grip["holdTicks"] == 33
            assert grip["maxRailPenetrationMM"] < 1
            print(file.stem, json.dumps(dict(movement=course, interaction=grip), sort_keys=True), flush=True)
    weather = take(subject, "environment")["metrics"]
    assert 0 < weather["dryingWetness"] < weather["rainStopWetness"] <= 1
    assert 0 < weather["effortAtRest"] < weather["effortAtStop"] <= 1
    assert .001 < weather["armCorrectiveProbeMM"] <= 4.01
    for side in ("left", "right"):
        assert .001 < weather[side + "TissueMM"] <= 2
    speaking = take(subject, "conversation")["metrics"]
    assert speaking["blinkClosures"] == 3
    route = take(subject, "conversation", "--frames", "exchange")
    assert route["exchange"] and route["routeActorIndex"] == 1
    assert route["routeAssetSHA256"] == route["castSHA256"][1] == catalog["M00"]["sha256"]
    assert route["frameCount"] == 720 and len(route["pixelsSHA256"]) == 720
    assert route["metrics"]["routePalmErrorMM"] <= 5
    assert route["metrics"]["routeRailIntrusionMM"] < 1
    assert route["metrics"]["routeStanceDriftMM"] <= 5
    assert route["metrics"]["routeRootStepCM"] < 8
    listener = take(subject, "conversation", "--view", "listener")
    assert listener["listenerView"] and listener["metrics"] == speaking
    assert (listener["width"], listener["height"]) == (640, 896)
    assert listener["pixelsSHA256"]["12"] != listener["pixelsSHA256"]["18"]
    for fit in ("", "fit1.", "fit2."):
        assert speaking[fit + "distractionActorTicks"] == 36
        assert speaking[fit + "ankleDriftMM"] < 1
        assert 10 < speaking[fit + "standingShiftMM"] < 12
        assert .001 < speaking[fit + "foreheadMM"] < 1
        for side in ("left", "right"):
            assert .001 < speaking[fit + side + "DeltoidMM"] < 3
    for side in ("left", "right"):
        assert .001 < speaking[side + "CheekMM"] <= 2.5
    assert take(subject, "population")["metrics"]["blinkCadenceChecks"] == 288
    with tempfile.TemporaryDirectory() as tmp:
        slot = Path(tmp) / "private-sentinel"
        saved = take(subject, "replay", "--record", slot)
        assert saved["replayMode"] == "record"
        files = list(slot.iterdir())
        assert len(files) == 1
        data = files[0].read_bytes()
        invoke("--character-lab-check", subject, "--scenario", "replay", "--record", slot, reject=True)
        assert list(slot.iterdir()) == files and files[0].read_bytes() == data
        invoke("--character-lab-check", cast/"M00.acl", "--scenario", "replay", "--restore", slot, reject=True)
        for broken in (data[:-1], bytes([data[0] ^ 1]) + data[1:]):
            files[0].write_bytes(broken)
            invoke("--character-lab-check", subject, "--scenario", "replay", "--restore", slot, reject=True)
            assert files[0].read_bytes() == broken
        files[0].write_bytes(data)
        restored = take(subject, "replay", "--restore", slot)
        assert restored["replayMode"] == "restore" and restored["metrics"]["matchedAfterRestore"] == 62
        assert saved["pixelsSHA256"] == restored["pixelsSHA256"]
        print("Fresh process replay matched 62 ticks after interrupted fade. Checkpoint SHA256", sha256(data).hexdigest())


if __name__ == "__main__":
    verify(*map(Path, sys.argv[1:]))
