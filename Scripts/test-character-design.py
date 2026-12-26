"""Exercise the packaged macOS editor and its JSON projects in independent processes."""
from hashlib import sha256
from pathlib import Path
import json
import os
import subprocess
import sys
import tempfile


def check(demo, cast):
    def run(folder, actor, source=None, reject=False, args=(), pack=None):
        cmd = [demo, "--character-lab-design-check", pack or cast / (actor + ".acl")]
        if source is not None:
            cmd += ["--project", source]
        before = set(folder.iterdir()) if reject else None
        child = subprocess.run(cmd + list(args), env=dict(os.environ, AEGIS_WEATHER_EVIDENCE_DIR=str(folder)),
                               capture_output=True, timeout=120)
        if reject:
            assert child.returncode == 1 and not child.stdout
            assert b"private-sentinel" not in child.stderr
            assert set(folder.iterdir()) == before
        else:
            assert child.returncode == 0, (child.returncode, child.stdout[:256], child.stderr[:256])
        return child.stdout.decode()

    with tempfile.TemporaryDirectory(prefix="character-creator-") as tmp:
        work = Path(tmp)
        for subject in ["F00", "M00", "M01", "F00-alt", "M00-alt", "M01-alt"]:
            folder = work / subject
            folder.mkdir()
            report = run(folder, subject)
            assert "design=passed" in report and "reset=exact" in report
            project = folder / "example.character.json"
            data = json.loads(project.read_bytes())
            assert data["source"] == list(sha256((cast / (subject + ".acl")).read_bytes()).digest())
            assert data["base"] == subject[:3] and data["alternate"] == subject.endswith("-alt")
            assert "opened=" in run(folder, "M01" if subject[:3] == "F00" else "F00", project)
            assert (folder / "edited.png").read_bytes() == (folder / "reopened.png").read_bytes()
            print(subject, "matched after restart", report.strip(), flush=True)
        deny = work / "deny"
        deny.mkdir()
        invalid = work / "private-sentinel.json"
        for payload in [b"{", b" " * 16385, *(
                json.dumps(dict(data, **change)).encode() for change in [
                    dict(version=2), dict(base="../private-sentinel"), dict(source=[0] * 32),
                    dict(settings={"unknown": 0}), dict(settings={"width": 101}),
                    dict(settings={"rightJaw.x": -101}), dict(settings={"width": True})])]:
            invalid.write_bytes(payload)
            run(deny, "F00", invalid, reject=True)
        link = work / "private-sentinel-link.json"
        link.symlink_to(project)
        run(deny, "F00", link, reject=True)
        assert "opened=" in run(deny, "F00", project)
        print("10 invalid inputs rejected; valid project recovered")
        checks = work / "generation"
        checks.mkdir()

        def generate(subject, seed, actor, folder, reject=False):
            output = run(folder, subject, reject=reject, args=["--generate", str(seed), str(actor)])
            if reject:
                return
            assert "generated=v1" in output and "presented=0" in output
            saved = folder / "generated.character.json"
            raw = saved.read_bytes()
            data = json.loads(raw)
            assert len(raw) <= 16384 and data["version"] == 1
            assert data["source"] == list(sha256((cast / (subject + ".acl")).read_bytes()).digest())
            assert data["base"] == subject[:3] and data["alternate"] == subject.endswith("-alt")
            settings = data["settings"]
            assert 0 < len(settings) <= 32
            assert all(type(v) is int and 0 < abs(v) <= 100 for v in settings.values())
            assert not settings.keys() & {"stature", "waist", "iris", "hair", "skin", "dye"}
            assert all("." not in key for key in settings)
            assert "opened=" in run(folder, subject, saved)
            assert "png=" + sha256((folder / "reopened.png").read_bytes()).hexdigest() in output
            return raw, data

        for args in [["--generate", *pair] for pair in [
                ("1",), ("1", "0"), ("1", "-2"), ("+1", "2"), (" 4", "2"), ("3", "4 "),
                ("18446744073709551616", "1"), ("0", "18446744073709551616"),
                ("0" * 21, "1"), ("1", "2", "--project", "private-sentinel")]]:
            run(checks, "F00", args=args, reject=True)
        run(checks, "F00", project, args=["--generate", "0", "2"], reject=True)
        # Restore builds the filename from the base and wardrobe. A decodable
        # copy under another extension cannot be reopened from its project.
        renamed = work / "F00.bin"
        renamed.write_bytes((cast / "F00.acl").read_bytes())
        run(checks, "F00", args=["--generate", "0", "1"], reject=True, pack=renamed)
        # A failed write must also leave existing files intact.
        existing = work / "existing"
        existing.mkdir()
        target = existing / "generated.character.json"
        target.write_bytes(b"private-sentinel")
        generate("F00", 0, 1, existing, reject=True)
        assert target.read_bytes() == b"private-sentinel"
        maximum = 2**64 - 1
        first, primary = generate("F00", maximum, maximum, checks)
        for name in ("repeat", "alternate", "neighbor", "other", "zero"):
            (work / name).mkdir()
        assert first == generate("F00", maximum, maximum, work / "repeat")[0]
        _, alternate = generate("F00-alt", maximum, maximum, work / "alternate")
        assert primary["source"] != alternate["source"]
        assert primary["settings"] == alternate["settings"]
        assert primary["settings"] != generate("F00", maximum, maximum - 1, work / "neighbor")[1]["settings"]
        assert primary["settings"] != generate("F00", maximum - 1, maximum, work / "other")[1]["settings"]
        # V1 template columns and spreads. An independent forward shuffle is
        # the reference for these values, including the sign of the residue.
        _, zero = generate("M00", 0, 1, work / "zero")
        assert zero["settings"] == {
            "width": -24, "length": 52, "forehead": 4, "temples": 4, "jaw": 39, "chinWidth": 13,
            "chinLength": -2, "chinDepth": 27, "cheeks": -14, "cheekHeight": 14, "eyeGap": -31,
            "eyeHeight": -16, "eyeSize": -5, "eyeTilt": -9, "eyeDepth": -9, "browHeight": 25,
            "browArch": -12, "browRidge": 11, "noseWidth": 61, "noseLength": -39, "tipDepth": 10,
            "bridge": -10, "tipLift": -6, "earSize": -8, "earSpread": 25, "earHeight": -20,
            "lipWidth": 31, "lipHeight": 8, "upperLip": 2, "lowerLip": -2, "lipDepth": -8, "corners": 3,
        }
        print("Generated projects matched after restart and wardrobe change. Invalid requests and overwrite rejected.")


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 3:
        raise SystemExit("Use python3 Scripts/test-character-design.py DEMO DETAILED_CAST")
    check(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve())
