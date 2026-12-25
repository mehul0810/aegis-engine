#!/usr/bin/env python3
"""Synthetic numeric event ledgers only; no audio, hardware or display proof."""
import copy
import hashlib
import json
from pathlib import Path
import runpy
import tempfile
import unittest

module = runpy.run_path(str(Path(__file__).with_name("evaluate-av-timing.py")))


class AVTimingTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.profile_path = Path(folder.name) / "profile.json"
        self.trace_path = Path(folder.name) / "trace.json"
        pins = dict(engineRevision="a" * 40, consumerRevision="b" * 40, workloadSHA256="c" * 64)
        device = dict(hostProfile="synthetic", audioDevice="synthetic-audio",
                      display="synthetic-display", hardwareSHA256="d" * 64)
        specs = [dict(id=scenario, scenario=scenario, frameRate=60, bufferFrames=256,
                      sampleRate=48000, eventIDs=[1, 2]) for scenario in sorted(module["SCENARIOS"])]
        self.profile = dict(schemaVersion=1, **pins, device=device, epochs=specs,
                            limits=dict(maxAbsOffsetNS=20000000, p95AbsOffsetNS=10000000,
                                        maxDriftNS=5000000, maxUncertaintyNS=1000000))
        self.profile_path.write_text(json.dumps(self.profile))
        self.trace = dict(schemaVersion=1, **pins, device=device, evidenceScope="synthetic",
                          profileSHA256=hashlib.sha256(self.profile_path.read_bytes()).hexdigest(), epochs=[])
        for spec in specs:
            self.trace["epochs"].append(dict(id=spec["id"], scenario=spec["scenario"], frameRate=60,
                    bufferFrames=256, clock=dict(sampleRate=48000, startSample=0, startHostNS=0,
                        endSample=48000, endHostNS=1000000000, uncertaintyNS=100000,
                        calibrationSHA256="e" * 64), simulation=[dict(eventID=1, hostNS=100000000),
                        dict(eventID=2, hostNS=400000000)], video=[dict(eventID=1, frameID=1, hostNS=110000000),
                        dict(eventID=2, frameID=2, hostNS=410000000)], audio=[dict(eventID=1, samplePosition=5280),
                        dict(eventID=2, samplePosition=19680)]))

    def score(self):
        self.trace_path.write_text(json.dumps(self.trace))
        return module["evaluate"](self.profile_path, self.trace_path)

    def test_calibration_and_recovery_epochs(self):
        report = self.score()
        self.assertEqual(report["status"], "pass")
        self.assertFalse(report["promotion"])
        self.assertEqual(report["epochs"][0]["metrics"]["p95AbsOffsetNS"], 0)

    def test_known_late_audio_and_missing_duplicate(self):
        self.trace["epochs"][0]["audio"][1]["samplePosition"] += 1440  # +30 ms
        failures = self.score()["epochs"][0]["failed"]
        self.assertIn("max-offset", failures)
        self.assertIn("drift", failures)
        epoch = self.trace["epochs"][1]
        epoch["audio"].append(copy.deepcopy(epoch["audio"][0]))
        epoch["video"].pop()
        report = self.score()["epochs"][1]
        self.assertEqual(report["missing"]["video"], [2])
        self.assertEqual(report["duplicate"]["audio"], [1])

    def test_early_relative_to_video_and_device_reset(self):
        epoch = self.trace["epochs"][0]
        epoch["audio"][0]["samplePosition"] -= 240  # -5 ms, still after sim
        report = self.score()
        self.assertEqual(report["epochs"][0]["metrics"]["minSignedOffsetNS"], -5000000)
        self.trace["epochs"].pop()
        self.assertEqual(self.score()["epochs"][-1]["failed"], ["missing-epoch"])

    def test_mismatched_profile_revisions_and_clock(self):
        original = self.trace["engineRevision"]
        self.trace["engineRevision"] = "f" * 40
        with self.assertRaises(ValueError): self.score()
        self.trace["engineRevision"] = original
        self.trace["epochs"][0]["clock"]["endSample"] = 1
        with self.assertRaises(ValueError): self.score()


if __name__ == "__main__":
    unittest.main()
