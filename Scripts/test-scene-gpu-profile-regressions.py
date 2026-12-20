"""Synthetic parser and threshold controls. No hardware measurements."""
from pathlib import Path
import runpy
import unittest

PROFILE = runpy.run_path(str(Path(__file__).with_name("test-scene-gpu-profile.py")))
summarize = PROFILE["summarize"]


def fixture(loaded="0.40", dry="0.05"):
    controls = " ".join(f"{name}={str(i) * 64}" for name, i in zip(
        ("dry", "point", "spot", "wet", "storm", "interior", "point32"), (1, 2, 3, 4, 5, 1, 6)))
    weather = ",".join(str(i) * 64 for i in range(5))
    lines = ["Scene environment synthetic offscreen reference device=Stub extent=320x180 targets=1536 renderer=512",
             "Pixel controls " + controls,
             f"Moving weather checkpoints={weather} indoorRain=0 cutReset=passed repeatReadback=exact",
             f"Light culling readback={'1' * 64} selected=32/8 byteIdentical=true"]
    for key in PROFILE["ORDER"]:
        label, name, count = key.split(":")
        tail = loaded if key == "scene:point:32" else dry
        lines.append(f"{label}={name} lights={count} warmup=5 samples=30 cpu_ms_p50=0.01 p95=0.02 p99=0.03 "
                     f"gpu_ms_p50=0.04 p95={tail} p99=1.0")
    lines.append("Target ledger peak=1536 final=0; synthetic timings do not establish presented cadence or production performance.")
    return "\n".join(lines).encode()


class ProfileTests(unittest.TestCase):
    def test_opaque_requires_both_pixel_matches_and_complete_stage_windows(self):
        def counters(loaded):
            lines = fixture().splitlines()
            for count, pixel, fragment in [(0, "1", 0.1), (32, "6", loaded)]:
                lines.insert(-1, (f"scene.opaque lights={count} warmup=5 samples=30 pixel={pixel*64} "
                                  f"vertexMS=0.01,0.02,0.03 fragmentMS=0.05,{fragment},1.0 "
                                  f"commandMS=0.05,0.25,1.1").encode())
            return b"\n".join(lines)
        runs = [counters(0.3), counters(0.32), counters(0.9)]
        report = summarize(runs, stages=True)
        self.assertAlmostEqual(report["opaquePairedP95DeltaMS"]["fragmentMS"], 0.22)
        self.assertEqual(report["opaquePairedP95DeltaMS"]["vertexMS"], 0)
        self.assertEqual(report["control"], summarize([fixture()] * 3)["control"])
        with self.assertRaises(ValueError):
            summarize(runs)
        with self.assertRaises(ValueError):
            summarize([*runs[:2], fixture()], stages=True)
        for old, new in [(b"pixel=6", b"pixel=3"), (b"opaque lights=32", b"opaque lights=0"),
                         (b"vertexMS=0.01", b"vertexMS=0"), (b"0.05,0.3,", b"0.05,0.01,"),
                         (b"commandMS=0.05", b"commandMS=nan")]:
            with self.subTest(field=old), self.assertRaises(ValueError):
                summarize([runs[0].replace(old, new), *runs[1:]], stages=True)
        lines = fixture().splitlines()
        lines.insert(-1, b"scene.opaque stages=unsupported")
        with self.assertRaisesRegex(ValueError, "unsupported"):
            summarize([b"\n".join(lines)] * 3, stages=True)

    def test_single_outlier_does_not_decide_detection(self):
        report = summarize([fixture("0.10"), fixture(), fixture("0.35")])
        self.assertTrue(report["control"]["detected"])
        self.assertEqual(report["control"]["gpuDeltaMS"], 0.3)
        self.assertAlmostEqual(report["gpu"]["scene:point:32"]["spreadMS"], 0.3)
        self.assertFalse(summarize([fixture("0.10"), fixture(), fixture("0.15")])["control"]["detected"])

    def test_baseline_drift_does_not_amplify_one_slow_pair(self):
        control = summarize([fixture("0.60"), fixture("0.35", "0.30"), fixture("0.55", "0.50")])["control"]
        self.assertEqual(control["pairedDeltasMS"], [0.55, 0.05, 0.05])
        self.assertFalse(control["detected"])

    def test_reject_mismatch(self):
        for old, new in [(b"Stub", b"Other"), (b"6" * 64, b"7" * 64),
                         (b"renderer=512", b"renderer=513")]:
            with self.subTest(old=old), self.assertRaisesRegex(ValueError, "changed"):
                summarize([fixture(), fixture().replace(old, new), fixture()])

    def test_malformed_reports_refused_even_if_repeated(self):
        for old, new in [(b"320x180", b"640x360"), (b"final=0", b"final=1"),
                         (b"samples=30", b"samples=3"), (b"lights=32", b"lights=8"),
                         (b"6" * 64, b"1" * 64), (b"0.40", b"nan"), (b"0.40", b"0"),
                         (b"0.40", b"1.1"), (b"0.40", b"1e70"), (b"0.04", b"-1")]:
            with self.subTest(old=old, new=new), self.assertRaises(ValueError):
                summarize([fixture().replace(old, new)] * 3)
        for runs in ([fixture()] * 2, [fixture() + b"\nextra"] * 3, [b"a" * 65537] * 3):
            with self.assertRaises(ValueError):
                summarize(runs)


if __name__ == "__main__":
    unittest.main()
