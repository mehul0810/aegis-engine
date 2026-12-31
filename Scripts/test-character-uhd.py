"""Exercise the opt-in character lab path on the local device, with no window."""
from hashlib import sha256
import json
import math
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile


def check(demo, wardrobe):
    demo = Path(demo).resolve()
    wardrobe = Path(wardrobe).resolve()
    model = wardrobe / "F00.acl"
    assert demo.is_file() and model.is_file()
    ticks = {0, 12, 19, 42, 68}
    with tempfile.TemporaryDirectory() as scratch:
        root = Path(scratch)
        env = dict(os.environ, AEGIS_WEATHER_EVIDENCE_DIR=str(root))

        def launch(*args, fail=False):
            result = subprocess.run([demo, *args], capture_output=True, check=False, env=env, timeout=240)
            assert not any(path.name.startswith(".aegis-cast-") for path in root.iterdir())
            if fail:
                assert result.returncode == 1 and not result.stdout, (args[0], result.returncode)
                assert b"privateSentinel" not in result.stderr
                return
            assert result.returncode == 0, (result.returncode, result.stderr[:180])
            return result.stdout

        launch("--character-lab-design-check", model, "--lash-coverage", "--people", "70403", "9", "1")
        project = root / "People-F00-70403-9" / "Actor-9.character.json"
        assert project.is_file()
        wrong = root / "privateSentinel.character.json"
        wrong.write_bytes(b'{"privateSentinel":true}')
        check_route = ["--character-lab-check", model, "--uhd"]
        before = set(root.iterdir())
        for options in ([], ["best"], ["native", "--view"], ["native", "--project", wrong],
                        ["native", "--view", "anything"], ["native", "--light", "missing"],
                        ["native", "--light", "studio", "--light", "studio"],
                        ["native", "--lash-coverage", "--lash-coverage"],
                        ["metal4", "--light", "interior", "--project", wrong],
                        ["adaptive", "--project", project, "--project", project]):
            launch(*check_route, *options, fail=True)
            assert set(root.iterdir()) == before
        launch("--character-lab-check", wardrobe / "M00.acl", "--uhd", "native", "--project", project, fail=True)
        assert set(root.iterdir()) == before
        print("Malformed options, wrong base and invalid project rejected without partial output.", flush=True)

        def trial(mode, view):
            args = [*check_route, mode, "--lash-coverage", "--project", project, "--view", view]
            raw = launch(*args)
            report = json.loads(raw)
            assert report["schemaVersion"] == 1 and report["scope"] == "offscreenDiagnostic"
            assert report["requested"] == mode and report["view"] == view and report["lashCoverage"]
            assert report["frameCount"] == 96 and report["presentedFrames"] == 0
            assert report["assetSHA256"] == sha256(model.read_bytes()).hexdigest()
            assert report["hasProject"] and report["designSHA256"] == report["projectSHA256"]
            assert report["projectSHA256"] == sha256(project.read_bytes()).hexdigest()
            assert report["outstandingLeases"] == 0 and 0 < report["ledgerPeakEstimatedBytes"] <= 512 << 20
            assert report["format"] == "BGRA8_sRGB" and [report["width"], report["height"]] == [3840, 2160]
            assert report["elapsedSamples"] == 96
            assert report["resetExact"] and set(map(int, report["pixelsSHA256"])) == ticks
            assert len(set(report["pixelsSHA256"].values())) >= 2
            assert len(report["widthByTick"]) == sum(report["reasons"].values()) == 96
            assert set(report["widthByTick"]) <= {2880, 3840}
            assert all(math.isfinite(n) and n > 0 for n in report["serialFrameMS"].values())
            assert "p95" in report["serialFrameMS"]
            assert (report["gpuSamples"] == 96) == ("p95" in report["gpuMS"])
            samples = report["timeline"]
            assert [s["tick"] for s in samples] == list(range(96))
            assert [s["width"] for s in samples] == report["widthByTick"]
            for sample in samples:
                assert sample["height"] * 16 == sample["width"] * 9
                assert sample["reason"] in report["reasons"]
                assert (sample["width"] == 2880) == (sample["reason"] in ("scaled", "forced"))
                if sample["width"] == 3840:
                    assert "scaleMS" not in sample
                if "gpuMS" in sample:
                    assert sample["gpuMS"] == sample["sceneMS"] + sample.get("scaleMS", 0.0)
            assert len([s for s in samples if "gpuMS" in s]) == report["gpuSamples"]

            def percentiles(raw, summary):
                assert all(math.isfinite(ms) and ms > 0 for ms in raw)
                for name, fraction in (("p50", .50), ("p95", .95), ("p99", .99), ("maximum", 1.)):
                    assert sorted(raw)[math.ceil(len(raw) * fraction) - 1] == summary[name]

            percentiles([s["serialMS"] for s in samples], report["serialFrameMS"])
            if report["gpuSamples"] == 96:
                percentiles([s["gpuMS"] for s in samples], report["gpuMS"])
            if report["scaleMS"]:
                percentiles([s["scaleMS"] for s in samples if s["width"] == 2880], report["scaleMS"])
            if report["timingTrials"]:
                assert report["requested"] == "adaptive"
                assert [t["mode"] for t in report["timingTrials"]] in (["native"], ["native", "metal4"])
                for t in report["timingTrials"]:
                    assert t["ticks"] == list(range(0, 96, 4))
                    assert len(t["wallMS"]) == 24
                    assert len(t["gpuMS"]) == (24 if t["gpuSamples"] == 24 else 0)
                if report["comparison"] in ("localComparisonAccepted", "noMeasuredBenefit"):
                    assert len(report["timingTrials"]) == 2
                    final = report["calibration"][-1]
                    for prefix, cost in zip(("native", "scaled"), report["timingTrials"]):
                        assert sorted(cost["gpuMS"])[22] == final[prefix + "GPU95"]
                        assert sorted(cost["wallMS"])[22] == final[prefix + "Wall95"]
            if mode == "native":
                assert set(report["widthByTick"]) == {3840} and report["reasons"] == {"native": 96}
            if mode == "metal4":
                assert set(report["widthByTick"]) == {2880} and report["reasons"] == {"forced": 96}
                assert report["metal4SpatialGate"]
            if mode == "adaptive":
                if report["comparison"] == "localComparisonAccepted":
                    assert report["metal4SpatialGate"] and report["mode"] == "adaptive"
                    assert len(report["timingTrials"]) == 2
                    checks = report["calibration"]
                    assert len(checks) == 6 and checks[-1]["pairedTicks"] == 24
                    assert set(entry["tick"] for entry in checks[:-1]) == ticks
                    for entry in checks[:-1]:
                        assert entry["overallMAE"] <= 4 and entry["centerMAE"] <= 6
                        assert entry["centerP99"] <= 40 and entry["clippedWhites"] == 0
                    for kind in ("GPU95", "Wall95"):
                        assert checks[-1]["scaled" + kind] < checks[-1]["native" + kind]
                else:
                    assert report["mode"] == "native" and set(report["widthByTick"]) == {3840}
            result = root / f"UHD-F00-{view}-studio-{mode}"
            assert set(p.name for p in result.iterdir()) == {"report.json", *(f"Frame-{t}.png" for t in ticks)}
            assert raw.strip() == (result / "report.json").read_bytes()
            for tick in ticks:
                with (result / f"Frame-{tick}.png").open("rb") as image:
                    header = image.read(24)
                    assert header[:8] == b"\x89PNG\r\n\x1a\n" and struct.unpack(">II", header[16:24]) == (3840, 2160)
            original = {p.name: sha256(p.read_bytes()).hexdigest() for p in result.iterdir()}
            launch(*args, fail=True)
            assert original == {p.name: sha256(p.read_bytes()).hexdigest() for p in result.iterdir()}
            print(mode, view, report["comparison"], report["reasons"], "no overwrite", flush=True)
            return report

        reference = trial("native", "face")
        adaptive = trial("adaptive", "face")
        assert reference["poseSHA256"] == adaptive["poseSHA256"]
        assert reference["pixelsSHA256"]["0"] == adaptive["pixelsSHA256"]["0"]
        if adaptive["metal4SpatialGate"] and adaptive["comparison"] not in (
            "pressure", "resolveFailed", "allocationFailed"
        ):
            forced = trial("metal4", "face")
            assert reference["poseSHA256"] == forced["poseSHA256"]
            comparisons = [item for item in adaptive["calibration"] if "tick" in item]
            assert {item["tick"] for item in comparisons} == ticks
            for item in comparisons:
                key = str(item["tick"])
                assert item["nativeSHA256"] == reference["pixelsSHA256"][key]
                assert item["scaledSHA256"] == forced["pixelsSHA256"][key]
            for key, digest in adaptive["pixelsSHA256"].items():
                tier = forced if adaptive["widthByTick"][int(key)] == 2880 else reference
                assert tier["pixelsSHA256"][key] == digest
        elif not adaptive["metal4SpatialGate"]:
            launch(*check_route, "metal4", fail=True)
            print("Metal 4 spatial unavailable. Explicit request rejected.")
        else:
            print("Forced resolve skipped after local admission or resolve failure.", flush=True)
        trial("native", "eye")
        print("UHD readback, restart, mode checks and valid recovery passed. No frames presented.")


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 3:
        raise SystemExit("Use python3 Scripts/test-character-uhd.py DEMO ACL3_WARDROBE")
    check(*sys.argv[1:])
