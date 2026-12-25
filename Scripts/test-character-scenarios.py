"""Black-box native checks using a local Character Lab --detail --wardrobe cook."""
from hashlib import sha256
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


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
    for args in [(), ("bad",), ("population", "--actors", "65"), ("population", "--actors", "0"),
                 ("movement", "--actors", "4"), ("replay", "--light", "night", "--light", "studio"),
                 ("anatomy", "--light", "unknown"), ("sustained", "--cycles", "61"),
                 ("sustained", "--cycles", "0"), ("replay", "--record", "x", "--restore", "y")]:
        invoke("--character-lab-check", subject, "--scenario", *args, reject=True)
    report = invoke("--character-lab-controls", subject)
    assert b"shared-actions=passed catalog=3 wardrobe=swapped" in report
    print(report.decode().strip(), flush=True)
    for actor in ("M00", "F00", "M01"):
        for suffix in ("", "-alt"):
            file = cast / (actor + suffix + ".acl")
            course = take(file, "movement")["metrics"]
            grip = take(file, "interaction")["metrics"]
            assert course["maxStanceDriftMM"] <= 5 and course["maxShoePenetrationMM"] < 1
            assert course["searchEvaluated"] + course["searchPruned"] == 270
            assert grip["maxPalmErrorMM"] <= 5 and grip["holdTicks"] == 33
            assert grip["maxRailPenetrationMM"] < 1
            print(file.stem, json.dumps(dict(movement=course, interaction=grip), sort_keys=True), flush=True)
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
