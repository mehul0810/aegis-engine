"""Exercise the packaged macOS editor and its JSON projects in independent processes."""
from hashlib import sha256
from pathlib import Path
import json
import os
import subprocess
import sys
import tempfile


def check(demo, cast):
    def run(folder, actor, source=None, reject=False):
        cmd = [demo, "--character-lab-design-check", cast / (actor + ".acl")]
        if source is not None:
            cmd += ["--project", source]
        child = subprocess.run(cmd, env=dict(os.environ, AEGIS_WEATHER_EVIDENCE_DIR=str(folder)),
                               capture_output=True, timeout=120)
        if reject:
            assert child.returncode == 1 and not child.stdout
            assert b"private-sentinel" not in child.stderr
            assert not any(folder.iterdir())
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


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 3:
        raise SystemExit("Use python3 Scripts/test-character-design.py DEMO DETAILED_CAST")
    check(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve())
