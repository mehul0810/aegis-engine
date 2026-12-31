"""Check malformed demo arguments fail before a window is opened."""

from copy import deepcopy
from hashlib import sha256
from pathlib import Path
import csv
import json
import math
import os
import re
import struct
import subprocess
import sys
import tempfile
import time
import unittest

DEMO = Path(sys.argv.pop(1)).resolve()
WITH_METAL = "--with-metal" in sys.argv
if WITH_METAL:
    sys.argv.remove("--with-metal")
PACED_TIMEOUT = 205
REPLAY_MODE = None
if "--paced-replay" in sys.argv:
    sys.argv.remove("--paced-replay")
    REPLAY_MODE = "paced"
elif "--full-replay" in sys.argv:
    sys.argv.remove("--full-replay")
    REPLAY_MODE = "yes"
elif (os.environ.get("GITHUB_EVENT_NAME") == "push" and
      os.environ.get("GITHUB_REF") == "refs/heads/mg/issue-132-lod-renderer-evidence"):
    # Match the existing opt-in repeat benchmark convention. No extra render work on ordinary pushes or PRs.
    REPLAY_MODE = subprocess.check_output(
        ["git", "show", "-s", "--format=%(trailers:key=AEGIS-Sector-Replay,valueonly)", "HEAD"], text=True
    ).strip()


def pacing_budget_available(commit_age):
    # Keep the original 15-minute replay admission window, including queue
    # and checkout, even when the overall verification job has extra time.
    return 0 <= commit_age <= 15 * 60 - PACED_TIMEOUT - 30


def replay_deadlines(frames, settled, start, end):
    if not frames or len(settled) != len(frames):
        raise ValueError("missing replay completion")
    late_starts = late_commits = late_readbacks = 0
    worst = 0
    previous = start
    for i, (row, ready) in enumerate(zip(frames, settled)):
        due = start + i / 60
        deadline = start + (i + 1) / 60
        began, committed = row["cpuStartSeconds"], row["cpuEndSeconds"]
        if not (max(due, previous) <= began < committed <= ready <= end):
            raise ValueError("early or misordered paced replay")
        late_starts += began >= deadline
        late_commits += committed > deadline
        late_readbacks += ready > deadline
        worst = max(worst, ready - deadline)
        previous = ready
    return late_starts, late_commits, late_readbacks, worst * 1000


def replay_resource_coverage(frames, samples, measured_start):
    # The producer selects the first admission in each occupied host second, never by nominal tick.
    first = {}
    for frame in frames:
        first.setdefault(int(frame["elapsedSeconds"]), frame)
    if not samples or len(samples) != len(first):
        raise ValueError("missing or duplicate replay resource sample")
    times = []
    for frame, sample in zip(first.values(), samples):
        if (sample["frameID"] != frame["frameId"]
                or f'route-{sample["routeFrameID"]}' != frame["routeFrameId"]):
            raise ValueError("resource sample joined to another submission")
        elapsed = sample["elapsedSeconds"]
        host = (measured_start - 60) + elapsed
        if not (frame["elapsedSeconds"] <= elapsed <= 240
                and frame["cpuStartSeconds"] <= host <= frame["cpuEndSeconds"]):
            raise ValueError("resource sample outside its CPU interval")
        if not (sample["processBytes"] > 0 and sample["metalBytes"] >= 0
                and sample["thermalState"] in ("nominal", "fair", "serious", "critical")):
            raise ValueError("invalid resource reading")
        times.append(elapsed)
    return times[0] <= 61 and times[-1] >= 239 and all(0 < b - a <= 2 for a, b in zip(times, times[1:]))


def streamed_route_frames(report):
    # The fixed route settles each checkpoint for three steps, including at startup and after reset.
    expected = [("start", 3)] + [(name, start + 274 * cycle)
                                 for cycle in range(8)
                                 for name, start in (("middle", 86), ("goal", 180), ("return", 273), ("reset", 277))]
    if report.get("evidenceScope") != "synthetic" or report.get("cycles") != 8:
        raise ValueError("expected the eight-cycle synthetic sector route")
    phases = report["phases"]
    if (len(phases) != 1 + len(expected) or phases[0]["name"] != "beforeRenderer"
            or "routeFrameId" in phases[0] or "readbackSHA256" in phases[0]):
        raise ValueError("expected one resource-only row followed by rendered route phases")
    frames = []
    for phase, (name, step) in zip(phases[1:], expected):
        identity = phase.get("routeFrameId")
        digest = phase.get("readbackSHA256")
        if phase.get("name") != name or identity != f"route-{step}":
            raise ValueError(f"missing or misordered route frame identity for {name}: expected route-{step}")
        if not isinstance(digest, str) or re.fullmatch(r"[0-9a-f]{64}", digest) is None:
            raise ValueError(f"missing completed readback for {identity}")
        frames.append((identity, digest))
    return frames


def streamed_route_census(report, frames):
    # Each bundled sector has a distinct, permanent handle (1 through 3).
    expected = {"start": [1, 2], "middle": [1, 2, 3], "goal": [2, 3],
                "return": [1, 2, 3], "reset": [1, 2]}
    baseline, *phases = report["phases"]
    if baseline.get("installedMeshHandles") != [] or baseline.get("logicalMeshBytes") != 0:
        raise ValueError("expected an empty mesh census before renderer creation")
    census = []
    for phase, (identity, _) in zip(phases, frames):
        handles = phase.get("installedMeshHandles")
        if handles != expected[phase["name"]] or len(handles) != phase["installedMeshes"]:
            raise ValueError(f"incorrect installed mesh handles for {identity}")
        census.append((identity, handles, phase["logicalMeshBytes"]))
    teardown = report.get("afterTeardown", {})
    if teardown.get("afterRouteFrameId") != frames[-1][0]:
        raise ValueError("teardown is missing or does not follow the final route frame")
    return census


class DemoArgumentsTest(unittest.TestCase):
    def test_living_world_protected_transfer_fresh_process_and_fallback(self):
        with tempfile.TemporaryDirectory() as folder:
            slot = Path(folder) / "protected"
            def run(mode, expected=0):
                result = subprocess.run([DEMO, "--living-world-check", mode, slot],
                                        timeout=15, capture_output=True, text=True)
                self.assertEqual(result.returncode, expected, result.stderr)
                if expected == 0:
                    self.assertIn("protected round trip", result.stdout)
                return result.stdout
            run("--record-protected-transfer")
            files = {p.name: p.read_bytes() for p in slot.iterdir()}
            self.assertEqual(set(files), {"checkpoint-0", "checkpoint-1"})
            run("--record-protected-transfer", 1)
            run("--restore-protected-transfer")
            self.assertEqual({p.name: p.read_bytes() for p in slot.iterdir()}, files)
            latest = slot / "checkpoint-0"
            latest.write_bytes(files["checkpoint-0"][:-1])
            self.assertIn("after fallback", run("--restore-protected-transfer"))
            self.assertEqual(latest.read_bytes(), files["checkpoint-0"][:-1])
            latest.write_bytes(files["checkpoint-0"])
            self.assertNotIn("after fallback", run("--restore-protected-transfer"))

    def test_rig_reaction_checkpoint_fresh_process_and_recovery(self):
        with tempfile.TemporaryDirectory() as folder:
            def run(mode, directory, expected=0):
                result = subprocess.run([DEMO, "--rig-reaction-checkpoint", mode, directory],
                                        timeout=30, capture_output=True, text=True)
                self.assertEqual(result.returncode, expected, result.stderr)
                if expected == 0:
                    report = json.loads(result.stdout)
                    self.assertEqual((report["finalTick"], report["effectCount"], report["contactCount"]), (576, 13, 1))
                    return report

            slot = Path(folder) / "take"
            recorded = run("--record", slot)
            self.assertEqual(recorded["savedTick"], recorded["contactTick"])
            files = {p.name: p.read_bytes() for p in slot.iterdir()}
            self.assertEqual(set(files), {"checkpoint-0", "checkpoint-1"})
            self.assertEqual(run("--restore", slot), recorded)
            self.assertEqual({p.name: p.read_bytes() for p in slot.iterdir()}, files)
            run("--record", slot, 1)
            self.assertEqual({p.name: p.read_bytes() for p in slot.iterdir()}, files)
            # An intact but semantically inconsistent newest generation fails closed.
            newest = files["checkpoint-0"]
            def swift_json(value):
                return json.dumps(value, separators=(",", ":"), sort_keys=True).replace("/", "\\/").encode()
            original_payload = json.loads(newest[8:-32])
            self.assertEqual(swift_json(original_payload), newest[8:-32])
            for kind in ("onset", "speed", "effect", "cursor"):
                payload = json.loads(newest[8:-32])
                if kind == "onset":
                    payload["onset"] += 1
                elif kind == "speed":
                    payload["speedBits"] ^= 1
                elif kind == "effect":
                    payload["effects"][0]["id"] += 1
                else:
                    payload["cursor"] = json.loads(files["checkpoint-1"][8:-32])["cursor"]
                body = newest[:8] + swift_json(payload)
                damaged = body + sha256(body).digest()
                (slot / "checkpoint-0").write_bytes(damaged)
                run("--restore", slot, 1)
                self.assertEqual((slot / "checkpoint-0").read_bytes(), damaged)
            (slot / "checkpoint-0").write_bytes(newest)
            self.assertEqual(run("--restore", slot), recorded)
            # A damaged generation falls back to the prior accepted tick.
            (slot / "checkpoint-0").write_bytes(newest[:-1])
            fallback = run("--restore", slot)
            self.assertEqual(fallback["savedTick"], fallback["contactTick"] - 1)
            (slot / "checkpoint-1").write_bytes(b"broken")
            run("--restore", slot, 1)

            interrupted = Path(folder) / "interrupted"
            run("--interrupt", interrupted, 73)
            pending = (interrupted / "checkpoint.pending").read_bytes()
            resumed = run("--restore", interrupted)
            self.assertEqual(resumed["savedTick"], resumed["contactTick"] - 1)
            self.assertEqual((interrupted / "checkpoint.pending").read_bytes(), pending)
            (interrupted / "checkpoint-1").write_bytes(b"broken")
            run("--restore", interrupted, 1)
            self.assertEqual((interrupted / "checkpoint.pending").read_bytes(), pending)

    def test_district_replay_and_fault_recovery(self):
        with tempfile.TemporaryDirectory() as folder:
            page = Path(folder) / "private-district"

            def run(*args, status=0):
                result = subprocess.run([DEMO, "--living-world-check", "--district", *args],
                                        timeout=20, capture_output=True, text=True)
                self.assertEqual(result.returncode, status, result.stderr)
                self.assertNotIn(str(page), result.stderr)
                if status:
                    self.assertNotIn("96 district ticks", result.stdout)
                return result.stdout

            baseline = run()
            self.assertRegex(baseline, r"96 district ticks, 4 seasons, [0-9]+ crossings, 1 detour, 1 repair")
            run("--restore", page, status=1)
            run("--record", page)
            run("--record", page, status=1)
            self.assertEqual(run("--restore", page), "resumed from tick 3\n" + baseline)
            slots = sorted(page.iterdir(), key=lambda p: int.from_bytes(p.read_bytes()[:8], "big"))
            self.assertEqual(len(slots), 2)
            old, new = (p.read_bytes() for p in slots)
            # A checksum-valid but inconsistent incident must not be trusted.
            body = new[:-32].replace(b'"reports":1', b'"reports":9')
            self.assertNotEqual(body, new[:-32])
            slots[1].write_bytes(body + sha256(body).digest())
            run("--restore", page, status=1)
            slots[1].write_bytes(new[:-1])
            self.assertEqual(run("--restore", page), "resumed from tick 2\n" + baseline)
            slots[0].write_bytes(old[:-1])
            run("--restore", page, status=1)
            slots[1].write_bytes(new)
            self.assertEqual(run("--restore", page), "resumed from tick 3\n" + baseline)

    def test_living_world_fresh_process_and_failed_restore(self):
        with tempfile.TemporaryDirectory() as folder:
            page = Path(folder) / "district"

            def check(mode, expected):
                result = subprocess.run([DEMO, "--living-world-check", mode, page],
                                        timeout=15, capture_output=True, text=True)
                self.assertEqual(result.returncode, expected, result.stderr)
                if expected == 0:
                    self.assertIn("24 checkpoints", result.stdout)
                    self.assertIn("5 spatial cues", result.stdout)
                    self.assertIn("4 dormant events", result.stdout)
                    self.assertIn("1 unloaded destination", result.stdout)
                    self.assertIn("1 mid-leg eviction recovered", result.stdout)
                    self.assertIn("1 return", result.stdout)
                    self.assertIn("next contact 4 (control 6)", result.stdout)
                    self.assertIn("1 remembered call, 1 acknowledgement, departed call dismissed", result.stdout)
                    self.assertIn("1 recovered load, 3 vehicle yield ticks", result.stdout)
                else:
                    self.assertNotIn("passed", result.stdout)
                    self.assertNotIn(str(page), result.stderr)
                    self.assertNotIn(page.name, result.stderr)
                return result.stdout

            check("--restore", 1)
            check("--restore-transfer", 1)
            check("--record", 0)
            files = list(page.iterdir())
            self.assertEqual(len(files), 1)
            original = files[0].read_bytes()
            check("--record", 1)
            self.assertEqual(files[0].read_bytes(), original)
            check("--restore", 0)
            files[0].write_bytes(original[:-1])
            check("--restore", 1)
            self.assertEqual(files[0].read_bytes(), original[:-1])
            files[0].write_bytes(original)
            check("--restore", 0)

            page = Path(folder) / "resolved"
            check("--record-resolved", 0)
            completed = next(page.iterdir())
            resolved = completed.read_bytes()
            self.assertNotEqual(resolved, original)
            check("--record-resolved", 1)
            check("--restore", 0)
            self.assertEqual(completed.read_bytes(), resolved)

            page = Path(folder) / "transfer"
            check("--record-transfer", 0)
            check("--record-transfer", 1)
            self.assertIn("1 region transfer, 1 return", check("--restore-transfer", 0))
            newest = page / "checkpoint-0"
            published = newest.read_bytes()
            newest.write_bytes(published[:-1])
            self.assertIn("after fallback", check("--restore-transfer", 0))
            self.assertEqual(newest.read_bytes(), published[:-1])
            newest.write_bytes(published)
            self.assertNotIn("fallback", check("--restore-transfer", 0))
            check("--restore", 1)
            check("--restore-return", 1)

            def snapshot():
                return {p.name: p.read_bytes() for p in page.iterdir()}

            page = Path(folder) / "home"
            check("--restore-return", 1)
            self.assertIn("via regional writer, 2 ordered return events", check("--record-return", 0))
            committed = snapshot()
            self.assertEqual(set(committed), {"checkpoint-0", "checkpoint-1"})
            check("--interrupt-return", 1)
            check("--record-return", 1)
            self.assertNotIn("fallback", check("--restore-return", 0))
            self.assertEqual(snapshot(), committed)
            newest = page / "checkpoint-0"
            newest.write_bytes(published)  # Intact outbound generation, wrong crossing.
            check("--restore-return", 1)
            self.assertEqual(newest.read_bytes(), published)
            newest.write_bytes(committed["checkpoint-0"][:-1])
            truncated = snapshot()
            self.assertIn("after return fallback, 2 ordered return events", check("--restore-return", 0))
            self.assertEqual(snapshot(), truncated)

            page = Path(folder) / "interrupted"
            check("--interrupt-return", 73)
            interrupted = snapshot()
            self.assertEqual(interrupted, {"checkpoint-1": committed["checkpoint-1"],
                                           "checkpoint.pending": committed["checkpoint-0"]})
            self.assertIn("after return fallback, 2 ordered return events", check("--restore-return", 0))
            self.assertEqual(snapshot(), interrupted)
            (page / "checkpoint-1").write_bytes(b"")
            check("--restore-return", 1)  # Never promote an unpublished staging file.

    def replay_process(self, code, *args):
        result = subprocess.run([DEMO, *args], capture_output=True, text=True,
                                timeout=55 if "--profile" in args or "--soak-short" in args else 20)
        self.assertEqual(result.returncode, code, result.stderr + result.stdout)
        report = json.loads(result.stdout)
        self.assertEqual(report["schemaVersion"], 1)
        if code == 1:
            self.assertEqual(report["status"], "error")
            self.assertNotIn(str(args[1]), result.stdout + result.stderr)
        return report

    def test_checkpoint_replay_restart_and_recovery(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "private-session"
            record = ("--replay-record", path)
            check = ("--replay-check", path)
            self.assertEqual(self.replay_process(0, *record)["status"], "recorded")
            original = path.read_bytes()
            missing = subprocess.run([DEMO, "--replay-record", "--offscreen"], cwd=folder,
                                     capture_output=True, text=True, timeout=20)
            self.assertEqual(missing.returncode, 1)
            self.assertEqual(json.loads(missing.stdout)["reason"], "arguments")
            self.assertFalse((Path(folder) / "--offscreen").exists())
            self.replay_process(1, *record)
            self.assertEqual(path.read_bytes(), original)
            match = self.replay_process(0, *check)
            self.assertEqual(match["status"], "matched")
            self.assertEqual(match["comparison"]["actualCount"], 6)
            self.assertEqual(match["presentedFrames"], 0)
            changed = self.replay_process(2, *check, "--change-state")["comparison"]
            self.assertEqual(changed["first"], dict(tick=3, subsystem="movement", kind="stateChanged"))
            self.assertEqual(changed["frame"], 2)
            self.replay_process(1, *check, "--change-image")
            self.replay_process(1, *check, "--offscreen")
            for args in ((*record, "--preview"), (*check, "--offscreen"), (*check, "--change-state")):
                failure = self.replay_process(1, *args, "--pilot", "a" * 64, folder)
                self.assertEqual(failure["reason"], "arguments")
            failure = self.replay_process(1, *check, "--preview", "--pilot", "a" * 64, folder)
            self.assertEqual(failure["reason"], "invalidRecordingOrIO")  # Headless has no pixel reference.
            self.assertEqual(list(Path(folder).iterdir()), [path])
            for bad in (original[:-1], b"x" + original[1:], bytes(2 * 1024 * 1024 + 1)):
                path.write_bytes(bad)
                self.replay_process(1, *check)
            path.write_bytes(original)
            self.assertEqual(self.replay_process(0, *check), match)

    def test_gameplay_replay_all_subsystems_and_transient_changes(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "session"
            other = Path(folder) / "repeat"
            check = ("--replay-check", path, "--gameplay")
            for destination in (path, other):
                self.replay_process(0, "--replay-record", destination, "--gameplay")
            original = path.read_bytes()
            self.assertEqual(original, other.read_bytes())
            self.assertLessEqual(len(original), 2 << 20)
            data = json.loads(original[8:-32])
            self.assertEqual([f["lastTick"] for f in data["frames"]], [1, *range(3, 61)])
            names = ["ai", "movement", "objective", "physics", "streaming"]
            points = data["checkpoints"]
            self.assertEqual([(p["tick"], p["subsystem"]) for p in points],
                             [(t, name) for t in range(1, 61) for name in names])
            for name in names:
                values = [p["value"] for p in points if p["subsystem"] == name]
                self.assertGreater(len(set(values)), 1)
                if name in ("objective", "streaming"):
                    self.assertEqual((values[0], values[-1]), (0, 1))
            match = self.replay_process(0, *check)
            self.assertEqual(match["comparison"]["actualCount"], 300)
            self.assertEqual(match["presentedFrames"], 0)
            missed = self.replay_process(2, *check, "--change-state")["comparison"]
            self.assertEqual(missed["first"], dict(tick=2, subsystem="ai", kind="stateChanged"))
            self.assertEqual(missed["frame"], 2)
            self.replay_process(1, "--replay-check", path)
            for invalid in (("--profile",), ("--limit-capture",), ("--gameplay",), ("--preview",)):
                self.assertEqual(self.replay_process(1, *check, *invalid)["reason"], "arguments")
            self.replay_process(1, "--replay-record", other, "--gameplay", "--change-state")

            # Preserve the canonical Swift encoding of elapsed times and the checksum.
            def rewrite(rows):
                payload = json.dumps(rows, separators=(",", ":"), sort_keys=True).encode()
                begin = original.index(b'[')
                end = original.index(b']', begin) + 1
                body = original[:begin] + payload + original[end:-32]
                path.write_bytes(body + sha256(body).digest())

            rewrite(points)
            self.assertEqual(path.read_bytes(), original)
            for i, name in enumerate(names):
                changed = deepcopy(points)
                changed[5 + i]["value"] ^= 1  # Transient fault at the first catch-up tick.
                changed[-1]["value"] ^= 1
                rewrite(changed)
                result = self.replay_process(2, *check)["comparison"]
                self.assertEqual(result["first"], dict(tick=2, subsystem=name, kind="stateChanged"))
                self.assertEqual(result["frame"], 2)
            for bad in (points[1:], points[:1] + points, [points[1], points[0], *points[2:]]):
                rewrite(bad)
                self.replay_process(1, *check)
            path.write_bytes(original)
            self.assertEqual(self.replay_process(0, *check), match)

    @unittest.skipUnless(WITH_METAL, "requires Metal readback")
    def test_checkpoint_replay_visual_control(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "visual-session"
            self.replay_process(0, "--replay-record", path, "--offscreen")
            check = ("--replay-check", path, "--offscreen")
            match = self.replay_process(0, *check)
            self.assertEqual(match["comparison"]["actualCount"], 26)
            self.assertEqual(match["presentedFrames"], 0)
            changed = self.replay_process(2, *check, "--change-image")["comparison"]
            self.assertEqual(changed["first"]["tick"], 4)
            self.assertTrue(changed["first"]["subsystem"].startswith("visual."))
            self.assertEqual(changed["frame"], 3)
            # Reject before AppKit startup. A valid pilot requires an attended display.
            pilot = ("--replay-check", path, "--preview", "--pilot")
            self.assertEqual(self.replay_process(1, *pilot, "bad", folder)["reason"], "sessionTrace")
            sentinel = Path(folder) / "trace.jsonl"
            sentinel.write_bytes(b"prior trace")
            self.assertEqual(self.replay_process(1, *pilot, "a" * 64, folder)["reason"], "sessionTrace")
            self.assertEqual(sentinel.read_bytes(), b"prior trace")
            self.assertEqual(set(Path(folder).iterdir()), {path, sentinel})
            self.assertEqual(self.replay_process(0, *check), match)


    @unittest.skipUnless(WITH_METAL, "requires Metal readback")
    def test_gameplay_visual_divergence_and_capture_cost(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "game"
            record = ("--replay-record", path, "--gameplay", "--offscreen")
            check = ("--replay-check", path, "--gameplay", "--offscreen")
            self.assertEqual(self.replay_process(1, *record, "--limit-capture")["reason"], "capture")
            self.assertFalse(path.exists())
            self.replay_process(0, *record)
            original = path.read_bytes()
            match = self.replay_process(0, *check)
            self.assertEqual(match["state"]["actualCount"], 300)
            self.assertEqual(match["image"]["actualCount"], 59 * 4)
            self.assertEqual(match["comparison"]["actualCount"], 536)
            self.assertEqual(match["presentedFrames"], 0)
            self.assertNotIn("profile", match)
            visuals = self.replay_process(0, *check, "--verify-visuals")
            pixels = visuals.pop("changedPixels")
            self.assertEqual(set(pixels), {"movement", "physics", "ai", "streaming", "objective"})
            self.assertTrue(all(100 < count <= 640 * 360 // 2 for count in pixels.values()))
            self.assertEqual(visuals, match)
            missed = self.replay_process(2, *check, "--change-state")
            self.assertNotIn("differences", match)
            evidence = missed["differences"]
            self.assertEqual(evidence["firstTick"], 2)
            self.assertEqual(evidence["simultaneous"], ["ai", "movement", "physics"])
            streams = {item["subsystem"]: item for item in evidence["changes"]}
            self.assertEqual(streams["streaming"]["possibleContributors"], ["movement"])
            self.assertEqual(streams["objective"]["possibleContributors"], ["ai", "streaming"])
            self.assertEqual(streams["image"]["firstTick"], 3)
            self.assertEqual(streams["image"]["firstFrame"], 2)
            self.assertEqual(streams["image"]["possibleContributors"], ["ai", "movement", "physics"])
            self.assertGreater(evidence["sharedFrames"], 0)
            self.assertEqual(missed["state"]["first"]["tick"], 2)
            self.assertEqual(missed["image"]["first"]["tick"], 3)
            self.assertEqual((missed["state"]["frame"], missed["image"]["frame"]), (2, 2))
            camera = self.replay_process(2, *check, "--change-image")
            self.assertEqual(camera["state"]["status"], "matched")
            self.assertEqual(camera["differences"]["imageOnlyFrames"], 1)
            self.assertEqual(camera["differences"]["changes"], [dict(subsystem="image", firstTick=4,
                firstFrame=3, lastTick=4, changedTicks=1, possibleContributors=[])])
            self.assertEqual((camera["image"]["first"]["tick"], camera["image"]["frame"]), (4, 3))

            # An intermediate checkpoint can diverge without altering the rendered end of the frame.
            point = json.loads(original[8:-32])["checkpoints"]
            transient = next(p for p in point if p["tick"] == 2 and p["subsystem"] == "movement")
            def encode(row):
                return json.dumps(row, separators=(",", ":"), sort_keys=True).encode()
            modified = original[:-32].replace(encode(transient), encode(dict(transient, value=0)), 1)
            self.assertNotEqual(modified, original[:-32])
            path.write_bytes(modified + sha256(modified).digest())
            fault = self.replay_process(2, *check, "--profile")
            self.assertEqual(fault["state"]["first"]["tick"], 2)
            self.assertEqual(fault["image"]["status"], "matched")
            self.assertNotIn("profile", fault)
            failed = self.replay_process(2, *check, "--soak-short")
            self.assertNotIn("soak", failed)
            self.assertEqual(failed, fault)
            self.assertEqual(fault["differences"]["stateOnlyFrames"], 1)
            self.assertEqual(fault["differences"]["sharedFrames"], 0)
            separate = self.replay_process(2, *check, "--change-image")["differences"]
            self.assertEqual(separate["changes"][-1]["subsystem"], "image")
            self.assertEqual(separate["changes"][-1]["possibleContributors"], [])
            # Multiple lanes at frame one are one image. A later motion mismatch
            # cannot explain that earlier image, even in the same recording.
            for word in [row for row in point if row["tick"] == 1 and row["subsystem"].startswith("visual.")]:
                modified = modified.replace(encode(word), encode(dict(word, value=word["value"] ^ 1)), 1)
            path.write_bytes(modified + sha256(modified).digest())
            early = self.replay_process(2, *check)["differences"]
            self.assertEqual(early["simultaneous"], ["image"])
            self.assertEqual(early["changes"][0]["possibleContributors"], [])
            self.assertEqual(early["changes"][0]["changedTicks"], 1)
            self.assertEqual((early["imageOnlyFrames"], early["stateOnlyFrames"], early["sharedFrames"]), (1, 1, 0))
            path.write_bytes(original)
            repeated = self.replay_process(0, *check, "--soak-short")
            soak = repeated.pop("soak")
            self.assertEqual(repeated, match)
            self.assertEqual([soak[k] for k in ("matchedCycles", "matchedFrames", "drainedSessions",
                                                "refusalAfterCycle")], [6, 354, 8, 3])
            for key, limit in (("resident", 32), ("metal", 4)):
                self.assertTrue(0 <= soak[key+"PeakBytes"] - soak[key+"BaselineBytes"] <= limit << 20)
            report = self.replay_process(0, *check, "--profile")
            self.assertEqual(report["presentedFrames"], 0)
            profile = report.pop("profile")
            self.assertEqual(report, match)
            self.assertTrue(640 * 360 * 4 <= profile["sharedReadbackBytes"] <= 1 << 20)
            for name, count in (("off", 0), ("on", 236)):
                arm = profile[name]
                self.assertEqual((arm["frames"], arm["images"], arm["droppedImages"]), (236, count, 0))
                self.assertLessEqual(arm["metalGrowthBytes"], 1 << 20)
                for key in ("sampledFootprintBytes", "sampledMetalBytes", "processCPUPerFrameMS",
                            "wallPerFrameMS", "submitP95MS", "gpuP95MS"):
                    self.assertGreater(arm[key], 0)
                    self.assertTrue(math.isfinite(arm[key]))
            self.assertEqual(self.replay_process(0, *check), match)
            self.assertEqual(path.read_bytes(), original)

    def test_replay_resource_join_rejects_missed_crossed_and_late_readings(self):
        frames = [dict(frameId=i + 1, routeFrameId=f"route-{3601 + i}", elapsedSeconds=60 + offset,
                       cpuStartSeconds=100 + offset, cpuEndSeconds=100.01 + offset)
                  for i, offset in enumerate((0, .5, 1))]
        rows = [dict(frameID=i + 1, routeFrameID=3601 + i, elapsedSeconds=frames[i]["elapsedSeconds"] + .005,
                     processBytes=1024, metalBytes=0, thermalState="nominal") for i in (0, 2)]
        self.assertFalse(replay_resource_coverage(frames, rows, 100))
        with self.assertRaisesRegex(ValueError, "missing"):
            replay_resource_coverage(frames, rows[:1], 100)
        for edit in (dict(frameID=2), dict(routeFrameID=3602), dict(elapsedSeconds=60.5)):
            with self.assertRaises(ValueError):
                replay_resource_coverage(frames, [rows[0] | edit, rows[1]], 100)

    @unittest.skipUnless(REPLAY_MODE == "yes", "opt-in direct SDR replay export")
    def test_streamed_replay_exports_first_measured_action(self):
        import runpy
        reporter = runpy.run_path(str(Path(__file__).with_name("report-physical-mac-captures.py")))
        revision = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
        toolchain = subprocess.check_output(["swift", "--version"], text=True).splitlines()[0]
        with tempfile.TemporaryDirectory() as parent:
            folder = Path(parent) / "sample"
            command = [DEMO, "--streamed-sector-replay-check", revision, toolchain, "--sample", folder]
            result = subprocess.run(command, capture_output=True, check=True, timeout=120)
            check = json.loads(result.stdout)
            self.assertFalse(check["captureEvidenceComplete"])
            ledger = (folder / "capture-events.jsonl").read_bytes()
            self.assertEqual(ledger, check["ledgerJSONL"].encode())
            header, *frames, summary = map(json.loads, ledger.splitlines())
            self.assertEqual(header["evidenceScope"], "synthetic")
            self.assertEqual(header["source"]["buildId"], "streamed-sector-sample-serial-sdr-v1")
            self.assertEqual((len(frames), summary["callbacksReceived"]), (10800, 0))
            frame = frames[179]
            self.assertEqual((frame["frameId"], frame["routeFrameId"]), (180, "route-3780"))
            files = folder / "pixels" / "visual-samples"
            self.assertEqual(len(list(files.iterdir())), 2)
            for kind in ("internal", "output"):
                image = files / f"fixed-180.{kind}.png"
                pixels = reporter["_png_pixels"](image)
                self.assertEqual(pixels, (128, 128, frame[kind + "PixelSha256"]))
                self.assertNotEqual(pixels[2], frames[2][kind + "PixelSha256"])
                damaged = Path(parent) / "damaged.png"
                damaged.write_bytes(image.read_bytes()[:-7])
                with self.assertRaises(reporter["BundleError"]):
                    reporter["_png_pixels"](damaged)

    def test_paced_replay_absolute_deadlines_and_budget(self):
        self.assertTrue(pacing_budget_available(530))
        self.assertFalse(pacing_budget_available(726))
        self.assertFalse(pacing_budget_available(-1))
        frames = [dict(cpuStartSeconds=10, cpuEndSeconds=10.001),
                  dict(cpuStartSeconds=10.04, cpuEndSeconds=10.041),
                  dict(cpuStartSeconds=10.043, cpuEndSeconds=10.044)]
        # A delayed readback misses the next slot too. The third deadline stays at 10.05.
        settled = [10.04, 10.042, 10.05]
        starts, commits, readbacks, worst = replay_deadlines(frames, settled, 10, 10.05)
        self.assertEqual((starts, commits, readbacks), (1, 1, 2))
        self.assertAlmostEqual(worst, 40 - 1000 / 60)
        with self.assertRaisesRegex(ValueError, "early"):
            replay_deadlines([frames[0], dict(cpuStartSeconds=10.003, cpuEndSeconds=10.004)],
                             [10.002, 10.005], 10, 10.05)
        with self.assertRaisesRegex(ValueError, "missing"):
            replay_deadlines(frames, settled[:-1], 10, 10.05)

    @unittest.skipUnless(REPLAY_MODE in ("yes", "paced"), "opt-in full offscreen replay")
    def test_combined_streamed_sector_replay(self):
        revision = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
        paced = REPLAY_MODE == "paced"
        if os.environ.get("GITHUB_ACTIONS") == "true":
            self.assertEqual(revision, os.environ["GITHUB_SHA"])
            if paced:
                age = time.time() - int(subprocess.check_output(["git", "show", "-s", "--format=%ct", "HEAD"]))
                if not pacing_budget_available(age):
                    print(f"::notice::SectorRoute paced replay NOT RUN, commit age {age:.1f}s outside CI budget")
                    self.skipTest("insufficient time reserved for a complete paced replay")
        toolchain = subprocess.check_output(["swift", "--version"], text=True).splitlines()[0]
        route = subprocess.check_output([str(DEMO), "--streamed-sector-replay-trace"], timeout=5)
        command = [str(DEMO), "--streamed-sector-replay-check", revision, toolchain]
        if paced:
            command.append("--paced")
        before = time.monotonic()
        output = subprocess.check_output(command, timeout=PACED_TIMEOUT if paced else 120)
        external_seconds = time.monotonic() - before
        check = json.loads(output)
        header, *frames, summary = map(json.loads, check["ledgerJSONL"].splitlines())
        self.assertEqual((header["evidenceScope"], header["hostProfile"]), ("synthetic", "synthetic"))
        self.assertEqual(header["routeSha256"], sha256(route).hexdigest())
        fixtures = Path(__file__).resolve().parents[1] / "Samples" / "NativeWindow" / "SectorFixtures"
        packs = [sha256((fixtures / f"sector-{i}.mesh.json").read_bytes()).hexdigest() for i in range(3)]
        build = "streamed-sector-paced-serial-sdr-v1" if paced else "streamed-sector-serial-sdr-v1"
        self.assertEqual(header["source"]["buildId"], build)
        workload = "\n".join([build, "128", *packs])
        self.assertEqual(header["workloadSha256"], sha256(workload.encode()).hexdigest())
        self.assertEqual(header["source"]["commit"], revision)
        self.assertEqual(header["source"]["binarySha256"], sha256(DEMO.read_bytes()).hexdigest())
        self.assertEqual(header["source"]["toolchain"], toolchain)
        self.assertEqual(header["target"]["targetFPS"], 60)
        self.assertEqual(summary["type"], "summary")
        for key in ("presentationRequests", "acceptedSubmissions", "renderedFrames"):
            self.assertEqual(summary[key], len(frames))
        for key in ("callbacksReceived", "excludedSubmissions", "invalidTimestamps", "invalidPairs", "segmentBreaks"):
            self.assertEqual(summary[key], 0)
        self.assertEqual(check["missingPresentationCallbacks"], len(frames))
        self.assertFalse(check["captureEvidenceComplete"])
        self.assertEqual(check["stagingBytes"], 128 * 128 * 4)
        digests = []
        start = check["measuredStart"]
        end = start + check["wallSeconds"]
        for i, row in enumerate(frames, 1):
            self.assertEqual((row["type"], row["frameId"], row["routeFrameId"]), ("render", i, f"route-{3600+i}"))
            self.assertEqual((row["internalWidth"], row["internalHeight"], row["outputWidth"], row["outputHeight"]),
                             (128, 128, 128, 128))
            self.assertTrue(60 <= row["elapsedSeconds"] <= 240)
            admission = start - 60 + row["elapsedSeconds"]
            self.assertTrue(start <= row["cpuStartSeconds"] <= admission <= row["cpuEndSeconds"] <= end)
            self.assertLess(row["cpuStartSeconds"], row["cpuEndSeconds"])
            self.assertTrue(0 < row["gpuStartSeconds"] < row["gpuEndSeconds"])
            self.assertEqual(row["internalPixelSha256"], row["outputPixelSha256"])
            self.assertRegex(row["outputPixelSha256"], r"^[0-9a-f]{64}$")
            digests.append(row["outputPixelSha256"])
        resources = check["resources"]
        covered = replay_resource_coverage(frames, resources, start)
        self.assertEqual(check["resourceWindowCovered"], covered)
        self.assertEqual(check["frameWindowCovered"],
                         frames[0]["elapsedSeconds"] <= 61 and frames[-1]["elapsedSeconds"] >= 239)
        with self.assertRaisesRegex(ValueError, "another submission"):
            replay_resource_coverage(frames, [resources[0] | {"routeFrameID": 3602}, *resources[1:]], start)
        if paced:
            starts, commits, readbacks, worst = replay_deadlines(frames, check["settledHostTimes"], start, end)
            times = [r["elapsedSeconds"] for r in resources]
            gaps = [b - a for a, b in zip(times, times[1:])]
            missing = set(range(60, 240)) - {int(row["elapsedSeconds"]) for row in frames}
            print(f"SectorRoute paced submitted={len(frames)} missingSteps={10800-len(frames)} "
                  f"wallSeconds={check['wallSeconds']:.6f} externalSeconds={external_seconds:.6f} "
                  f"lateStarts={starts} lateCommits={commits} lateReadbacks={readbacks} worstLateMS={worst:.3f}")
            print(f"SectorRoute paced readings={len(times)} emptySeconds={len(missing)} "
                  f"maxGapSeconds={max(gaps, default=0):.6f} gapsOverTwoSeconds={sum(g > 2 for g in gaps)} "
                  f"firstOffsetSeconds={times[0]-60:.6f} lastOffsetSeconds={240-times[-1]:.6f} "
                  f"frameCovered={check['frameWindowCovered']} resourceCovered={covered} "
                  f"callbacks={summary['callbacksReceived']} complete={check['captureEvidenceComplete']}")
            self.assertGreaterEqual(external_seconds, 180)
            self.assertGreaterEqual(check["wallSeconds"], 180)
            self.assertTrue(check["frameWindowCovered"] and covered)
        else:
            self.assertNotIn("settledHostTimes", check)
        self.assertEqual(len(frames), 10_800)
        for cycle in range(39):
            self.assertNotEqual(digests[179 + 274 * cycle], digests[2])
            self.assertEqual(digests[276 + 274 * cycle], digests[2])
        print(f"SectorRoute serial replay {revision} device={check['device']} route={header['routeSha256']} "
              f"warmupInputs=3600 submitted={len(frames)} distinctPixels={len(set(digests))} resets=39 "
              f"wallSeconds={check['wallSeconds']:.6f} resources={len(resources)} "
              f"resourceSpanSeconds={resources[-1]['elapsedSeconds'] - resources[0]['elapsedSeconds']:.6f} "
              f"frameCovered={check['frameWindowCovered']} resourceCovered={covered} stagingBytes={check['stagingBytes']} "
              f"callbacks={summary['callbacksReceived']} complete={check['captureEvidenceComplete']} crossedRejected=yes")
        print(f"SectorRoute telemetry firstStep={resources[0]['routeFrameID']} lastStep={resources[-1]['routeFrameID']} "
              f"peakSampledProcessBytes={max(row['processBytes'] for row in resources)} "
              f"peakSampledMetalBytes={max(row['metalBytes'] for row in resources)}")

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_metal4_scheduled_snapshot_graph(self):
        import base64
        result = subprocess.run([str(DEMO), "--metal4-diagnostic", "--scene-graph", "--include-pixels"],
                                capture_output=True, timeout=120)
        self.assertLess(len(result.stdout), 16 << 20)
        report = json.loads(result.stdout)
        self.assertEqual(report["schemaVersion"], 1)
        self.assertEqual(report["qualification"], "not_qualified")
        self.assertEqual(report["presentedFrames"], 0)
        self.assertEqual(report["mode"], "native_offscreen_bgra8_srgb")
        self.assertIs(report["injectMismatch"], False)
        self.assertNotIn("failedPair", report)
        if report["status"] in ("unsupported", "unavailable"):
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(report["metal4Readbacks"], 0)
            self.assertEqual(report["status"], report["probe"]["status"])
            if "gpu" in report["hardware"]:
                self.assertEqual(report["fallback"], "ordinary")
                self.assertEqual(report["ordinaryReadbacks"], 2)
            self.skipTest("No Metal 4 graph on this device")
        self.assertEqual(result.returncode, 0, (report["stage"], result.stderr[:300]))
        self.assertEqual((report["status"], report["stage"], report["fallback"]),
                         ("passed", "complete", "not_run"))
        self.assertEqual(report["probe"]["status"], "passed")
        self.assertEqual(report["deviceSupport"]["metal4.command_queue"], "supported")
        self.assertEqual(report["deviceSupport"]["metal4.family"], "supported")
        self.assertEqual(report["apiAvailability"]["metal4.os"], "available")
        self.assertEqual(report["apiAvailability"]["metal4.sdk"], "available")
        self.assertEqual((report["ordinaryReadbacks"], report["metal4Readbacks"], report["reuses"]),
                         (195, 193, 191))
        self.assertEqual(report["remainingHeapBytes"], 0)
        for name in ("rendererBytes", "peakOrdinaryHeapBytes", "peakMetal4HeapBytes"):
            self.assertTrue(0 < report[name] <= 16 << 20)
        rows = report["samples"]
        self.assertEqual([r["tick"] for r in rows], list(range(12, 192)))
        self.assertEqual(len(report["memory"]), 6)
        for field in ("referenceSHA256", "injectedUnavailableSHA256", "injectedRefusalSHA256", "restartSHA256"):
            self.assertEqual(report[field], rows[0]["ordinarySHA256"])
        self.assertNotEqual(rows[0]["ordinarySHA256"], rows[-1]["ordinarySHA256"])
        for row in rows:
            w, h = (320, 180) if 72 <= row["tick"] < 132 else (640, 360)
            self.assertEqual((row["width"], row["height"]), (w, h))
            for key in ("ordinaryCPUMs", "metal4CPUMs", "ordinaryGPUMs", "metal4GPUMs"):
                self.assertTrue(math.isfinite(row[key]) and row[key] > 0)
            self.assertEqual(row["ordinarySHA256"], row["metal4SHA256"])
            self.assertRegex(row["ordinarySHA256"], r"^[0-9a-f]{64}$")
            if row["tick"] not in (12, 71, 72, 131, 132, 191):
                self.assertNotIn("ordinaryPixels", row)
                self.assertNotIn("metal4Pixels", row)
                continue
            a = base64.b64decode(row["ordinaryPixels"], validate=True)
            b = base64.b64decode(row["metal4Pixels"], validate=True)
            self.assertEqual(len(a), w*h*4)
            self.assertEqual(sha256(a).hexdigest(), row["ordinarySHA256"])
            self.assertTrue(a == b)
            clear = a[:4]
            self.assertNotEqual(clear[:3], bytes(3))
            count = sum(px == clear for (px,) in struct.iter_unpack("4s", a))
            self.assertTrue(w*h*0.01 <= count <= w*h*0.99)

        # A changed clear affects only the candidate. Keep both readbacks
        # and the failed decision even after successful ordinary recovery.
        bad = subprocess.run([str(DEMO), "--metal4-diagnostic", "--scene-graph", "--include-pixels",
                              "--inject-mismatch"], capture_output=True, timeout=120)
        self.assertEqual(bad.returncode, 1, bad.stderr[:300])
        refused = json.loads(bad.stdout)
        self.assertIs(refused["injectMismatch"], True)
        self.assertEqual((refused["status"], refused["failure"], refused["fallback"]),
                         ("failed", "parity_mismatch", "ordinary"))
        self.assertEqual(refused["remainingHeapBytes"], 0)
        self.assertGreater(refused["peakOrdinaryHeapBytes"], 0)
        self.assertGreater(refused["peakMetal4HeapBytes"], 0)
        self.assertEqual((refused["ordinaryReadbacks"], refused["metal4Readbacks"]), (17, 14))
        self.assertEqual(refused["samples"], [])
        failure = refused["failedPair"]
        self.assertEqual((failure["tick"], failure["width"], failure["height"]), (12, 640, 360))
        self.assertEqual(failure["ordinary"]["sha256"], report["referenceSHA256"])
        self.assertNotEqual(failure["ordinary"]["sha256"], failure["metal4"]["sha256"])
        for key in ("ordinary", "metal4"):
            item = failure[key]
            self.assertEqual((item["instances"], item["draws"]), (3, 3))
            self.assertGreater(item["triangles"], 0)
            pixels = base64.b64decode(item["pixels"], validate=True)
            self.assertEqual(len(pixels), 640*360*4)
            self.assertEqual(sha256(pixels).hexdigest(), item["sha256"])

    def test_headless_adaptive_report(self):
        result = subprocess.run([str(DEMO), "--adaptive-report"], check=True,
                                capture_output=True, text=True, timeout=10)
        report = json.loads(result.stdout)
        self.assertEqual(report["schemaVersion"], 1)
        self.assertEqual(report["hardware"]["schemaVersion"], 2)
        ceiling = report["limits"]["maximumRequestedFPS"]
        self.assertIn(ceiling, (30, 60, 120))
        self.assertEqual(report["initialRequestedFPS"], min(60, ceiling))
        self.assertNotIn("measuredFPS", report)
        self.assertEqual(report["deviceSupport"]["metal4.command_queue"], "unknown")
        self.assertIn(report["apiAvailability"]["metal4.os"], ("available", "unavailable"))
        if not report["hardware"].get("gpu") or not report["hardware"].get("display"):
            self.assertEqual(ceiling, 30)
        if ceiling == 120:
            self.assertGreaterEqual(report["hardware"]["display"]["modeRefreshHz"], 120)

    def test_headless_hardware_report(self):
        result = subprocess.run([str(DEMO), "--hardware-report"], check=True,
                                capture_output=True, text=True, timeout=5)
        report = json.loads(result.stdout)
        self.assertEqual(report["schemaVersion"], 2)
        self.assertGreater(report["activeLogicalCPUCount"], 0)
        self.assertGreater(report["physicalMemoryBytes"], 0)
        self.assertNotIn("requestedFPS", report)
        self.assertNotIn("measuredFPS", report)

    @unittest.skipUnless(WITH_METAL or os.environ.get("GITHUB_ACTIONS") == "true", "Requires offscreen Metal")
    def test_residential_route(self):
        from courtyard_quality import check_route, inspect_small, SMALL
        with tempfile.TemporaryDirectory() as directory:
            env = dict(os.environ, AEGIS_WEATHER_EVIDENCE_DIR=directory)
            result = subprocess.run([str(DEMO), "--residential-check"], env=env,
                                    capture_output=True, text=True, timeout=60)
            self.assertEqual(result.returncode, 0,
                             f"{len(list(Path(directory).glob('*.png')))} captures written\n"
                             f"{result.stdout[-1200:]}\n{result.stderr[-1200:]}")
            self.assertIn("Home route passed", result.stdout)
            self.assertIn("16 frames with readback", result.stdout)
            for name in ("poolTrace", "frontTrace", "hero", "garden", "parking", "evening", "living", "rain",
                         "kitchen", "lounge", "suite", "cockpit", "passenger", "portraitF", "portraitM", "smileF", "smileM"):
                self.assertGreater((Path(directory) / (name + ".png")).stat().st_size, 1024)

            self.assertNotEqual((Path(directory) / "portraitF.png").read_bytes(),
                                (Path(directory) / "portraitM.png").read_bytes())
            evidence = check_route(Path(directory), result.stdout, SMALL)
            inspect_small(Path(directory))
            print("Courtyard Metal route passed", len(evidence["pngSHA256"]), "captures,",
                  evidence["rendererBytes"], "logical renderer bytes")

    @unittest.skipUnless(os.environ.get("AEGIS_TEST_HOUSE_LIGHT_REFERENCE") == "1",
                         "Opt-in reduced-house signal reference")
    def test_residential_light_reference(self):
        reports = []
        keys = {"referenceHighProxyRetained", "referenceHighProxySuppressed",
                "referenceLowProxyRetained", "referenceLowProxySuppressed", "ambiguous", "anomalous"}
        for _ in range(2):
            result = subprocess.run([str(DEMO), "--residential-light-reference"],
                                    capture_output=True, text=True, timeout=180)
            self.assertEqual(result.returncode, 0, result.stderr[-1200:])
            report = json.loads(result.stdout)
            self.assertEqual(report["schemaVersion"], 1)
            self.assertEqual(report["scope"], "reduced-house-contribution-signal-preflight")
            self.assertIn("not a visibility or quality verdict", report["interpretation"])
            self.assertIn("does not prove raster primitive identity", report["geometryInterpretation"])
            self.assertEqual((report["width"], report["height"]), (320, 180))
            self.assertEqual((report["linearLitThreshold"], report["linearDarkThreshold"],
                              report["proxyLitFraction"], report["proxyDarkFraction"],
                              report["negativeDeltaTolerance"], report["maximumProxyFraction"]),
                             (0.002, 0.00025, 0.8, 0.2, 0.00025, 1.05))
            self.assertEqual([v["view"] for v in report["views"]],
                             ["ground-same-floor", "upper-other-floor", "upper-same-floor"])
            self.assertEqual([v["lampID"] for v in report["views"]], [602, 600, 603])
            self.assertEqual([v["lampPositionMeters"] for v in report["views"]],
                             [[0, 2.55, 3], [-4.4, 2.15, -1.8], [0, 5.9, 0]])
            for view in report["views"]:
                self.assertEqual((view["lampIntensity"], view["lampRangeMeters"]), (8, 6))
                self.assertEqual(len(view["lampColorLinear"]), 3)
                for actual, expected in zip(view["lampColorLinear"], (1, 0.63, 0.34)):
                    self.assertAlmostEqual(actual, expected, places=6)
                self.assertEqual(view["eligiblePixels"] + view["excludedPixels"], 320 * 180)
                self.assertGreater(view["eligiblePixels"], 0)
                self.assertLessEqual(view["excludedNegative"], view["excludedPixels"])
                self.assertEqual(set(view["counts"]), keys)
                self.assertEqual(sum(view["counts"].values()), view["eligiblePixels"])
                counts = view["counts"]
                high = counts["referenceHighProxyRetained"] + counts["referenceHighProxySuppressed"]
                low = counts["referenceLowProxyRetained"] + counts["referenceLowProxySuppressed"]
                expected = "both" if high and low else "high-only" if high else "low-only" if low else "none"
                self.assertEqual(view["signalBands"], expected)
                geometry = view["geometrySamples"]
                primary = ("primaryMiss", "primaryAmbiguous", "guideUnavailable", "depthOrGuideUnconfirmed", "primaryDepthConsistent")
                outcomes = ("skinExcluded", "lightOutOfRange", "backface", "endpointAmbiguous",
                            "shadowAmbiguous", "segmentOpen", "segmentCovered")
                self.assertEqual(set(geometry), set(primary + outcomes))
                self.assertTrue(all(isinstance(value, int) and value >= 0 for value in geometry.values()))
                self.assertEqual(sum(geometry[k] for k in primary), 50)
                self.assertEqual(sum(geometry[k] for k in outcomes), geometry["primaryDepthConsistent"])
                expectedCoverage = "open-and-covered" if geometry["segmentOpen"] and geometry["segmentCovered"] else "insufficient"
                self.assertEqual(view["geometryCoverage"], expectedCoverage)
            ground = report["views"][0]["counts"]
            self.assertGreater(ground["referenceHighProxyRetained"] + ground["referenceHighProxySuppressed"], 0,
                               "same-floor control has no measurable trace contribution")
            reports.append(report)
        self.assertEqual(reports[0], reports[1], "repeated signal report changed")
        print("Repeated house light signal report:", json.dumps(reports[0], sort_keys=True))

    @unittest.skipUnless(os.environ.get("AEGIS_TEST_WORKER_PAIRS") == "1", "requires four available physics workers")
    def test_paired_worker_costs(self):
        result = subprocess.run([DEMO, "--snapshot-interaction-check", "--worker-costs", "--paired"],
                                check=True, capture_output=True, text=True, timeout=240)
        rows = list(csv.DictReader(result.stdout.splitlines()))
        self.assertEqual(len(rows), 366)
        for scene in ("grid", "stack", "convoy"):
            data = [r for r in rows if r["scene"] == scene]
            self.assertEqual(len(data), 122)
            for row in data:
                for field in ("mean_ns", "p95_ns", "peak_bytes"):
                    self.assertGreater(int(row[field]), 0)
            fixed = data[:75]
            costs = []
            for workers in range(5):
                runs = [r for r in fixed if r["mode"] == "fixed" and int(r["admitted"]) == workers]
                self.assertEqual([int(r["round"]) for r in runs], list(range(15)))
                costs.append(tuple(sorted(int(r[k]) for r in runs)[7] for k in ("mean_ns", "p95_ns")))
            mean, tail = costs[0]
            proposed = min((m, i) for i, (m, t) in enumerate(costs)
                           if i == 0 or (10*m <= 9*mean and 10*t <= 11*tail))[1]
            passes = []
            for index in range(16):
                pair = data[75 + 2*index:77 + 2*index]
                control, candidate = pair if index % 2 == 0 else pair[::-1]
                self.assertEqual([(r["mode"], int(r["round"]), int(r["admitted"])) for r in (control, candidate)],
                                 [("control", index, 0), ("candidate" if proposed else "diagnostic", index, proposed or 1)])
                passes.append(10*int(candidate["mean_ns"]) <= 9*int(control["mean_ns"])
                              and 10*int(candidate["p95_ns"]) <= 11*int(control["p95_ns"]))
            confirmed = all(sum(group) >= 7 for group in (passes[:8], passes[8:], passes[::2], passes[1::2]))
            verdict = "serial" if not proposed else ("confirmed" if confirmed else "inconclusive")
            score = f"{sum(passes)}/16" if proposed else "n/a"
            self.assertIn(f"Holdout {scene} proposed={proposed} verdict={verdict} passing={score}", result.stderr)
            selected = proposed if confirmed else 0
            self.assertEqual([(r["mode"], int(r["round"]), int(r["admitted"])) for r in data[107:]],
                             [("selected", i, selected) for i in range(15)])
            if scene == "stack":
                self.assertIn(f"Shared physics: 220 ticks, 4 sector loads, ceiling 4/0/4, selected {selected}, zero leases", result.stderr)
        self.assertIn("Shared character physics: 220 ticks, 4 sector loads, ceiling 4/0/4, selected 4, zero leases", result.stderr)

    def test_snapshot_interaction_vehicle_restart(self):
        with tempfile.TemporaryDirectory() as directory:
            slot = Path(directory) / "slot"

            def run(mode, path, success=True):
                result = subprocess.run([str(DEMO), "--snapshot-interaction-check", mode, str(path)],
                                        capture_output=True, text=True, timeout=20)
                if not success:
                    self.assertEqual(result.returncode, 1)
                    self.assertNotIn(directory, result.stderr)
                    self.assertFalse(result.stdout)
                    return
                self.assertEqual(result.returncode, 0, result.stderr)
                frames = json.loads(result.stdout)
                self.assertEqual([f["tick"] for f in frames], list(range(106, 481)))
                return frames

            expected = run("--record-vehicle", slot)
            original = (slot / "checkpoint-1").read_bytes()
            run("--record-vehicle", slot, False)
            bad = Path(directory) / "bad"
            bad.mkdir()
            damaged = bytearray(original[:-32])
            # Preserve the outer checksum while changing the stored vehicle identity.
            damaged[8 + 8] ^= 1
            for payload in [original[:100], damaged + sha256(damaged).digest()]:
                (bad / "checkpoint-1").write_bytes(payload)
                run("--restore-vehicle", bad, False)
            actual = run("--restore-vehicle", slot)
            self.assertEqual((slot / "checkpoint-1").read_bytes(), original)
            self.assertEqual(next(f["tick"] for f in actual if f["driving"]), 241)
            self.assertEqual(next(f["tick"] for f in actual if "reservedBy" not in f), 354)
            for a, b in zip(expected, actual):
                for key in ("cell", "driving", "reservedBy"):
                    self.assertEqual(a.get(key), b.get(key), (a["tick"], key))
                for key, tolerance in [("positions", 0.001), ("rotations", 0.0001)]:
                    self.assertEqual(len(a[key]), 5)
                    self.assertEqual(len(b[key]), 5)
                    for lhs, rhs in zip(a[key], b[key]):
                        self.assertLessEqual(math.dist(lhs, rhs), tolerance, (a["tick"], key))

    def test_snapshot_interaction_checks_bindings_pause_and_cell_transfer(self):
        result = subprocess.run([str(DEMO), "--snapshot-interaction-check"], check=True,
                                capture_output=True, text=True, timeout=20)
        self.assertIn("Snapshot interaction check passed.", result.stdout)
        self.assertIn("Vehicle crossing matched 480 ticks, 310 detailed", result.stdout)
        release = [line.split() for line in result.stdout.splitlines() if line.startswith("Wheel release ")]
        self.assertEqual(len(release), 1)
        self.assertEqual(int(release[0][2]), 30)
        self.assertLessEqual(float(release[0][4]), 0.025)
        self.assertGreaterEqual(float(release[0][6]), -0.001)
        self.assertGreaterEqual(float(release[0][8]), 0.030)
        recovery = [line.split() for line in result.stdout.splitlines() if line.startswith("Regrip ")]
        self.assertEqual([row[1] for row in recovery], ["keyboard", "controller"])
        for row in recovery:
            self.assertEqual(int(row[3]), 1128)
            self.assertLess(int(row[5]), 10_000_000)
        steps = [line.split() for line in result.stdout.splitlines() if line.startswith("Boarding step ")]
        self.assertEqual(len(steps), 2)
        for row in steps:
            self.assertLessEqual(float(row[3]), 0.01)
            self.assertLessEqual(float(row[5]), 0.01)
        support = [line.split() for line in result.stdout.splitlines() if line.startswith("Boarding support ")]
        self.assertEqual(len(support), 2)
        self.assertEqual(support[0], support[1])
        for row in support:
            ground, seat, overlap = int(row[3]), int(row[5]), int(row[7])
            self.assertEqual(ground + seat - overlap, 97)
            self.assertGreaterEqual(overlap, 2)
            self.assertGreaterEqual(ground, 63)
            self.assertLessEqual(float(row[9]), 0.01)
        soles = [line.split() for line in result.stdout.splitlines() if line.startswith("Boarding sole_error_m ")]
        self.assertEqual(len(soles), 2)
        for row in soles:
            self.assertLessEqual(float(row[2]), 0.015)
            self.assertGreater(int(row[4]), 0)
        doors = [line.split() for line in result.stdout.splitlines() if line.startswith("Driver door ")]
        self.assertEqual([row[2] for row in doors], ["keyboard", "controller"])
        for row in doors:
            self.assertEqual(int(row[4]), 1154)
            self.assertLess(int(row[6]), 10_000_000)
            self.assertEqual(row[7:], ["enter_tick", "606", "exit_tick", "1117"])
        digits = [line.split() for line in result.stdout.splitlines() if line.startswith("Coupe digits ")]
        self.assertEqual(len(digits), 1)
        self.assertEqual(int(digits[0][2]), 130)
        for value in [digits[0][4], digits[0][6]]:
            self.assertGreaterEqual(float(value), 0)
            self.assertLessEqual(float(value), 0.001)
        grips = [line.split() for line in result.stdout.splitlines() if line.startswith("Coupe grip stops ")]
        self.assertEqual(len(grips), 1)
        self.assertEqual(int(grips[0][3]), 13)
        self.assertLessEqual(float(grips[0][5]), 0.001)
        trips = [line.split() for line in result.stdout.splitlines() if line.startswith("Drive trip ")]
        self.assertEqual([row[2] for row in trips], ["keyboard", "controller"])
        self.assertEqual(trips[0][3:-1], trips[1][3:-1])
        for row in trips:
            metrics = dict(zip(row[3::2], map(float, row[4::2])))
            self.assertEqual(metrics["ticks"], 688)
            self.assertGreater(metrics["moving_z"], 5)
            self.assertGreater(abs(metrics["heading"]), 0.01)
            self.assertLess(metrics["reverse_mps"], -1)
            self.assertGreater(metrics["walk_m"], 1)
            self.assertLess(metrics["p95_ns"], 10_000_000)
        seat_checks = [line for line in result.stdout.splitlines() if line.startswith("Vehicle seats ")]
        self.assertEqual(len(seat_checks), 1)
        self.assertTrue(seat_checks[0].startswith(
            "Vehicle seats 32 blocked entries, exits and unloads, alternate exits, p95_ns "))
        self.assertLess(int(seat_checks[0].split()[-1]), 10_000_000)
        handling = [line.split() for line in result.stdout.splitlines() if line.startswith("Handling ")]
        self.assertEqual([float(row[1]) for row in handling], [1, 0.25, 1, 0.25])
        traces = [dict(zip(row[2::2], map(float, row[3::2]))) for row in handling]
        for trace in traces:
            self.assertLess(trace.pop("p95_ns"), 10_000_000)
            self.assertLess(trace.pop("peak_scratch_bytes"), 4 * 1024 * 1024)
            self.assertGreaterEqual(trace["contacts"], 1200)
            self.assertLess(trace["stop_m"], 20)
        self.assertEqual(traces[:2], traces[2:])
        self.assertGreater(traces[1]["stop_m"], traces[0]["stop_m"] + 0.25)
        for count in (1, 3):
            rows = [line.split() for line in result.stdout.splitlines() if line.startswith(f"Convoy {count} ")]
            self.assertEqual([row[2] for row in rows], ["serial", "batch"])
            serial, batch = [dict(zip(row[3::2], map(int, row[4::2]))) for row in rows]
            for key in ("drain", "contacts", "moving"):
                self.assertEqual(serial[key], batch[key])
            self.assertLessEqual(batch["drain"], 960)
            self.assertGreaterEqual(batch["moving"], 10)
            self.assertGreaterEqual(batch["contacts"], 4 * count * batch["moving"])
            for row in (serial, batch):
                self.assertLess(row["p95_ns"], 10_000_000)
                self.assertGreater(row["peak_scratch_bytes"], 0)

    @unittest.skipUnless(WITH_METAL, "Requires offscreen Metal")
    def test_snapshot_interaction_frame_changes(self):
        result = subprocess.run([str(DEMO), "--snapshot-interaction-metal-check"], check=True,
                                capture_output=True, text=True, timeout=30)
        self.assertIn("Snapshot interaction Metal check passed.", result.stdout)
        grips = [line.split() for line in result.stdout.splitlines() if line.startswith("Grip frame ")]
        self.assertEqual([row[2] for row in grips], ["held", "opening", "released", "recovered"])
        self.assertEqual(int(grips[0][4]), 0)
        self.assertGreater(int(grips[1][4]), 100)
        self.assertGreater(int(grips[2][4]), 500)
        self.assertEqual(int(grips[3][4]), 0)
        drivers = [line.split() for line in result.stdout.splitlines() if line.startswith("Driver pixels ")]
        self.assertEqual(len(drivers), 1)
        metrics = dict(zip(drivers[0][1::2], map(int, drivers[0][2::2])))
        self.assertGreater(metrics["pixels"], 20)
        self.assertGreater(metrics["cabin"], 1000)
        self.assertGreater(metrics["steering"], 200)
        self.assertGreater(metrics["arms"], 200)
        self.assertGreater(metrics["glass"], 100)
        self.assertLessEqual(metrics["logical_bytes"], 64 * 1024 * 1024)
        frames = [line.split() for line in result.stdout.splitlines() if line.startswith("Drive frame ")]
        self.assertEqual([int(row[2]) for row in frames], [30, 190, 688])
        for row in frames:
            self.assertGreater(int(row[4]), 1000)
            if int(row[2]) == 190:
                self.assertEqual(int(row[6]), 0)
            else:
                self.assertGreater(int(row[6]), 100)

    def check_boarding_reveal(self, frames, stdout):
        reports = [row for row in stdout.splitlines() if row.startswith("Boarding reveal ")]
        if "Temporal boarding skipped: MetalFX temporal unavailable" in stdout:
            self.assertEqual(reports, [])
            return
        if reports == ["Boarding reveal unavailable"]:
            return
        bypass = [line.split() for line in stdout.splitlines() if line.startswith("Native glass changed pixels ")]
        self.assertEqual(len(bypass), 1)
        self.assertGreater(int(bypass[0][4]), 100)
        self.assertEqual(bypass[0][8], "0")
        self.assertGreaterEqual(int(bypass[0][9]), 20)
        self.assertEqual(len(reports), 1)
        row = reports[0].split()
        self.assertEqual(row[3], "marked")
        self.assertEqual((row[5], row[8], row[11]), ("MAE", "whole", "comparison"))
        mask = frames.pop("reveal-mask.r8")
        self.assertEqual(len(mask), 640 * 360)
        self.assertEqual(set(mask), {0, 255})
        self.assertEqual(mask.count(255), int(row[4]))
        self.assertTrue(20 <= int(row[4]) <= 23040)
        depths = [memoryview(frames.pop("reveal-" + name + ".depth32f")).cast("f")
                  for name in ("before", "after", "empty")]
        images = [frames.pop("reveal-" + name + ".rgba16f") for name in ("reference", "baseline", "candidate", "corrected")]
        self.assertTrue(all(len(depth) == 1280 * 720 for depth in depths))
        self.assertTrue(all(len(image) == 1280 * 720 * 8 for image in images))
        # This is the first change after reset, at zero jitter. Every pixel
        # outside the 2x reactive footprint must preserve raw reconstruction.
        raw = memoryview(images[2]).cast("Q")
        result = memoryview(images[3]).cast("Q")
        changed = [i for i, (x, y) in enumerate(zip(raw, result)) if x != y]
        self.assertTrue(changed)
        for i in changed:
            x, y = (i % 1280)//2, i // 2560
            self.assertEqual(mask[y*640 + x], 255)
            votes = sum(mask[min(359, max(0, y+dy))*640 + min(639, max(0, x+dx))] == 255
                        for dy in (-1, 0, 1) for dx in (-1, 0, 1))
            self.assertGreaterEqual(votes, 5)
            self.assertEqual(raw[i] >> 48, result[i] >> 48)
        corrected = [line.split() for line in stdout.splitlines() if line.startswith("Local correction MAE ")]
        self.assertEqual(len(corrected), 1)
        corrected_bg, corrected_reveal, corrected_whole = map(float, corrected[0][3:6])
        revealed = [i for i, (a, b) in enumerate(zip(*depths[:2])) if b - a > 0.0002]
        exposed = {i for i in revealed if abs(depths[1][i] - depths[2][i]) <= 2**-24}
        background = [line.split() for line in stdout.splitlines() if line.startswith("Exposed background ")]
        self.assertEqual(len(background), 1)
        self.assertEqual(len(exposed), int(background[0][2]))
        self.assertGreaterEqual(len(exposed), 20)
        self.assertGreaterEqual(len(revealed), 20)
        self.assertEqual(len(revealed), int(row[2]))
        errors = [0.0] * 3
        background_errors = [0.0] * 3

        def mapped(image, index):
            values = struct.unpack_from("<3e", image, index * 8)
            self.assertTrue(all(math.isfinite(x) for x in values))
            return [max(x, 0) / (1 + max(x, 0)) for x in values]
        for i in revealed:
            reference = mapped(images[0], i)
            for j in range(3):
                delta = sum(abs(a - b) for a, b in zip(reference, mapped(images[j+1], i))) / 3
                errors[j] += delta
                if i in exposed:
                    background_errors[j] += delta
        old, new = map(float, background[0][4:6])
        for error, reported in zip(background_errors, (old, new, corrected_bg)):
            self.assertAlmostEqual(error / len(exposed), reported, delta=1e-6)
        baseline, candidate = map(float, row[6:8])
        for error, reported in zip(errors, (baseline, candidate, corrected_reveal)):
            self.assertAlmostEqual(error / len(revealed), reported, delta=1e-6)
        whole, masked = map(float, row[9:11])
        self.assertTrue(0 <= whole <= 1 and 0 <= masked <= 1)
        within = new <= old + 0.002 and candidate <= baseline + 0.002 and masked <= whole + 0.002
        self.assertEqual(row[12], "within-budget" if within else "rejected")
        self.assertTrue(0 <= corrected_whole <= 1)
        local = (corrected_bg <= new and corrected_bg <= old + 0.002 and corrected_reveal <= baseline + 0.002
                 and corrected_whole <= whole + 0.002)
        self.assertEqual(corrected[0][6], "within-budget" if local else "rejected")

    @unittest.skipUnless(WITH_METAL, "Requires offscreen Metal")
    def test_snapshot_interaction_capture_preserves_existing_files(self):
        for flag, folder, names in [
            ("--capture", "aegis-drive-captures", ["tick-30", "tick-190", "tick-688"]),
            ("--capture-cabin", "aegis-cabin-captures", ["turn", "neutral", "empty"]),
            ("--capture-grip", "aegis-grip-captures", ["held", "opening", "released", "recovered"]),
            ("--capture-door", "aegis-door-captures", ["closed", "opening", "open", "seated"]),
        ]:
            with self.subTest(flag=flag), tempfile.TemporaryDirectory() as directory:
                def capture():
                    return subprocess.run([str(DEMO), "--snapshot-interaction-metal-check", flag],
                                          cwd=directory, capture_output=True, text=True, timeout=30)
                result = capture()
                self.assertEqual(result.returncode, 0, result.stderr)
                output = Path(directory) / folder
                frames = {p.name: p.read_bytes() for p in output.iterdir()}
                expected = {name + ".bgra" for name in names}
                if flag == "--capture-door":
                    self.check_boarding_reveal(frames, result.stdout)
                    bodies = ["enter-lower", "enter-pivot", "exit-pivot", "exit-lower",
                              "enter-plant", "enter-seat", "exit-seat", "exit-plant"]
                    expected.update(name + "-" + end + ".bgra" for name in ("enter-plant", "exit-plant")
                                    for end in ("lower", "upper"))
                    expected.update(name + ".bgra" for name in bodies)
                    expected.update(name + "-control.bgra" for name in names + bodies)
                self.assertEqual(set(frames), expected)
                if flag == "--capture-door":
                    temporal = [line for line in result.stdout.splitlines() if line.startswith("Temporal boarding ")]
                    self.assertEqual(len(temporal), 1)
                    if temporal[0] != "Temporal boarding skipped: MetalFX temporal unavailable":
                        counts = json.loads(temporal[0].removeprefix("Temporal boarding moving pixels "))
                        self.assertEqual(len(counts), 9)
                        for i, count in enumerate(counts):
                            if i in (0, 2, 6, 7):
                                self.assertEqual(count, 0)
                            else:
                                self.assertTrue(20 <= count <= 640 * 360)
                    blends = [line.split() for line in result.stdout.splitlines() if line.startswith("Vertex blend ")]
                    self.assertEqual([row[2] for row in blends], ["enter-plant", "exit-plant"])
                    self.assertTrue(all(int(row[4]) > 0 and int(row[6]) > 0 for row in blends))
                    for row in blends:
                        actual = memoryview(frames[row[2] + ".bgra"]).cast("I")
                        for end, count in (("lower", row[4]), ("upper", row[6])):
                            reference = memoryview(frames[row[2] + "-" + end + ".bgra"]).cast("I")
                            self.assertEqual(sum(a != b for a,b in zip(actual, reference)), int(count))
                    lines = result.stdout.splitlines()
                    samples = [line.split() for line in lines if line.startswith("Plant sample ")]
                    summary = next(line.split() for line in lines if line.startswith("Boarding support "))
                    step = next(line.split() for line in lines if line.startswith("Boarding step "))
                    self.assertEqual([int(row[2]) for row in samples], list(range(int(summary[3]))))
                    self.assertGreaterEqual(len(samples), 63)
                    points = [list(map(float, row[3:])) for row in samples]
                    self.assertTrue(all(len(p) == 6 and all(map(math.isfinite, p)) for p in points))
                    for start, reported in ((0, step[3]), (3, step[5])):
                        peak = max(math.dist(a[start:start+3], b[start:start+3])
                                   for a,b in zip(points, points[1:]))
                        self.assertLessEqual(peak, 0.01)
                        self.assertAlmostEqual(peak, float(reported), delta=0.000001)
                    drift = max(math.hypot(p[0]+1.23, p[2]+0.234) for p in points)
                    self.assertLessEqual(drift, 0.01)
                    self.assertAlmostEqual(drift, float(summary[9]), delta=0.000001)
                    doors = [line.split() for line in result.stdout.splitlines() if line.startswith("Door frame ")]
                    self.assertEqual([row[2] for row in doors], names)
                    self.assertEqual(int(doors[0][4]), 0)
                    self.assertTrue(all(int(row[4]) > 100 for row in doors[1:]))
                    self.assertEqual([int(row[6]) for row in doors], [396, 414, 431, 606])
                    self.assertEqual(len({frames[name + ".bgra"] for name in names}), 4)
                    motion = [line.split() for line in result.stdout.splitlines() if line.startswith("Body frame ")]
                    self.assertEqual([row[2] for row in motion], bodies)
                    self.assertEqual([int(row[6]) for row in motion], [508, 536, 1013, 1041, 528, 542, 1007, 1021])
                    self.assertTrue(all(int(row[4]) > 100 for row in motion))
                    for row in doors + motion:
                        self.assertEqual(row[8], row[2] + "-control.bgra")
                        actual = memoryview(frames[row[2] + ".bgra"]).cast("I")
                        baseline = memoryview(frames[row[8]]).cast("I")
                        self.assertEqual(sum(a != b for a,b in zip(actual, baseline)), int(row[4]))
                if flag == "--capture-grip":
                    self.assertEqual(frames["held.bgra"], frames["recovered.bgra"])
                self.assertEqual(len({frames[name + ".bgra"] for name in names[:3]}), 3)
                self.assertTrue(all(len(data) == 640 * 360 * 4 for data in frames.values()))
                sentinel = output / (names[0] + ".bgra")
                sentinel.write_bytes(b"preserve")
                self.assertEqual(capture().returncode, 1)
                self.assertEqual(sentinel.read_bytes(), b"preserve")

    def test_reference_walk_replays_curb_threshold_and_return(self):
        def replay():
            result = subprocess.run([str(DEMO), "--reference-walk-check"], check=True,
                                    capture_output=True, text=True, timeout=5)
            return json.loads(result.stdout)

        points = replay()
        self.assertEqual(points, replay())
        self.assertEqual([(p["name"], p["tick"]) for p in points],
                         [("curb", 0), ("threshold", 101), ("counter", 141), ("curb-return", 237)])
        for point, x in zip(points, [7, 10.08, 12.28, 7]):
            self.assertFalse(point["driving"])
            self.assertAlmostEqual(point["xMeters"], x, delta=0.05)
            self.assertAlmostEqual(point["zMeters"], 7, delta=0.05)

    def test_sector_route_crossing_collision_and_reset(self):
        result = subprocess.run([str(DEMO), "--sector-route-check"], check=True,
                                capture_output=True, text=True, timeout=5)
        steps = json.loads(result.stdout)
        self.assertEqual([step["sector"] for step in steps], [0, 1, 2, 2, 0])
        self.assertEqual([step["residentSectors"] for step in steps], [2, 3, 2, 2, 2])
        self.assertEqual([step["complete"] for step in steps], [False, False, True, True, False])
        self.assertAlmostEqual(steps[2]["distanceMeters"], 18)
        self.assertEqual(steps[3]["distanceMeters"], 21.5)
        self.assertEqual(steps[-1], steps[0])

    def test_async_sector_route_waits_at_each_seam_and_resets(self):
        result = subprocess.run([str(DEMO), "--async-sector-route-check"], check=True,
                                capture_output=True, text=True, timeout=5)
        steps = json.loads(result.stdout)
        self.assertEqual([step["sector"] for step in steps], [0, 1, 2, 1, 0])
        self.assertEqual([step["complete"] for step in steps], [False, False, True, True, False])
        self.assertGreaterEqual(steps[1]["distanceMeters"], 15.99)
        self.assertLess(steps[1]["distanceMeters"], 16)
        self.assertGreaterEqual(steps[3]["distanceMeters"], 8)
        self.assertLessEqual(steps[3]["distanceMeters"], 8.011)
        self.assertEqual(steps[-1], steps[0])

    @unittest.skipUnless(os.environ.get("AEGIS_TEST_REPLAY_DISPLAY") == "1", "requires a compatible active display")
    def test_streamed_replay_preparation_never_presents_or_replaces(self):
        revision = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
        toolchain = subprocess.check_output(["swift", "--version"], text=True).splitlines()[0]
        trace = subprocess.check_output([DEMO, "--streamed-sector-replay-trace"], timeout=5)
        fixtures = Path(__file__).resolve().parents[1] / "Samples" / "NativeWindow" / "SectorFixtures"
        packs = [sha256((fixtures / f"sector-{i}.mesh.json").read_bytes()).hexdigest() for i in range(3)]
        with tempfile.TemporaryDirectory() as parent:
            dest = Path(parent) / "prepared"
            args = [DEMO, "--streamed-sector-replay-capture", revision, toolchain, dest, "--prepare"]
            def prepare():
                subprocess.run(args, capture_output=True, check=True, timeout=15)
                self.assertEqual({p.name for p in dest.iterdir()}, {"hardware-report.json", "route.json", "plan.json", "settings.json"})
                plan = json.loads((dest / "plan.json").read_bytes())
                hardware = (dest / "hardware-report.json").read_bytes()
                self.assertEqual(plan["displayID"], json.loads(hardware)["display"]["displayID"])
                self.assertEqual(plan["hardwareReportSHA256"], sha256(hardware).hexdigest())
                self.assertEqual(plan["routeSHA256"], sha256(trace).hexdigest())
                self.assertEqual((dest / "route.json").read_bytes(), trace)
                self.assertEqual(plan["binarySHA256"], sha256(DEMO.read_bytes()).hexdigest())
                self.assertEqual((plan["commit"], plan["toolchain"]), (revision, toolchain))
                self.assertEqual(plan["packSHA256"], packs)
                self.assertEqual(plan["buildID"], "streamed-sector-native-sdr-readback-v2")
                settings = {"contentVersion": plan["buildID"], "targetFPS": 60, "renderMode": "native",
                            "internalWidth": 1920, "internalHeight": 1080, "outputWidth": 1920, "outputHeight": 1080,
                            "qualityOptions": {"sectorPackSHA256": packs, "directSDRReadback": "every-frame",
                                               "sampleFrameID": 180, "sampleRouteFrameID": 3780},
                            "reconstructionSettings": None}
                workload = json.dumps(settings, sort_keys=True, separators=(",", ":")).encode()
                self.assertEqual((dest / "settings.json").read_bytes(), workload)
                self.assertEqual(plan["workloadSHA256"], sha256(workload).hexdigest())
                self.assertEqual(plan["mode"], "prepare")
            prepare()
            before = {p.name: p.read_bytes() for p in dest.iterdir()}
            refused = subprocess.run(args, capture_output=True, timeout=10)
            self.assertNotEqual(refused.returncode, 0)
            self.assertEqual({p.name: p.read_bytes() for p in dest.iterdir()}, before)
            dest = Path(parent) / "retry"
            args[-2] = dest
            prepare()

    def test_streamed_sector_replay_trace_covers_warmup_and_measurement(self):
        command = [str(DEMO), "--streamed-sector-replay-trace"]
        route_bytes = subprocess.run(command, check=True, capture_output=True, timeout=5).stdout
        route = json.loads(route_bytes)
        self.assertEqual(set(route), {"schemaVersion", "routeId", "inputSource", "durationSeconds", "events"})
        self.assertEqual((route["schemaVersion"], route["routeId"], route["inputSource"], route["durationSeconds"]),
                         (1, "streamed-sector-replay-60hz-v1", "fixed-time-trace", 240))
        steps = []
        buttons = []
        previous_step = 0
        events = route["events"]
        self.assertEqual(events[0], {"atSeconds": 0, "buttons": []})
        self.assertEqual(events[-1], {"atSeconds": 240, "buttons": []})
        self.assertEqual(len(events), 470)
        for index, event in enumerate(events):
            self.assertEqual(set(event), {"atSeconds", "buttons"})
            timestamp_steps = event["atSeconds"] * 60
            step = round(timestamp_steps)
            self.assertAlmostEqual(timestamp_steps, step, places=8)
            if index > 0:
                self.assertGreater(step, previous_step)
            self.assertIn(event["buttons"], [[], ["d"], ["a"], ["e"], ["r"]])
            steps.extend(["".join(buttons) or "."] * (step - previous_step))
            previous_step = step
            buttons = event["buttons"]

        # The original route visits the middle and goal, acts there, returns, and resets.
        cycle = "d" * 80 + "..." + "d" * 90 + "...e" + "a" * 90 + "...r..."
        warmup = "".join(steps[:3600])
        measured = "".join(steps[3600:])
        self.assertEqual(warmup, "..." + cycle * 13 + "." * 35)
        self.assertEqual(measured, "..." + cycle * 39 + "." * 111)

        digest = sha256(route_bytes).hexdigest()
        verified = subprocess.run(command + ["--expect-sha256", digest], check=True, capture_output=True, timeout=5)
        self.assertEqual(verified.stdout, route_bytes)
        actions = list(re.finditer(rb'"buttons":\["e"\]', route_bytes))
        first_measured_action = actions[warmup.count("e")]
        edited = route_bytes[:first_measured_action.start()] + b'"buttons":[]' + route_bytes[first_measured_action.end():]
        rejected = subprocess.run(command + ["--expect-sha256", sha256(edited).hexdigest()],
                                  capture_output=True, timeout=5)
        self.assertEqual(rejected.returncode, 1)
        self.assertEqual(rejected.stdout, b"")
        self.assertIn(b"SectorRoute replay SHA-256 does not match", rejected.stderr)
        print(f"SectorRoute trace {digest}: {len(warmup)} warm-up and {len(measured)} measured input steps; "
              "edited measurement trace rejected.")

    @unittest.skipUnless(WITH_METAL, "requires a Metal device")
    def test_streamed_sector_feedback(self):
        command = [str(DEMO), "--streamed-sector-route-report"]
        rejected = subprocess.run(command + ["--feedback", "--feedback"], capture_output=True, timeout=10)
        self.assertNotEqual(rejected.returncode, 0)
        self.assertIn(b"Usage:", rejected.stderr)
        baseline = subprocess.run(command, check=True, capture_output=True, timeout=10)
        result = subprocess.run(command + ["--feedback"], check=True, capture_output=True, timeout=10)
        report = json.loads(result.stdout)
        frames = streamed_route_frames(report)
        self.assertEqual(frames, streamed_route_frames(json.loads(baseline.stdout)))
        rows = [json.loads(line) for line in result.stderr.splitlines() if line.startswith(b'{')]
        self.assertEqual([row["routeFrameId"] for row in rows], [key for key, _ in frames])
        recovery = 0
        for row, phase in zip(rows, report["phases"][1:]):
            self.assertAlmostEqual(row["gpuNS"], phase["gpuCommandMS"] * 1e6, delta=0.51)
            for key in ("gpuNS", "settlementNS", "peakUpdateNS"):
                self.assertGreater(row[key], 0)
                self.assertLessEqual(row[key], row["windowNS"])
            self.assertIn(row["optionalTileBytes"], (0, 512))
            if row["windowNS"] > 250_000_000 or row["thermalRaw"] not in range(4):
                expected = "telemetryUnavailable"
            elif row["thermalRaw"] >= 2:
                expected = "thermal"
            elif row["gpuNS"] >= 6_400_000:
                expected = "gpu"
            elif row["peakUpdateNS"] >= 3_200_000:
                expected = "cpu"
            elif row["settlementNS"] >= 16_000_000:
                expected = "storage"
            else:
                expected = "none"
            self.assertEqual(row["bottleneck"], expected)
            if expected in ("cpu", "gpu", "thermal") or (recovery and expected == "telemetryUnavailable"):
                recovery = 2
            elif expected in ("none", "storage") and recovery:
                recovery -= 1
            admitted = expected == "none" and recovery == 0
            self.assertEqual(row["workerHeadroom"], admitted)
            self.assertEqual(row["optionalTileBytes"], 512 if admitted else 0)

    @unittest.skipUnless(WITH_METAL, "requires a Metal device")
    def test_streamed_sector_prefetch(self):
        command = [str(DEMO), "--streamed-sector-route-report"]
        rejected = subprocess.run(command + ["--feedback", "--prefetch"], capture_output=True, timeout=10)
        self.assertNotEqual(rejected.returncode, 0)
        self.assertIn(b"Usage:", rejected.stderr)
        baseline = subprocess.run(command, check=True, capture_output=True, timeout=10)
        result = subprocess.run(command + ["--prefetch"], check=True, capture_output=True, timeout=10)
        report = json.loads(result.stdout)
        frames = streamed_route_frames(report)
        self.assertEqual(frames, streamed_route_frames(json.loads(baseline.stdout)))
        rows = [json.loads(line) for line in result.stderr.splitlines() if line.startswith(b'{')]
        self.assertEqual(len(rows), 41)
        for index, (frame, _) in enumerate(frames):
            row = rows.pop(0)
            self.assertEqual(row["routeFrameId"], frame)
            if index % 4 == 0 and index < 32:
                outcome = rows.pop(0)
                self.assertEqual(outcome["prefetchAfter"], frame)
                self.assertEqual(outcome["sector"], 2)
                self.assertIsInstance(outcome["residentBeforeMovement"], bool)
                if outcome["residentBeforeMovement"]:
                    self.assertEqual(row["optionalTileBytes"], 512)
        self.assertFalse(rows)

    @unittest.skipUnless(WITH_METAL, "requires a Metal device")
    def test_streamed_sector_async_prefetch(self):
        command = [str(DEMO), "--streamed-sector-route-report"]
        baseline = subprocess.run(command, check=True, capture_output=True, timeout=10)
        result = subprocess.run(command + ["--async-prefetch"], check=True, capture_output=True, timeout=10)
        frames = streamed_route_frames(json.loads(result.stdout))
        self.assertEqual(frames, streamed_route_frames(json.loads(baseline.stdout)))
        rows = [json.loads(line) for line in result.stderr.splitlines() if line.startswith(b'{')]
        self.assertEqual([row["prefetchAfter"] for row in rows], [key for key, _ in frames[:-1:2]])
        self.assertEqual([row["sector"] for row in rows], [2, 0] * 8)
        self.assertEqual([row["requiredFrame"] for row in rows], [key for key, _ in frames[1::2]])
        for row in rows:
            self.assertIn(row["grantBytes"], (0, 512))
            self.assertIsInstance(row["admitted"], bool)
            self.assertEqual(row["generation"], 0)
            if row["admitted"]:
                self.assertEqual(row["grantBytes"], 512)
                self.assertIn(row["priorLoad"], ("resident", "loading"))
            else:
                self.assertIn(row["priorLoad"], ("absent", "deferred"))

    @unittest.skipUnless(WITH_METAL or os.environ.get("GITHUB_ACTIONS") == "true", "requires a Metal device")
    def test_streamed_sector_measurement_schema(self):
        def replay():
            result = subprocess.run([str(DEMO), "--streamed-sector-route-report"], check=True,
                                    capture_output=True, text=True, timeout=10)
            return json.loads(result.stdout)

        report = replay()
        self.assertEqual((report["schemaVersion"], report["width"], report["height"]), (2, 128, 128))
        cycles = report["cycles"]
        self.assertEqual(cycles, 8)
        self.assertTrue(report["resetRestoresPixels"])
        phases = report["phases"]
        self.assertEqual([phase["name"] for phase in phases],
                         ["beforeRenderer", "start"] + ["middle", "goal", "return", "reset"] * cycles)
        self.assertEqual([phase["installedMeshes"] for phase in phases], [0, 2] + [3, 2, 3, 2] * cycles)
        for reset in phases[5::4]:
            self.assertEqual(reset["logicalMeshBytes"], phases[1]["logicalMeshBytes"])
        self.assertGreater(phases[1]["logicalMeshBytes"], 0)
        self.assertGreaterEqual(report["peakLogicalMeshBytes"], max(phase["logicalMeshBytes"] for phase in phases))
        self.assertLessEqual(report["peakLogicalMeshBytes"], report["budgetBytes"])
        for phase in phases:
            self.assertGreater(phase["memory"]["processPhysicalFootprintBytes"], 0)
            self.assertGreaterEqual(phase["memory"]["metalAllocatedBytes"], 0)
        self.assertNotIn("gpuCommandMS", phases[0])
        self.assertTrue(all(phase["gpuCommandMS"] > 0 for phase in phases[1:]))
        self.assertEqual(report["loadSettlementWall"]["samples"], 1 + 4 * cycles)
        self.assertEqual(report["updateCPU"]["withUpload"]["samples"], 1 + 2 * cycles)
        self.assertEqual(report["updateCPU"]["withEviction"]["samples"], 2 * cycles)
        for timing in [*report["updateCPU"].values(), report["loadSettlementWall"]]:
            self.assertGreaterEqual(timing["medianMS"], 0)
            self.assertLessEqual(timing["medianMS"], timing["p95MS"])
            self.assertLessEqual(timing["p95MS"], timing["maximumMS"])
        frames = streamed_route_frames(report)
        repeated = replay()
        repeated_frames = streamed_route_frames(repeated)
        self.assertEqual(frames, repeated_frames)
        self.assertTrue(all(digest == frames[0][1] for _, digest in frames[4::4]))
        census = streamed_route_census(report, frames)
        self.assertEqual(census, streamed_route_census(repeated, repeated_frames))
        for first in range(1, len(census), 4):
            self.assertGreater(census[first][2], census[0][2])
            self.assertGreater(census[first][2], census[first + 1][2])
        teardown = report["afterTeardown"]["memory"]
        self.assertGreater(teardown["processPhysicalFootprintBytes"], 0)
        self.assertGreaterEqual(teardown["metalAllocatedBytes"], 0)
        absent = deepcopy(report)
        del absent["phases"][2]["routeFrameId"]
        with self.assertRaisesRegex(ValueError, "missing or misordered route frame identity"):
            streamed_route_frames(absent)
        misordered = deepcopy(report)
        middle, goal = misordered["phases"][2:4]
        middle["routeFrameId"], goal["routeFrameId"] = goal["routeFrameId"], middle["routeFrameId"]
        with self.assertRaisesRegex(ValueError, "missing or misordered route frame identity"):
            streamed_route_frames(misordered)
        stale = deepcopy(report)
        # Same count and charge, but claiming the starting mesh never left the table at goal.
        stale["phases"][3]["installedMeshHandles"] = [1, 3]
        with self.assertRaisesRegex(ValueError, "incorrect installed mesh handles for route-180"):
            streamed_route_census(stale, frames)
        misbound = deepcopy(report)
        misbound["afterTeardown"]["afterRouteFrameId"] = frames[-2][0]
        with self.assertRaisesRegex(ValueError, "teardown is missing or does not follow the final route frame"):
            streamed_route_census(misbound, frames)
        print(f"Streamed sector replay: device={report['device']} scope={report['evidenceScope']} "
              f"frames={len(frames)} first={frames[0][0]} last={frames[-1][0]} "
              f"readbackSHA256={frames[0][1]} repeatedRuns=2 rejectedMissingAndMisorderedIdentities=true")
        print(f"Streamed sector resource census: start={census[0]} middle={census[1]} goal={census[2]} "
              f"afterTeardown={report['afterTeardown']['afterRouteFrameId']} "
              f"metalAllocatedBytes={teardown['metalAllocatedBytes']} "
              f"processPhysicalFootprintBytes={teardown['processPhysicalFootprintBytes']} "
              "rejectedStaleHandleAndMisboundTeardown=true")

    def test_streamed_sector_rejects_invalid_goal_pack_before_metal(self):
        with tempfile.TemporaryDirectory() as directory:
            pack = Path(directory) / "invalid.mesh"
            pack.write_bytes(b"not a mesh")
            result = subprocess.run([str(DEMO), "--streamed-sector-route-report", "--goal-pack", str(pack)],
                                    capture_output=True, text=True, timeout=5)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Invalid goal sector pack", result.stderr)

    def test_two_cell_storefront_rejects_invalid_pack_before_metal(self):
        with tempfile.TemporaryDirectory() as directory:
            pack = Path(directory) / "invalid.mesh"
            pack.write_bytes(b"not a mesh")
            result = subprocess.run([str(DEMO), "--streamed-sector-route-report", "--two-cell-storefront", str(pack)],
                                    capture_output=True, text=True, timeout=5)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Invalid goal sector pack", result.stderr)

    @unittest.skipUnless(WITH_METAL, "requires a physical Metal device and sibling aegis-benchmark")
    def test_two_cell_storefront_is_visible_and_resets(self):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "storefront.gltf"
            pack = Path(directory) / "storefront.mesh"
            subprocess.run([sys.executable, str(Path(__file__).with_name("generate-storefront-fixture.py")), str(source)],
                           check=True, timeout=10)
            subprocess.run([str(DEMO.with_name("aegis-benchmark")), "--compile-static-gltf", str(source),
                            str(pack), "--binary"], check=True, capture_output=True, timeout=20)
            result = subprocess.run([str(DEMO), "--streamed-sector-route-report", "--two-cell-storefront", str(pack)],
                                    check=True, capture_output=True, text=True, timeout=60)
        report = json.loads(result.stdout)
        self.assertEqual(report["cycles"], 8)
        self.assertTrue(report["resetRestoresPixels"])
        self.assertGreater(report["firstCellChangedPixels"], 100)
        self.assertGreater(report["goalPackChangedPixels"], 100)
        self.assertNotEqual(report["firstCellSHA"], report["firstCellControlSHA"])
        self.assertNotEqual(report["goalCellSHA"], report["goalCellControlSHA"])
        self.assertLessEqual(report["peakLogicalMeshBytes"], report["budgetBytes"])

    @unittest.skipUnless(WITH_METAL or os.environ.get("GITHUB_ACTIONS") == "true",
                         "requires offscreen Metal and sibling aegis-benchmark")
    def test_streamed_sector_loads_and_evicts_compiled_storefront(self):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "storefront.gltf"
            pack = Path(directory) / "storefront.mesh"
            generator = Path(__file__).with_name("generate-storefront-fixture.py")
            subprocess.run([sys.executable, str(generator), str(source)], check=True, timeout=10)
            benchmark = DEMO.with_name("aegis-benchmark")
            subprocess.run([str(benchmark), "--compile-static-gltf", str(source), str(pack), "--binary"],
                           check=True, capture_output=True, timeout=10)
            result = subprocess.run([str(DEMO), "--streamed-sector-route-report", "--goal-pack", str(pack)],
                                    capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(result.stdout)
        self.assertGreater(report["goalPackChangedPixels"], 100)
        self.assertEqual(report["cycles"], 8)
        self.assertTrue(report["resetRestoresPixels"])
        self.assertLessEqual(report["peakLogicalMeshBytes"], report["budgetBytes"])
        phases = report["phases"]
        cycle_names = ["middle", "goal", "return", "pendingRetirement", "reset"]
        self.assertEqual([phase["name"] for phase in phases],
                         ["beforeRenderer", "start"] + cycle_names * report["cycles"])
        start = phases[1]
        for offset in range(2, len(phases), len(cycle_names)):
            middle, goal, returning, pending, reset = phases[offset:offset + len(cycle_names)]
            for phase in [middle, goal, returning, pending]:
                self.assertGreater(phase["logicalMeshBytes"], 128 * 1024)
                self.assertGreater(phase["memory"]["processPhysicalFootprintBytes"], 0)
            self.assertEqual(pending["installedMeshes"], 2)
            self.assertEqual(pending["logicalMeshBytes"], returning["logicalMeshBytes"])
            self.assertNotIn("gpuCommandMS", pending)
            self.assertEqual(reset["logicalMeshBytes"], start["logicalMeshBytes"])
        # One initial neighbor, then one load/evict pair per crossing in both directions.
        # Replaying a held view must not upload its mesh again.
        cpu = report["updateCPU"]
        self.assertEqual(cpu["withUpload"]["samples"], 1 + 2 * report["cycles"])
        self.assertEqual(cpu["withEviction"]["samples"], 2 * report["cycles"])
        print("Mapped goal replay passed " + json.dumps({
            key: report[key] for key in (
                "device", "cycles", "width", "height", "peakLogicalMeshBytes", "budgetBytes",
                "updateCPU", "loadSettlementWall", "goalPackChangedPixels"
            )
        }, sort_keys=True))

    @unittest.skipUnless(WITH_METAL, "requires a physical Metal device")
    def test_exposure_transition_matches_steady_views_and_bounds_each_step(self):
        result = subprocess.run([str(DEMO), "--exposure-transition-check"], check=True,
                                capture_output=True, text=True, timeout=10)
        report = json.loads(result.stdout)
        self.assertEqual((report["schemaVersion"], report["width"], report["height"]), (1, 128, 128))
        self.assertEqual(report["timedPairs"], 440)
        self.assertTrue(report["resetRestoresPixels"])
        self.assertLessEqual(report["maximumBrightenStopsPerStep"], 2 / 30 + 0.001)
        self.assertLessEqual(report["maximumDarkenStopsPerStep"], 4 / 30 + 0.001)
        phases = report["checkpoints"]
        self.assertEqual([phase["phase"] for phase in phases], ["dark", "outbound", "bright", "inbound", "return"])
        dark, _, bright, _, returned = phases
        fixed_gap = bright["fixedCenterSRGB"] - dark["fixedCenterSRGB"]
        meter_gap = abs(bright["automaticCenterSRGB"] - dark["automaticCenterSRGB"])
        self.assertGreater(fixed_gap, 50)
        self.assertLess(meter_gap, fixed_gap * 0.5)
        self.assertLessEqual(abs(returned["automaticCenterSRGB"] - dark["automaticCenterSRGB"]), 2)

    @unittest.skipUnless(WITH_METAL, "requires a physical Metal device")
    def test_native_temporal_reference_resize_and_reset(self):
        result = subprocess.run([str(DEMO), "--temporal-lab-check"], check=True,
                                capture_output=True, text=True, timeout=10)
        report = json.loads(result.stdout)
        self.assertEqual(report["initialContributed"], 0)
        self.assertGreater(report["pairedContributed"], 100)
        self.assertTrue(report["resetExact"])
        self.assertTrue(report["abandonedExact"])
        self.assertEqual(report["resizeInitialContributed"], 0)
        self.assertGreater(report["resizePairedContributed"], 100)
        self.assertTrue(report["resizeWaitedForPending"])

    @unittest.skipUnless(WITH_METAL, "requires a physical Metal device")
    def test_native_temporal_report_matches_workloads(self):
        result = subprocess.run([str(DEMO), "--temporal-lab-report"], check=True,
                                capture_output=True, text=True, timeout=20)
        report = json.loads(result.stdout)
        self.assertEqual((report["schemaVersion"], report["warmupPairs"], report["measuredPairs"]), (1, 12, 120))
        rows = report["resolutions"]
        self.assertEqual([(row["width"], row["height"]) for row in rows], [(1280, 720), (3840, 2160)])
        for row in rows:
            pixels = row["width"] * row["height"]
            self.assertEqual(row["outputPixels"], pixels)
            self.assertEqual(row["hdrOnlyLogicalBytes"], pixels * 8)
            self.assertEqual(row["temporalLogicalBytes"], pixels * 52)
            self.assertEqual(row["resetContributedPixels"], 0)
            self.assertGreater(row["contributedPixels"], 0)
            self.assertLessEqual(row["contributedPixels"], pixels)
            for mode in ("hdrOnly", "temporal"):
                for values in row[mode].values():
                    self.assertEqual(values["samples"], 120)
                    self.assertGreater(values["p50MS"], 0)
                    self.assertLessEqual(values["p50MS"], values["p95MS"])
                    self.assertLessEqual(values["p95MS"], values["p99MS"])
            for phase in ("memoryBefore", "memoryAfterHDRSetup", "memoryAfterWarmup",
                          "memoryAfterTiming", "memoryAfterTeardown"):
                self.assertGreaterEqual(row[phase]["metalAllocatedBytes"], 0)

    @unittest.skipUnless(WITH_METAL, "requires a physical Metal device")
    def test_native_temporal_residency_report_resets_every_resize(self):
        result = subprocess.run([str(DEMO), "--temporal-residency-report"], check=True,
                                capture_output=True, text=True, timeout=20)
        report = json.loads(result.stdout)
        self.assertEqual(report["schemaVersion"], 1)
        phases = report["phases"]
        self.assertEqual([phase["cycle"] for phase in phases], [0, 0, 1, 1, 2, 2, 3, 3])
        self.assertEqual([(phase["width"], phase["height"]) for phase in phases], [(1280, 720), (3840, 2160)] * 4)
        for phase in phases:
            self.assertFalse(phase["firstFrameUsedHistory"])
            self.assertTrue(phase["secondFrameUsedHistory"])
            self.assertEqual(phase["logicalTemporalBytes"], phase["width"] * phase["height"] * 52)
            self.assertGreaterEqual(phase["memory"]["metalAllocatedBytes"], 0)
        teardown = report["afterTeardown"]
        self.assertEqual([phase["requestedDelayMS"] for phase in teardown], [0, 100, 500, 1500])
        self.assertEqual([phase["elapsedMS"] for phase in teardown],
                         sorted(phase["elapsedMS"] for phase in teardown))

    def test_photo_argument_rejections(self):
        for flags in (["1", "nan", "0", "1"], ["1", "0", "0", "0"], ["0", "0", "0"],
                      ["577", "0", "0", "1"], ["1", "0", "0", "1", "--frames"],
                      ["1", "0", "0", "1", "--portrait"],
                      ["1", "0", "0", "1", "--study", "--portrait", "--fixed"],
                      ["1", "0", "0", "1", "--study", "--portrait", "--slow"]):
            rejected = subprocess.run([DEMO, "--rig-clip-check", "--locomotion", "--photo", *flags],
                                      capture_output=True, timeout=5)
            self.assertNotEqual(rejected.returncode, 0)
            self.assertEqual(rejected.stdout, b"")

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_frozen_photo(self):
        def capture(orbit, *flags):
            result = subprocess.run([DEMO, "--rig-clip-check", "--locomotion", "--course", "level",
                                     "--photo", "370", str(orbit), "0", "1", "--curb", "--study", *flags],
                                    capture_output=True, timeout=5)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertLessEqual(len(result.stdout), 2 * 1024 * 1024)
            self.assertEqual(result.stdout[:8], bytes.fromhex("89504e470d0a1a0a"))
            self.assertEqual(result.stdout[16:24], bytes.fromhex("0000028000000168"))
            return result.stdout

        reference = capture(0)
        self.assertNotEqual(reference, capture(20))
        self.assertEqual(reference, capture(0))
        portrait = capture(0, "--portrait")
        self.assertNotEqual(reference, portrait)
        self.assertNotEqual(portrait, capture(20, "--portrait"))
        self.assertEqual(portrait, capture(0, "--portrait"))

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_study_portrait_replays_after_light_and_expression_changes(self):
        def portrait(light, tick, yaw):
            command = [DEMO, "--rig-clip-check", "--locomotion", "--course", "level", "--lighting", light,
                       "--photo", str(tick), str(yaw), "0", "0.85", "--curb", "--study", "--portrait",
                       "--performance", "--phonemes", "--volume", "--diffusion"]
            run = subprocess.run(command, capture_output=True, timeout=15)
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertEqual(run.stdout[:8], bytes.fromhex("89504e470d0a1a0a"))
            self.assertEqual(struct.unpack(">II", run.stdout[16:24]), (640, 360))
            return sha256(run.stdout).digest()

        neutral = portrait("overcast", 80, 0)
        self.assertNotEqual(neutral, portrait("overcast", 84, 0))
        self.assertNotEqual(portrait("overcast", 334, 35), portrait("overcast", 334, -35))
        reach = {portrait(light, 370, 0) for light in ("overcast", "interior", "rain")}
        self.assertEqual(len(reach), 3)
        self.assertEqual(neutral, portrait("overcast", 80, 0))

    def test_rig_clip_scrub_switch_and_reset(self):
        result = subprocess.run([str(DEMO), "--rig-clip-check"], check=True,
                                capture_output=True, text=True, timeout=5)
        angles = json.loads(result.stdout)
        self.assertEqual(len(angles), 4)
        for actual, expected in zip(angles, [0, 0.65, -0.975, 0]):
            self.assertAlmostEqual(actual, expected, places=3)

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_rig_locomotion_at_matching_ticks_and_lighting(self):
        def replay(*flags):
            result = subprocess.run([str(DEMO), "--rig-clip-check", "--locomotion", *flags],
                                    capture_output=True, text=True, timeout=60)
            self.assertEqual(result.returncode, 0, result.stderr or result.stdout)
            data = json.loads(result.stdout)
            self.assertEqual(data["frames"], 961 if "--slow" in flags else 481)
            self.assertEqual(data["slow"], "--slow" in flags)
            self.assertEqual(data["curb"], "--curb" in flags)
            self.assertEqual(data["warm"], "--warm" in flags)
            self.assertEqual(data["stances"], 10)
            self.assertLessEqual(data["stanceDrift"], 0.002)
            self.assertLessEqual(data["plant"], 0.002)
            self.assertLessEqual(data["penetration"], 0.002)
            self.assertGreater(data["uncontrolled"], 0.02)
            self.assertGreaterEqual(data["samples"], 16)
            self.assertLessEqual(data["positionError"], 0.0001)
            self.assertLessEqual(data["basisError"], 0.002)
            self.assertEqual(data["heldTicks"], 46 if data["curb"] else 0)
            self.assertLessEqual(data["handError"], 0.003)
            self.assertRegex(data["poseSHA256"], r"^[a-f0-9]{64}$")
            self.assertEqual([s["tick"] for s in data["surfaces"]], [0, 110, 390])
            return data

        flat = replay()
        self.assertEqual(flat["poseSHA256"], replay("--slow")["poseSHA256"])
        curb = replay("--curb")
        self.assertNotEqual(flat["poseSHA256"], curb["poseSHA256"])
        self.assertEqual(curb["poseSHA256"], replay("--curb", "--slow")["poseSHA256"])
        warm = replay("--curb", "--warm")
        self.assertEqual(curb["poseSHA256"], warm["poseSHA256"])
        for a, b in zip(curb["surfaces"], warm["surfaces"]):
            self.assertGreaterEqual(min(a["pixels"], b["pixels"]), 1000)
            self.assertGreater(b["meanRGB"][0] - a["meanRGB"][0], 3)
            self.assertGreater(a["meanRGB"][2] - b["meanRGB"][2], 3)

    def test_walk_pack_with_body(self):
        base = [str(DEMO), "--rig-clip-check", "--locomotion"]
        def export():
            return subprocess.run([*base, "--export-walk", "--body"], check=True, capture_output=True, timeout=15).stdout
        data = export()
        self.assertEqual(data, export())
        pack = json.loads(data)
        self.assertEqual(pack["version"], 2)
        self.assertEqual(pack["body"]["source"], "authored")
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "body.rig.json"
            inspect = [str(DEMO), "--rig-pack-check", str(path)]
            replay = [*base, "--walk-pack", str(path), "--curb"]
            bad = deepcopy(pack)
            bad["body"]["segments"][0]["kilograms"] = -1
            path.write_text(json.dumps(bad))
            self.assertNotEqual(subprocess.run(inspect, capture_output=True, timeout=15).returncode, 0)
            path.write_bytes(data)
            report = json.loads(subprocess.run(inspect, check=True, capture_output=True, timeout=15).stdout)
            self.assertEqual(report["bodyKilograms"], 70)
            if WITH_METAL:
                bad = deepcopy(pack)
                bad["body"]["landmarks"][0]["localPoint"][1] += 0.02
                path.write_text(json.dumps(bad))
                self.assertIn(b"Incompatible walk body", subprocess.run(replay, capture_output=True, timeout=30).stderr)
                limited = deepcopy(pack)
                limited["body"]["jointLimits"] = [dict(jointID=0, localAxis=[0,1,0], twistRadians=[-3,3],
                    maximumSwingRadians=3, coupled=False, parentRatio=0, toleranceRadians=0)]
                path.write_text(json.dumps(limited))
                subprocess.run(inspect, check=True, capture_output=True, timeout=15)
                self.assertIn(b"Incompatible walk body", subprocess.run(replay, capture_output=True, timeout=30).stderr)
                path.write_bytes(data)
                self.assertIn(b"Incompatible walk body", subprocess.run([*replay, "--long-legs"],
                              capture_output=True, timeout=30).stderr)
                def run():
                    return json.loads(subprocess.run(replay, check=True, capture_output=True, timeout=60).stdout)
                original = run()
                self.assertEqual(original["packedBodyKilograms"], 70)
                self.assertEqual(original["heldTicks"], 46)
                pack["body"]["segments"][0]["localCenter"][1] += 0.01
                path.write_text(json.dumps(pack))
                shifted = run()
                self.assertEqual(original["poseSHA256"], shifted["poseSHA256"])
                self.assertGreater(shifted["massHeight"] - original["massHeight"], 0.001)

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_walk_pack_requires_approved_body_before_playback(self):
        base = [str(DEMO), "--rig-clip-check", "--locomotion"]
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "candidate.rig.json"
            for flags in ([], ["--long-legs"]):
                data = subprocess.run([*base, "--export-walk", "--body", *flags], check=True,
                                      capture_output=True, timeout=15).stdout
                replay = [*base, "--walk-pack", str(path), "--course", "stairs", "--volume", *flags]
                for reason in ("segmentSet", "mass", "center", "source"):
                    with self.subTest(reason=reason, flags=flags):
                        pack = json.loads(data)
                        body = pack["body"]
                        rows = body["segments"]
                        if reason == "segmentSet":
                            rows[0]["kilograms"] += rows.pop()["kilograms"]
                        elif reason == "mass":
                            rows[0]["kilograms"] += 2
                            rows[1]["kilograms"] -= 2
                        elif reason == "center":
                            # Each axis alone is below 10 mm, the vector is longer.
                            rows[0]["localCenter"][0] += 0.008
                            rows[0]["localCenter"][2] += 0.008
                        else:
                            body.update(source="measured", referenceID=1024)
                        path.write_text(json.dumps(pack))
                        subprocess.run([str(DEMO), "--rig-pack-check", str(path)],
                                       capture_output=True, check=True, timeout=15)
                        failed = subprocess.run(replay, capture_output=True, timeout=30)
                        self.assertGreater(failed.returncode, 0)
                        self.assertIn(f"Incompatible walk body ({reason}".encode(), failed.stderr)
                path.write_bytes(data)
                valid = json.loads(subprocess.run(replay, check=True, capture_output=True, timeout=90).stdout)
                self.assertEqual(valid["packedBodyKilograms"], 70)
                self.assertEqual(valid["heldTicks"], 46)
                self.assertEqual(valid["recoveredContacts"], 2)

    def test_walk_pack_export_and_import(self):
        base = [str(DEMO), "--rig-clip-check", "--locomotion"]
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "walk.rig.json"
            def export():
                return subprocess.run([*base, "--export-walk"], check=True, capture_output=True, timeout=15).stdout
            first = export()
            self.assertEqual(first, export())
            # The original single-axis shoulders keep the sign of the sine
            # in the two zero components. Multiplying by identity loses it.
            tracks = json.loads(first, parse_int=float)["clip"]["tracks"]
            for joint in (10, 13):
                for key in next(t for t in tracks if t["joint"] == joint)["keys"]:
                    x, y, z = key["local"][3:6]
                    for component in (y, z):
                        self.assertEqual(component, 0)
                        self.assertEqual(math.copysign(1, component), math.copysign(1, x))
            self.assertLessEqual(len(first), 2 * 1024 * 1024)
            path.write_bytes(first[:-1])
            inspect = [str(DEMO), "--rig-pack-check", str(path)]
            self.assertNotEqual(subprocess.run(inspect, capture_output=True, timeout=10).returncode, 0)
            stale = json.loads(first)
            stale["joints"][-1]["id"] += 100
            path.write_text(json.dumps(stale))
            replay = [*base, "--walk-pack", str(path), "--curb"]
            rejected = subprocess.run(replay, capture_output=True, timeout=10)
            self.assertNotEqual(rejected.returncode, 0)
            self.assertIn(b"Incompatible walk clip", rejected.stderr)
            altered = json.loads(first)
            altered["clip"]["tracks"][0]["keys"][-2]["local"][7] = 2
            path.write_text(json.dumps(altered))
            subprocess.run(inspect, check=True, capture_output=True, timeout=10)
            rejected = subprocess.run(replay, capture_output=True, timeout=10)
            self.assertIn(b"Incompatible walk clip", rejected.stderr)
            self.assertNotEqual(rejected.returncode, 0)
            path.write_bytes(first)
            found = json.loads(subprocess.run(inspect, check=True, capture_output=True, timeout=10).stdout)
            self.assertEqual((found["joints"], found["vertices"], found["keyframes"]), (16, 1377, 195))
            if WITH_METAL:
                actual = json.loads(subprocess.run(replay, check=True, capture_output=True, timeout=60).stdout)
                self.assertEqual(actual["stances"], 10)
                self.assertEqual(actual["heldTicks"], 46)

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_rig_rotating_grip_and_release(self):
        self.check_grip(cup=False)

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_rig_cup_pickup_and_interruption(self):
        self.check_grip(cup=True)

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_rig_thumb_opposition(self):
        for cup in (False, True):
            self.check_grip(cup=cup, opposed=True)

    def check_grip(self, cup, opposed=False):
        for size in ("small", "large"):
            command = [str(DEMO), "--rig-clip-check", "--locomotion", "--course", "level", "--grip", size]
            flags = ["--study", "--cup"] if cup else ["--study"]
            if opposed:
                flags.append("--opposition")
            hashes = set()
            for slow in (False, True):
                args = [*command, *flags] + (["--fixed", "--slow"] if slow else [])
                proc = subprocess.run(args, capture_output=True, text=True, timeout=90)
                self.assertEqual(proc.returncode, 0, proc.stderr or proc.stdout)
                report = json.loads(proc.stdout)
                hashes.add(report["poseSHA256"])
                grip = report["gripCheck"]
                self.assertEqual(grip["size"], size)
                self.assertEqual(grip["heldSamples"], 43 if slow else 22)
                self.assertGreaterEqual(grip["closingLead"], 0.2)
                self.assertGreaterEqual(grip["openingLead"], 0.2)
                self.assertGreaterEqual(grip["relaxedSpread"], 0.008)
                self.assertEqual(report["joints"], 26 if opposed else 24)
                self.assertEqual(report["paletteBytes"], 1664 if opposed else 1536)
                self.assertLessEqual(report["logicalSkinBytes"], 2 * 1024 * 1024)
                if opposed:
                    thumb = grip["opposition"]
                    self.assertTrue(thumb["rejectedUncoupledPose"])
                    self.assertEqual(thumb["contacts"], grip["heldSamples"])
                    self.assertLessEqual(thumb["padError"], 0.001)
                    self.assertGreaterEqual(thumb["releaseClearance"], 0.015)
                    self.assertGreaterEqual(thumb["closePixels"], 50)
                else:
                    self.assertNotIn("opposition", grip)
                if cup:
                    carried = grip["cup"]
                    self.assertEqual(carried["attachedTicks"], 21)
                    self.assertEqual(carried["detailChanges"], 2)
                    self.assertEqual(carried["recoveryCases"], 3)
                    self.assertLessEqual(carried["recoveryStep"], 0.09)
                    self.assertLessEqual(carried["recoveryRotation"], 0.3)
                    self.assertLessEqual(carried["maximumSlip"], 0.001)
                    self.assertLessEqual(carried["maximumStep"], 0.02)
                    self.assertAlmostEqual(carried["maximumLift"], 0.09, delta=0.001)
                    self.assertTrue(carried["seated"])
                    self.assertGreaterEqual(carried["visiblePixels"], 50)
                else:
                    self.assertNotIn("cup", grip)
                    self.assertAlmostEqual(grip["turnRadians"], math.pi / 9, places=6)
                for key in ("maximumPadError", "maximumPalmError", "maximumPenetration"):
                    self.assertLessEqual(grip[key], 0.001)
                self.assertLessEqual(grip["maximumTipStretch"], 0.0001)
                self.assertLessEqual(grip["maximumWristAngle"], 0.6)
                self.assertLessEqual(grip["solveP99MS"], 0.25)
                self.assertGreaterEqual(grip["gameplayPixels"], 3)
                self.assertGreaterEqual(grip["closePixels"], 500)
                self.assertTrue(grip["released"])
                self.assertGreater(report["releasedDistance"], 0.1)
            self.assertEqual(len(hashes), 1)
            shot = subprocess.run([*command, "--photo", "394", "0", "0", "1", *flags],
                                  capture_output=True, timeout=30, check=True)
            self.assertTrue(shot.stdout.startswith(b"\x89PNG\r\n\x1a\n"))

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_rig_course_contacts_and_fixed_camera(self):
        for course in ("level", "ramp", "stairs"):
            with self.subTest(course=course):
                command = [str(DEMO), "--rig-clip-check", "--locomotion", "--course", course]
                if course == "level":
                    command.append("--curb")
                def play(*args):
                    proc = subprocess.run([*command, *args], capture_output=True, text=True, timeout=90)
                    self.assertEqual(proc.returncode, 0, proc.stderr or proc.stdout)
                    data = json.loads(proc.stdout)
                    self.assertEqual(data["course"], course)
                    self.assertEqual(data["stances"], 12)
                    self.assertEqual(data["keys"], 1170)
                    self.assertGreaterEqual(data["taggedPoseSteps"], 3)
                    self.assertLess(data["taggedPoseSteps"], data["frames"])
                    self.assertLessEqual(data["stanceDrift"], 0.002)
                    self.assertLessEqual(data["penetration"], 0.002)
                    self.assertLessEqual(data["footTiltError"], 0.001)
                    self.assertLessEqual(data["strideError"], 0.001)
                    self.assertLessEqual(data["handError"], 0.003)
                    self.assertLessEqual(data["handAngle"], 0.001)
                    self.assertGreater(data["releasedDistance"], 0.1)
                    self.assertEqual(data["heldTicks"], 46)
                    self.assertEqual(data["recoveredContacts"], 2 if course == "stairs" else 1)
                    self.assertEqual(data["frames"], 1153 if "--slow" in args else 577)
                    self.assertEqual(data["cameraStep"] == 0, "--fixed" in args)
                    return data["poseSHA256"]
                normal = play()
                self.assertEqual(normal, play("--fixed"))
                self.assertEqual(normal, play("--slow"))
                self.assertEqual(normal, play("--slow", "--fixed"))

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_rig_rigid_volume_has_independent_reference_and_identical_pose(self):
        command = [str(DEMO), "--rig-clip-check", "--locomotion", "--course", "stairs"]
        def play(*flags):
            proc = subprocess.run([*command, *flags], capture_output=True, text=True, timeout=90)
            self.assertEqual(proc.returncode, 0, proc.stderr or proc.stdout)
            return json.loads(proc.stdout)
        linear, rigid = play(), play("--volume")
        self.assertFalse(linear["volume"])
        self.assertTrue(rigid["volume"])
        self.assertEqual(rigid["poseSHA256"], linear["poseSHA256"])
        self.assertEqual(rigid["logicalSkinBytes"], linear["logicalSkinBytes"])
        self.assertNotEqual(rigid["surfaces"], linear["surfaces"])
        self.assertLessEqual(rigid["positionError"], 0.0001)

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_rig_weight_shift_refits_contacts_without_changing_root(self):
        def take(*flags, course="stairs"):
            command = [str(DEMO), "--rig-clip-check", "--locomotion", "--course", course, "--volume", *flags]
            proc = subprocess.run(command, capture_output=True, text=True, timeout=90)
            self.assertEqual(proc.returncode, 0, proc.stderr or proc.stdout)
            return json.loads(proc.stdout)
        for build in ([], ["--long-legs"]):
            poses = []
            for playback in ([], ["--slow", "--fixed"]):
                control = take(*build, *playback)
                shifted = take(*build, *playback, "--weight-shift")
                self.assertEqual(control["maximumPelvisShift"], 0)
                self.assertTrue(0 < shifted["maximumPelvisShift"] <= 0.045001)
                self.assertEqual(shifted["rejectedWeightShifts"], 0)
                self.assertNotEqual(shifted["poseSHA256"], control["poseSHA256"])
                for key in ("rootSHA256", "singleSupportFrames", "doubleSupportFrames", "stances",
                            "heldTicks", "recoveredContacts", "logicalSkinBytes"):
                    self.assertEqual(shifted[key], control[key])
                self.assertLessEqual(shifted["meanSingleSupportExcursion"],
                                     0.9 * control["meanSingleSupportExcursion"])
                self.assertGreaterEqual(shifted["minimumSupportMargin"], control["minimumSupportMargin"])
                self.assertLessEqual(shifted["stanceDrift"], 0.002)
                self.assertLessEqual(shifted["handError"], 0.003)
                poses.append(shifted["poseSHA256"])
                shared = take(*build, *playback, "--weight-shift", "--double-support")
                stride = 2 if playback else 1
                self.assertEqual(shared["singleSupportFrames"], 10 * (26 * stride - 1))
                self.assertEqual(shared["doubleSupportFrames"], shifted["doubleSupportFrames"] + 60 * stride)
                self.assertEqual(shared["rejectedWeightShifts"], 0)
                for key in ("rootSHA256", "stances", "frames", "heldTicks", "recoveredContacts", "logicalSkinBytes"):
                    self.assertEqual(shared[key], shifted[key])
                self.assertLessEqual(shared["meanSupportExcursion"], 0.9 * shifted["meanSupportExcursion"])
                self.assertGreaterEqual(shared["minimumSupportMargin"], 0.9 * shifted["minimumSupportMargin"])
                self.assertLessEqual(shared["stanceDrift"], 0.002)
                self.assertLessEqual(shared["handError"], 0.003)
                moving = [take["movingSupport"] for take in (control, shifted, shared)]
                for assisted in moving[1:]:
                    self.assertGreaterEqual(assisted["minimumMargin"], moving[0]["minimumMargin"])
                    self.assertLessEqual(assisted["meanExcursion"], moving[0]["meanExcursion"])
                # Shortened walking swings must improve both moving measures
                # without trading the mean for an unbounded number of misses.
                self.assertLessEqual(moving[2]["meanExcursion"], 0.77 * moving[0]["meanExcursion"])
                self.assertGreaterEqual(moving[2]["minimumMargin"], 0.94 * moving[0]["minimumMargin"])
                self.assertLessEqual(moving[2]["outsideTicks"], 205)
                for report in moving:
                    self.assertEqual(report["ticks"], 576)
                    self.assertTrue(1 <= report["minimumTick"] <= report["ticks"])
                    self.assertTrue(0 <= report["projectedInsideOnlyTicks"] <= report["outsideTicks"] <= 576)
                    self.assertTrue(0 < report["meanExcursion"] <= -report["minimumMargin"])
                # A crossing is not required in every take. The assisted
                # fixtures exercise the difference from the static query.
                self.assertGreater(shifted["movingSupport"]["projectedInsideOnlyTicks"], 0)
                self.assertGreater(shared["movingSupport"]["projectedInsideOnlyTicks"], 0)
                if not playback:
                    shared_pose = shared["poseSHA256"]
                    normal_moving = moving
                else:
                    self.assertEqual(shared_pose, shared["poseSHA256"])
                    self.assertEqual(moving, normal_moving)
            self.assertEqual(*poses)
        # The longer rig can regress on level turns even when stairs pass.
        level = take("--long-legs", course="level")["movingSupport"]
        assisted = take("--long-legs", "--weight-shift", course="level")["movingSupport"]
        self.assertLessEqual(assisted["meanExcursion"], level["meanExcursion"])
        self.assertGreaterEqual(assisted["minimumMargin"], level["minimumMargin"])

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_rig_double_support_keeps_downhill_sole_planted(self):
        command = [str(DEMO), "--rig-clip-check", "--locomotion", "--course", "ramp",
                   "--volume", "--weight-shift", "--double-support"]
        for flags in ([], ["--slow", "--fixed"]):
            proc = subprocess.run([*command, *flags], capture_output=True, text=True, timeout=90)
            self.assertEqual(proc.returncode, 0, proc.stderr or proc.stdout)
            take = json.loads(proc.stdout)
            self.assertLessEqual(take["landmarkError"], 0.00001)
            self.assertLessEqual(take["stanceDrift"], 0.002)
            self.assertEqual(take["rejectedWeightShifts"], 0)

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_rig_retarget_preserves_root_and_contacts(self):
        command = [str(DEMO), "--rig-clip-check", "--locomotion", "--course", "stairs", "--volume"]
        def play(*flags):
            proc = subprocess.run([*command, *flags], capture_output=True, text=True, timeout=90)
            self.assertEqual(proc.returncode, 0, proc.stderr or proc.stdout)
            return json.loads(proc.stdout)
        base, tall = play(), play("--long-legs")
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "walk.json"
            packed = subprocess.run([*command[:3], "--export-walk"], capture_output=True, timeout=10, check=True)
            imported = [*command[:3], "--walk-pack", str(path), *command[3:], "--long-legs"]
            path.write_bytes(packed.stdout[:-16])
            bad = subprocess.run(imported, capture_output=True, timeout=10)
            self.assertGreater(bad.returncode, 0)
            path.write_bytes(packed.stdout)
            fitted = json.loads(subprocess.run(imported, capture_output=True, timeout=90, check=True).stdout)
            for key in ("poseSHA256", "rootSHA256", "stances", "heldTicks"):
                self.assertEqual(fitted[key], tall[key])
            self.assertGreaterEqual(fitted["setupMS"], fitted["transferMS"])
            export = [*command[:3], "--export-walk", "--body", "--long-legs"]
            def cook():
                return subprocess.run(export, check=True, capture_output=True, timeout=15).stdout
            data = cook()
            self.assertEqual(data, cook())
            target = json.loads(data)
            self.assertNotEqual(target["mesh"], json.loads(packed.stdout)["mesh"])
            thigh = next(s for s in target["body"]["segments"] if s["jointID"] == 4)
            self.assertAlmostEqual(thigh["localCenter"][1], -0.4725 / 2, places=6)
            path.write_bytes(data)
            wrong = subprocess.run(imported[:-1], capture_output=True, timeout=30)
            self.assertGreater(wrong.returncode, 0)
            self.assertIn(b"Incompatible walk body", wrong.stderr)
            standard = json.loads(packed.stdout)
            for field, error in (("mesh", b"Incompatible diagnostic binding"), ("clip", b"Incompatible walk clip")):
                path.write_text(json.dumps({**target, field: standard[field]}))
                subprocess.run([str(DEMO), "--rig-pack-check", str(path)], capture_output=True,
                               check=True, timeout=15)
                wrong = subprocess.run(imported, capture_output=True, timeout=30)
                self.assertGreater(wrong.returncode, 0)
                self.assertIn(error, wrong.stderr)
            path.write_bytes(data)
            def replay(*flags):
                return json.loads(subprocess.run([*imported, *flags], capture_output=True,
                                                 check=True, timeout=90).stdout)
            cooked, slowed = replay(), replay("--slow", "--fixed")
            for take in (cooked, slowed):
                self.assertEqual(take["packedBodyKilograms"], 70)
                for key in ("poseSHA256", "rootSHA256", "stances", "heldTicks", "massHeight",
                            "recoveredContacts", "logicalSkinBytes", "tableBytes", "paletteBytes"):
                    self.assertEqual(take[key], tall[key])
                self.assertLessEqual(take["boneLengthError"], 0.0001)
                self.assertLessEqual(take["stanceDrift"], 0.002)
                self.assertLessEqual(take["handError"], 0.003)
        self.assertEqual(base["rootSHA256"], tall["rootSHA256"])
        self.assertNotEqual(base["poseSHA256"], tall["poseSHA256"])
        self.assertAlmostEqual(tall["legSegment"], 1.05 * base["legSegment"], places=5)
        self.assertLessEqual(tall["boneLengthError"], 0.0001)
        self.assertLessEqual(tall["stanceDrift"], 0.002)
        self.assertLessEqual(tall["handError"], 0.003)
        slow = play("--long-legs", "--slow", "--fixed")
        self.assertEqual(tall["poseSHA256"], slow["poseSHA256"])
        self.assertGreater(tall["massHeight"], base["massHeight"])
        self.assertEqual(tall["massHeight"], slow["massHeight"])
        for take in (base, tall, fitted, slow, cooked, slowed):
            # Ten swing intervals, each 32 ticks with planted endpoints.
            stride = 2 if take is slow or take is slowed else 1
            self.assertEqual(take["singleSupportFrames"], 10 * (32 * stride - 1))
            self.assertEqual(take["doubleSupportFrames"], take["frames"] - take["singleSupportFrames"])
            self.assertLess(take["minimumSupportMargin"], 0)
            self.assertGreater(take["maximumSupportMargin"], 0)
            self.assertTrue(0 < take["outsideSupportFrames"] < take["frames"])
            self.assertLessEqual(take["supportP99MS"], 0.25)
            self.assertLessEqual(take["landmarkError"], 0.00001)
            self.assertLessEqual(take["bindingP99MS"], 0.25)
            self.assertGreater(take["supportOffset"], 0)
            self.assertGreater(take["massStep"], 0)
            self.assertLessEqual(take["massStep"], 0.09)

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_rig_contact_reaction_is_once_per_playback(self):
        command = [str(DEMO), "--rig-clip-check", "--locomotion", "--course", "stairs", "--volume"]
        def play(*flags):
            proc = subprocess.run([*command, *flags], capture_output=True, text=True, timeout=90)
            self.assertEqual(proc.returncode, 0, proc.stderr or proc.stdout)
            return json.loads(proc.stdout)
        base, contact, slow = play(), play("--reaction"), play("--reaction", "--fixed", "--slow")
        self.assertEqual(base["eventTicks"], [])
        self.assertNotEqual(base["poseSHA256"], contact["poseSHA256"])
        self.assertEqual(base["rootSHA256"], contact["rootSHA256"])
        self.assertEqual(contact["poseSHA256"], slow["poseSHA256"])
        self.assertEqual(contact["eventTicks"], slow["eventTicks"])
        self.assertEqual(contact["eventTicks"],
                         [62,94,126,158,190,222,278,310,370,416,contact["contactTick"],512,544])
        shared = play("--reaction", "--weight-shift", "--double-support")
        half = play("--reaction", "--weight-shift", "--double-support", "--slow", "--fixed")
        for take in (shared, half):
            self.assertEqual(take["eventTicks"],
                             [59,91,123,155,187,219,275,307,370,416,contact["contactTick"],509,541])
            self.assertEqual(take["eventIDs"], contact["eventIDs"])
            self.assertEqual(take["recoveryTicks"], contact["recoveryTicks"])
            self.assertEqual(take["rootSHA256"], contact["rootSHA256"])
        self.assertEqual(shared["poseSHA256"], half["poseSHA256"])
        self.assertEqual(contact["recoveryTicks"], [93, 94, 95, 370, 371, 466, 467])
        self.assertEqual(contact["recoveryTicks"], slow["recoveryTicks"])
        self.assertEqual(contact["eventIDs"], [1,2,1,2,1,2,1,2,3,4,5,1,2])
        self.assertEqual(contact["eventTicks"][10], contact["contactTick"])
        self.assertGreater(contact["contactSpeed"], 0)
        self.assertGreaterEqual(contact["peakReaction"], 0.08)
        self.assertLessEqual(contact["residualReaction"], 0.001)

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_rig_surface_study_uses_bounded_original_geometry(self):
        command = [str(DEMO), "--rig-clip-check", "--locomotion", "--course", "level", "--curb", "--volume"]
        def play(*flags):
            proc = subprocess.run([*command, *flags], capture_output=True, text=True, timeout=90)
            self.assertEqual(proc.returncode, 0, proc.stderr or proc.stdout)
            return json.loads(proc.stdout)
        base = play()
        detail = play("--study")
        close = play("--study", "--portrait", "--slow")
        self.assertTrue(close["portrait"])
        self.assertEqual(detail["poseSHA256"], close["poseSHA256"])
        self.assertEqual(base["rootSHA256"], detail["rootSHA256"])
        self.assertGreater(detail["vertices"], base["vertices"])
        for report in (base, detail, close):
            self.assertEqual(report["residentSkinBytes"], 2 * report["logicalSkinBytes"])
            self.assertEqual(report["peakSkinBytes"], report["residentSkinBytes"] + 88 * report["vertices"])
        self.assertEqual(detail["materialCount"], 13)
        self.assertEqual(detail["vertices"], 2637)
        self.assertLessEqual(detail["tableBytes"], 1 << 20)
        self.assertLessEqual(detail["indices"], 12288)
        self.assertLessEqual(detail["submeshCount"], 64)
        self.assertNotEqual(detail["surfaces"], base["surfaces"])
        for reading in close["surfaces"]:
            self.assertGreater(reading["pixels"], 1000)

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_rig_diffusion_keeps_face_motion_and_changes_direct_response(self):
        def play(*flags):
            command = [str(DEMO), "--rig-clip-check", "--locomotion", "--course", "level", *flags,
                       "--study", "--portrait", "--performance", "--phonemes", "--volume", "--curb"]
            proc = subprocess.run(command, capture_output=True, text=True, timeout=90)
            self.assertEqual(proc.returncode, 0, proc.stderr or proc.stdout)
            return json.loads(proc.stdout)
        for light in ([], ["--lighting", "overcast"]):
            with self.subTest(light=light):
                reference = play(*light)
                spread = play(*light, "--diffusion")
                slow = play(*light, "--diffusion", "--slow")
                self.assertEqual(reference["diffusionBytes"], 0)
                self.assertEqual(spread["diffusionBytes"], 129 * 16)
                for key in ("poseSHA256", "expressionSHA256", "rootSHA256", "bodySHA256", "visibleIrisPixels",
                            "turnedIrisPixels"):
                    self.assertEqual(reference[key], spread[key])
                    self.assertEqual(spread[key], slow[key])
                self.assertNotEqual(reference["surfaces"], spread["surfaces"])
                self.assertEqual(spread["surfaces"], slow["surfaces"])

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_rig_visual_speech_preserves_expression_and_body(self):
        command = [str(DEMO), "--rig-clip-check", "--locomotion", "--course", "level",
                   "--curb", "--reaction", "--study", "--portrait", "--volume"]
        def play(*flags):
            proc = subprocess.run([*command, *flags], capture_output=True, text=True, timeout=90)
            self.assertEqual(proc.returncode, 0, proc.stderr or proc.stdout)
            return json.loads(proc.stdout)
        plain, silent = play(), play("--performance")
        layered = play("--performance", "--phonemes")
        slow = play("--performance", "--phonemes", "--slow")
        self.assertEqual(plain["bodySHA256"], layered["bodySHA256"])
        self.assertEqual(silent["expressionSHA256"], layered["expressionSHA256"])
        self.assertNotEqual(silent["poseSHA256"], layered["poseSHA256"])
        self.assertEqual(slow["poseSHA256"], layered["poseSHA256"])
        self.assertEqual(silent["jawDrop"], 0)
        self.assertEqual(layered["jawPeakTick"], 334)
        self.assertAlmostEqual(layered["jawDrop"], 0.008)
        self.assertEqual(layered["blinks"], 2)
        self.assertGreaterEqual(layered["visibleIrisPixels"][0], 20)
        self.assertEqual(layered["visibleIrisPixels"][1:], [0, 0])
        self.assertEqual(plain["turnedIrisPixels"], [])
        self.assertEqual(layered["turnedIrisPixels"], slow["turnedIrisPixels"])
        self.assertEqual([view["yawDegrees"] for view in layered["turnedIrisPixels"]], [-35, 45])
        for view in layered["turnedIrisPixels"]:
            self.assertGreaterEqual(view["pixels"][0], 20)
            self.assertEqual(view["pixels"][1:], [0, 0])
        self.assertLessEqual(layered["facialStep"], 0.006)
        self.assertLessEqual(layered["paletteBytes"], 1536)
        tall = play("--long-legs")
        talk = play("--long-legs", "--performance", "--phonemes")
        half = play("--long-legs", "--performance", "--phonemes", "--slow")
        self.assertEqual(tall["bodySHA256"], talk["bodySHA256"])
        self.assertEqual(talk["poseSHA256"], half["poseSHA256"])
        self.assertEqual(talk["jawPeakTick"], layered["jawPeakTick"])
        self.assertEqual(talk["visibleIrisPixels"][1:], [0, 0])
        self.assertEqual(talk["turnedIrisPixels"], half["turnedIrisPixels"])

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_rig_secondary_cadence_preserves_assisted_contacts(self):
        command = [str(DEMO), "--rig-clip-check", "--locomotion", "--course", "stairs",
                   "--study", "--performance", "--phonemes", "--volume", "--weight-shift",
                   "--double-support", "--secondary"]
        for build in ([], ["--long-legs"]):
            def play(*flags):
                proc = subprocess.run([*command, *build, *flags], capture_output=True, text=True, timeout=90)
                self.assertEqual(proc.returncode, 0, proc.stderr or proc.stdout)
                return json.loads(proc.stdout)
            near = play()
            fixed = play("--fixed")
            slow = play("--fixed", "--slow")
            self.assertEqual((near["secondaryChanges"], near["secondaryUpdates"]), (0, 576))
            self.assertEqual(fixed["poseSHA256"], slow["poseSHA256"])
            self.assertNotEqual(near["poseSHA256"], fixed["poseSHA256"])
            for run in (fixed, slow):
                self.assertEqual((run["secondaryChanges"], run["reducedTicks"], run["secondaryUpdates"]),
                                 (2, 145, 504))
                for key in ("rootSHA256", "bodySHA256", "expressionSHA256", "movingSupport",
                            "heldTicks", "recoveredContacts", "logicalSkinBytes"):
                    self.assertEqual(run[key], near[key], key)
                self.assertEqual(run["rejectedWeightShifts"], 0)
                self.assertLessEqual(run["stanceDrift"], 0.002)
                self.assertLessEqual(run["handError"], 0.003)
                self.assertLessEqual(run["secondaryStep"], 0.003)

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_rig_strands_layers_and_shading(self):
        report = subprocess.check_output([str(DEMO), "--rig-clip-check", "--surfaces"],
                                         timeout=90, text=True)
        self.assertIn("strand spacing", report)
        self.assertIn("penetration", report)
        self.assertIn("changed pixels", report)

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_two_simulated_actors_change_workwear_during_submission(self):
        route = [str(DEMO), "--rig-clip-check", "--surfaces", "--wardrobe"]
        report = json.loads(subprocess.check_output(route, text=True, timeout=90))
        self.assertEqual(report["ticks"], [144, 168])
        self.assertTrue(report["rejected"] and report["swappedWhilePending"])
        self.assertEqual((report["peerChanges"], report["oldFrameChanges"], report["drainedBytes"]), (0, 0, 0))
        self.assertGreater(report["changedPixels"], 500)
        self.assertGreater(report["peerPosePixels"], 500)
        self.assertGreater(min(report["movingPixels"]), 500)
        self.assertGreater(report["overlappingSkinBytes"], 0)
        self.assertGreater(report["peakSkinBytes"], report["overlappingSkinBytes"])
        self.assertLessEqual(report["peakSkinBytes"], 4 * 1024 * 1024)

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_moving_strands_and_layers_preserve_the_actor(self):
        route = [str(DEMO), "--rig-clip-check", "--locomotion", "--course", "stairs",
                 "--long-legs", "--reaction", "--study", "--performance", "--phonemes", "--volume",
                 "--secondary"]

        def play(*flags):
            proc = subprocess.run([*route, *flags], capture_output=True, text=True, timeout=90)
            self.assertEqual(proc.returncode, 0, proc.stderr or proc.stdout)
            return json.loads(proc.stdout)

        original = play("--fixed")
        fixed = play("--fixed", "--surfaces")
        half = play("--fixed", "--surfaces", "--slow")
        close = play("--portrait", "--surfaces")
        self.assertNotIn("movingSurfaces", original)
        self.assertEqual(original["joints"], 24)
        self.assertEqual(fixed["poseSHA256"], half["poseSHA256"])
        self.assertEqual(fixed["movingSurfaces"]["reducedTicks"], 145)
        self.assertEqual(close["movingSurfaces"]["fullTicks"], 576)
        self.assertEqual(close["visibleIrisPixels"][1:], [0, 0])
        for take in (fixed, half, close):
            for key in ("bodySHA256", "rootSHA256", "expressionSHA256", "eventTicks",
                        "eventIDs", "movingSupport", "recoveredContacts", "recoveryTicks"):
                self.assertEqual(take[key], original[key], key)
            self.assertEqual((take["joints"], take["paletteBytes"]), (120, 7680))
            self.assertLessEqual(take["logicalSkinBytes"], 2 * 1024 * 1024)
            detail = take["movingSurfaces"]
            self.assertEqual((detail["guideCount"], detail["ribbonCount"]), (10, 20))
            self.assertGreater(detail["sweepCorrection"], 0.000001)
            self.assertEqual(len(detail["ribbonTipTravel"]), detail["ribbonCount"])
            self.assertGreater(min(detail["ribbonTipTravel"]), 0.00025)
            self.assertLessEqual(take["indices"], 12288)
            self.assertLessEqual(take["vertices"], 4096)
            self.assertTrue(detail["recovered"])
            for key in ("strandPixels", "panelPixels", "shadingPixels"):
                self.assertGreaterEqual(detail[key], 10)
            self.assertLessEqual(detail["pinError"], 0.00001)
            self.assertLessEqual(detail["gpuError"], 0.0001)
            self.assertGreater(detail["strandSpread"], 0.00025)
            self.assertGreater(take["hemFlex"], 0.002)
            self.assertGreaterEqual(detail["layerGap"], 0.001)
            self.assertGreater(detail["pairOverlap"], 0.000001)
            self.assertGreater(detail["browOverlap"], 0.000001)
            self.assertGreater(detail["jacketOverlap"], 0.000001)
            self.assertEqual(detail["proxyOverlap"], max(
                detail["browOverlap"], detail["jacketOverlap"], detail["limbOverlap"]))
            self.assertGreater(detail["limbStep"], 0.001)
            self.assertLessEqual(detail["limbFrameError"], 0.00001)
            self.assertGreater(detail["palmOverlap"], 0.00005)
            self.assertGreater(detail["palmDeflection"], 0.0001)
            self.assertGreaterEqual(detail["palmSamples"], 8)
            self.assertGreaterEqual(detail["palmClearance"], 0)
            self.assertLessEqual(detail["palmClearance"], 0.015)
            self.assertLessEqual(detail["edgeError"], 0.0007)
            self.assertLessEqual(detail["penetration"], 0.0001)
            self.assertLessEqual(detail["peakStep"], 0.003)
            self.assertLessEqual(detail["residual"], 0.001)

    def _face_photo(self, tick, yaw, *variant, pitch=0):
        args = [str(DEMO), "--rig-clip-check", "--locomotion", "--course", "stairs",
                "--lighting", "overcast", "--photo", str(tick), str(yaw), str(pitch), "0.65",
                "--long-legs", "--reaction", "--study", "--performance", "--phonemes",
                "--volume", "--secondary", "--surfaces", "--portrait", "--tailored",
                "--human-light", "--diffusion", *variant]
        with tempfile.TemporaryDirectory() as folder:
            source, output = Path(folder) / "face.png", Path(folder) / "face.bmp"
            source.write_bytes(subprocess.check_output(args, timeout=90))
            # Use the macOS image decoder. A 640-wide 24/32-bit BMP has
            # no row padding. Account for either scanline direction.
            subprocess.run(["/usr/bin/sips", "-s", "format", "bmp", source, "--out", output],
                           stdout=subprocess.DEVNULL, check=True, timeout=15)
            self.assertLessEqual(output.stat().st_size, 1024 * 1024)
            raw = output.read_bytes()
        self.assertEqual(raw[:2], b"BM")
        offset = struct.unpack_from("<I", raw, 10)[0]
        width, height, planes, bits, compression = struct.unpack_from("<iiHHI", raw, 18)
        self.assertEqual((width, abs(height), planes, compression), (640, 360, 1, 0))
        self.assertIn(bits, (24, 32))
        stride = bits // 8
        self.assertGreaterEqual(offset, 54)
        self.assertLessEqual(offset + 640 * 360 * stride, len(raw))

        def pixel(x, y):
            row = y if height < 0 else 359 - y
            start = offset + (row * width + x) * stride
            return raw[start:start+3][::-1]  # BMP stores blue first.
        return pixel

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_fitted_jaw_contact(self):
        # Fixed 45-degree crop. A fully exposed neck measured 82 and
        # 54 in green. Require at least 10% attenuation on both heads
        # without darkening the entire face or crushing the neck to black.
        for variant, ceiling, cheek_floor in (("--soft-face", 73, 77), ("--angular-face", 48, 43)):
            with self.subTest(variant=variant):
                pixel = self._face_photo(11, 45, variant)

                def green(x0, y0, w, h):
                    return sum(pixel(x, y)[1] for y in range(y0, y0+h)
                               for x in range(x0, x0+w)) / (w*h)

                neck = green(321, 272, 22, 12)
                self.assertGreater(neck, 30)
                self.assertLessEqual(neck, ceiling)
                self.assertGreater(green(266, 198, 25, 22), cheek_floor)

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_upper_lip_covers_mouth_backing(self):
        # A matched light and head pitch expose a thin dark notch when
        # the cavity rises with the smile instead of following the lip.
        def dark(pixel, y0, y1):
            return sum(pixel(x, y)[0] < 45 for y in range(y0, y1) for x in range(285, 330))

        for variant in ("--soft-face", "--angular-face"):
            with self.subTest(variant=variant):
                closed = self._face_photo(324, 0, variant)
                rounded = self._face_photo(351, 0, variant)
                self.assertEqual(dark(closed, 336, 344), 0)
                self.assertEqual(dark(rounded, 259, 264), 0)
                self.assertGreater(dark(rounded, 265, 273), 20)

        # In the high-angle view a strip of neutral enamel used to show
        # above the rounded upper lip. The surrounding skin is warm here.
        above = self._face_photo(351, 0, "--soft-face", pitch=20)
        for y in range(306, 315):
            for x in range(286, 336):
                red, green, _ = above(x, y)
                self.assertGreater(red-green, 15, (x, y))
        # The opening starts at the corners and widens below the rim.
        self.assertEqual(dark(above, 306, 314), 0)
        self.assertGreater(dark(above, 316, 322), 20)

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_tailored_eye_whites_at_open_and_closed_poses(self):
        # The hidden-iris comparison cannot see a buried globe, a one-sided
        # opening or a sliver of exposed white beyond the closed lid.
        def photograph(tick, yaw, *variant):
            pixel = self._face_photo(tick, yaw, *variant)

            if variant and tick == 346:
                self._check_lip_silhouette(pixel)

            def white_pixels(x0, x1, y0, y1, *, closed=False):
                count = 0
                for y in range(y0, y1):
                    for x in range(x0, x1):
                        rgb = pixel(x, y)
                        low, spread = min(rgb), max(rgb) - min(rgb)
                        # Include dimmer whites in the shadow of a closing lid.
                        if closed:
                            count += low >= 50 and 4 * spread <= low
                        else:
                            count += low >= 80 and spread <= 15
                return count
            return white_pixels

        # Fixed half-open pixel windows on each side of each moving iris.
        for variant in ([], ["--soft-face"], ["--angular-face"]):
            with self.subTest(variant=variant):
                opened = photograph(10, 0, *variant)
                for left, right in ((244, 256), (370, 385)):
                    self.assertGreaterEqual(opened(left, right, 144, 165), 20, left)
                for left, right in ((271, 293), (333, 353)):
                    self.assertGreaterEqual(opened(left, right, 144, 165), 80, left)
                shut = photograph(84, 0, *variant)
                for left, right in ((282, 334), (373, 422)):
                    self.assertEqual(shut(left, right, 174, 199, closed=True), 0, left)
                # Only the near eye is visible during the second, turned hold.
                turned = photograph(346, 45, *variant)
                self.assertEqual(turned(203, 251, 143, 170, closed=True), 0)

    def _check_lip_silhouette(self, pixel):
        # At +45 degrees the blue wall can show between a floating lip
        # and its backing. Flood only exterior pixels from the crop edge.
        wall = set()
        for y in range(218, 268):
            for x in range(174, 220):
                red, green, blue = pixel(x, y)
                if blue-red >= 10 and blue-green >= 4:
                    wall.add((x, y))
        self.assertIn((174, 248), wall)
        pending = [(x, y) for x, y in wall if x in (174, 219) or y in (218, 267)]
        while pending:
            x, y = pending.pop()
            if (x, y) in wall:
                wall.remove((x, y))
                pending.extend(((x-1, y), (x+1, y), (x, y-1), (x, y+1)))
        self.assertFalse(wall, sorted(wall))

    def test_face_study_rejects_incompatible_options(self):
        route = [str(DEMO), "--rig-clip-check", "--locomotion", "--course", "stairs",
                 "--lighting", "overcast", "--study", "--performance", "--secondary",
                 "--surfaces", "--diffusion", "--soft-face"]
        for flags in (["--human-light"], ["--tailored"],
                      ["--tailored", "--human-light", "--angular-face"],
                      ["--tailored", "--human-light", "--soft-face"]):
            result = subprocess.run([*route, *flags], capture_output=True, timeout=10)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(result.stdout, b"")
            self.assertIn(b"Usage:", result.stderr)

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_moving_face_variants(self):
        def play(*extra, light="overcast", portrait=True, speech=True):
            args = [str(DEMO), "--rig-clip-check", "--locomotion", "--course", "stairs",
                    "--lighting", light, "--long-legs", "--reaction", "--study", "--performance",
                    "--volume", "--secondary", "--surfaces", "--tailored", "--human-light", "--diffusion"]
            if portrait:
                args.append("--portrait")
            if speech:
                args.append("--phonemes")
            return json.loads(subprocess.check_output([*args, *extra], text=True, timeout=90))

        control = play()
        self.assertNotIn("faceStudy", control)
        variants = {}
        for shape in ("soft", "angular"):
            pupil = []
            for light in ("overcast", "interior", "rain"):
                with self.subTest(shape=shape, light=light):
                    run = play("--" + shape + "-face", light=light)
                    variants[shape, light] = run
                    face = run["faceStudy"]
                    self.assertEqual(face["shape"], shape)
                    self.assertEqual(face["jawSamples"], 25)
                    self.assertGreaterEqual(face["minimumJawInset"], 0.001)
                    pupil.append(face["pupilRadius"])
                    self.assertEqual(len(face["sealErrors"]), 3)
                    self.assertLessEqual(max(face["sealErrors"]), 0.00001)
                    self.assertAlmostEqual(face["openings"][0], 0.00970, delta=0.00001)
                    self.assertAlmostEqual(face["openings"][1], 0.00381, delta=0.00001)
                    inhale, exhale = face["chestPitch"]
                    self.assertAlmostEqual(inhale - exhale, 0.05, delta=0.002)
                    self.assertEqual((run["vertices"], run["indices"]), (2894, 12258))
                    self.assertEqual((run["joints"], run["materialCount"], run["submeshCount"]), (207, 15, 60))
                    self.assertLessEqual(run["peakSkinBytes"], 2 * 1024 * 1024)
                    self.assertLessEqual(run["tableBytes"] - control["tableBytes"], 24 * 1024)
                    for key in ("bodySHA256", "rootSHA256", "eventIDs", "eventTicks", "recoveryTicks"):
                        self.assertEqual(run[key], control[key], key)
                    self.assertNotEqual(run["expressionSHA256"], control["expressionSHA256"])
                    self.assertEqual([s["tick"] for s in run["surfaces"]], [0, 110, 390])
                    self.assertEqual([s["tick"] for s in run["blinkSamples"]], [*range(80, 94), *range(342, 353)])
                    self.assertTrue(all(s["clippedWhite"] == 0 for s in run["surfaces"]))
                    self.assertLessEqual(run["movingSurfaces"]["tailored"]["seamError"], 0.00001)
                    for axis in ("front", "left", "right"):
                        visible = {s["tick"]: s[axis] for s in run["blinkSamples"]}
                        for start, end, hold in ((80, 93, 86), (342, 352, 346)):
                            self.assertGreaterEqual(min(visible[start], visible[end]), 20)
                            self.assertTrue(0 < visible[start+1] < visible[start])
                            self.assertTrue(0 < visible[end-2] < visible[end])
                            for tick in range(start+4, hold+1):
                                self.assertEqual(visible[tick], 0, (axis, tick))
            self.assertTrue(0.23 < pupil[0] < pupil[1] < pupil[2] < 0.62)
            self.assertEqual(len({variants[shape, light]["expressionSHA256"]
                                  for light in ("overcast", "interior", "rain")}), 1)
        near = variants["soft", "overcast"]
        self.assertNotEqual(near["expressionSHA256"], variants["angular", "overcast"]["expressionSHA256"])
        self.assertNotEqual(near["surfaces"], variants["angular", "overcast"]["surfaces"])
        slow = play("--soft-face", "--slow")
        self.assertEqual(slow["frames"], 1153)
        for key in ("bodySHA256", "expressionSHA256", "blinkSamples", "surfaces", "faceStudy"):
            self.assertEqual(near[key], slow[key], key)
        far = play("--soft-face", "--fixed", portrait=False)
        self.assertEqual(near["bodySHA256"], far["bodySHA256"])
        self.assertEqual(near["expressionSHA256"], far["expressionSHA256"])
        self.assertGreater(far["reducedTicks"], 0)
        self.assertLess(far["secondaryUpdates"], near["secondaryUpdates"])
        silent = play("--soft-face", speech=False)
        self.assertEqual(near["expressionSHA256"], silent["expressionSHA256"])
        self.assertEqual(silent["faceStudy"]["sealErrors"], [])
        self.assertEqual(silent["faceStudy"]["openings"], [])
        self.assertEqual(silent["jawDrop"], 0)

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_human_probe_lighting_preserves_blinks_and_motion(self):
        command = [str(DEMO), "--rig-clip-check", "--locomotion", "--course", "stairs"]
        options = ["--long-legs", "--reaction", "--study", "--performance", "--phonemes",
                   "--volume", "--secondary", "--surfaces", "--tailored", "--portrait", "--diffusion"]

        def play(light, *flags):
            return json.loads(subprocess.check_output([*command, "--lighting", light, *options, *flags], text=True, timeout=90))

        for light in ("overcast", "interior", "rain"):
            with self.subTest(light=light):
                plain = play(light)
                lit = play(light, "--human-light")
                self.assertNotIn("humanFinishes", plain)
                self.assertEqual(lit["humanFinishes"], 13)
                self.assertNotIn("blinkSamples", plain)
                self.assertNotEqual(plain["surfaces"], lit["surfaces"])
                self.assertEqual((lit["vertices"], lit["indices"]), (2846, 12186))
                self.assertEqual((lit["materialCount"], lit["submeshCount"]), (16, 58))
                if light == "rain":
                    self.assertEqual(lit["exposureStops"], -1.25)
                    self.assertAlmostEqual(lit["wetness"], 0.9)
                    # The world-space fill must reach the actor at fixed exposure.
                    for take in (plain, lit):
                        self.assertEqual([s["tick"] for s in take["surfaces"]], [0, 110, 390])
                    for control, sample in zip(plain["surfaces"], lit["surfaces"]):
                        self.assertGreater(sample["meanRGB"][0], control["meanRGB"][0] * 1.10)
                        self.assertLess(sample["nearBlack"], sample["pixels"] * 0.01)

                samples = lit["blinkSamples"]
                if light == "overcast":
                    slow = play(light, "--human-light", "--slow")
                    for key in ("blinkSamples", "surfaces", "expressionSHA256", "bodySHA256"):
                        self.assertEqual(slow[key], lit[key], key)
                self.assertEqual([s["tick"] for s in samples], [*range(80, 94), *range(342, 353)])
                for axis in ("front", "left", "right"):
                    for start, end, hold in ((80, 93, 86), (342, 352, 346)):
                        visible = {s["tick"]: s[axis] for s in samples if start <= s["tick"] <= end}
                        self.assertGreaterEqual(min(visible[start], visible[end]), 20)
                        self.assertTrue(0 < visible[start + 1] < visible[start])
                        for tick in range(start + 4, hold + 1):
                            self.assertEqual(visible[tick], 0, (axis, tick))
                        self.assertTrue(0 < visible[end - 2] < visible[end])

                for key in ("poseSHA256", "expressionSHA256", "rootSHA256", "bodySHA256", "vertices",
                            "indices", "eventTicks", "eventIDs", "recoveryTicks", "exposureStops",
                            "peakSkinBytes"):
                    self.assertEqual(lit[key], plain[key], key)
                # Pixels count RGB differences >3 against the tucked iris.
                # Pigment can move an open edge across that threshold.
                def coverage(take):
                    return {0: take["visibleIrisPixels"],
                            **{view["yawDegrees"]: view["pixels"] for view in take["turnedIrisPixels"]}}

                before, after = coverage(plain), coverage(lit)
                self.assertEqual(set(after), {-35, 0, 45})
                for angle, counts in after.items():
                    self.assertGreaterEqual(counts[0], 20)
                    self.assertLessEqual(abs(counts[0] - before[angle][0]), 2)
                    self.assertEqual(counts[1:], [0, 0])
                self.assertLessEqual(lit["peakSkinBytes"], 2 * 1024 * 1024)
                self.assertTrue(all(t["clippedWhite"] == 0 for t in lit["surfaces"]))

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_tailored_groom_and_coat(self):
        command = [str(DEMO), "--rig-clip-check", "--locomotion", "--course", "stairs",
                   "--long-legs", "--reaction", "--study", "--performance", "--phonemes",
                   "--volume", "--secondary", "--surfaces"]

        def play(*flags):
            return json.loads(subprocess.check_output([*command, *flags], text=True, timeout=90))

        baseline = play("--fixed")
        self.assertNotIn("tailored", baseline["movingSurfaces"])
        fixed = play("--tailored", "--fixed")
        slow = play("--tailored", "--fixed", "--slow")
        near = play("--tailored", "--portrait")
        self.assertEqual(fixed["poseSHA256"], slow["poseSHA256"])
        for take in (fixed, slow, near):
            for key in ("bodySHA256", "rootSHA256", "expressionSHA256", "eventTicks",
                        "eventIDs", "movingSupport", "recoveredContacts", "recoveryTicks"):
                self.assertEqual(take[key], baseline[key], key)
            self.assertEqual((take["joints"], take["paletteBytes"]), (207, 13248))
            self.assertLessEqual(take["logicalSkinBytes"], 2 * 1024 * 1024)
            self.assertLessEqual(take["vertices"], 4096)
            self.assertLessEqual(take["indices"], 12288)
            detail = take["movingSurfaces"]["tailored"]
            self.assertTrue(detail["recovered"])
            self.assertEqual(len(detail["peakTravel"]), 5)
            self.assertEqual(len(detail["gpuTravel"]), 5)
            self.assertGreater(min(detail["gpuTravel"]), 0.00025)
            self.assertLessEqual(detail["seamError"], 0.00001)
            self.assertGreater(detail["crownTravel"], 0.0001)
            self.assertEqual(len(detail["tipTravel"]), 8)
            self.assertGreater(min(detail["peakTravel"] + detail["tipTravel"]), 0.00025)
            self.assertGreaterEqual(min(detail["lockPixels"], detail["jacketPixels"]), 10)
            for key, limit in (("pinError", 0.00001), ("edgeError", 0.0007), ("penetration", 0.0001),
                               ("peakStep", 0.003), ("residual", 0.001)):
                self.assertLessEqual(detail[key], limit)

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_jacket_cut_changes_in_flight(self):
        route = [str(DEMO), "--rig-clip-check", "--surfaces", "--wardrobe", "--tailored"]
        run = json.loads(subprocess.check_output(route, text=True, timeout=90))
        self.assertEqual(run["ticks"], [144, 168])
        self.assertTrue(run["rejected"] and run["swappedWhilePending"])
        self.assertEqual((run["peerChanges"], run["oldFrameChanges"], run["drainedBytes"]), (0, 0, 0))
        self.assertGreater(run["shapePixels"], 20)
        self.assertEqual(run["hemChecks"], 145)
        self.assertEqual((run["extraVertices"], run["extraIndices"]), (17, 96))
        self.assertGreater(run["changedPixels"], 500)
        self.assertGreater(min(run["movingPixels"]), 500)
        self.assertLessEqual(run["peakSkinBytes"], 4 * 1024 * 1024)
        self.assertEqual([x["actors"] for x in run["cost"]], [1, 2])
        for entry in run["cost"]:
            self.assertEqual(entry["samples"], 96)
            for key in ("simulationMS", "paletteCopyMS"):
                p95, p99 = entry[key]
                self.assertTrue(0 < p95 <= p99)
            self.assertLessEqual(entry["simulationMS"][0], entry["actors"] * 3)
            self.assertLessEqual(entry["simulationMS"][1], entry["actors"] * 8)
        self.assertEqual(run["cost"][0]["residentBytes"] * 2, run["cost"][1]["residentBytes"])

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_rig_secondary_panels_release_and_adapt(self):
        command = [str(DEMO), "--rig-clip-check", "--locomotion", "--course", "stairs",
                   "--long-legs", "--reaction", "--study", "--performance", "--phonemes", "--volume"]
        def play(*flags):
            proc = subprocess.run([*command, *flags], capture_output=True, text=True, timeout=90)
            self.assertEqual(proc.returncode, 0, proc.stderr or proc.stdout)
            return json.loads(proc.stdout)
        base = play()
        near = play("--secondary")
        far = play("--secondary", "--fixed")
        slowed = play("--secondary", "--fixed", "--slow")
        self.assertEqual(far["poseSHA256"], slowed["poseSHA256"])
        self.assertEqual(base["bodySHA256"], near["bodySHA256"])
        self.assertEqual(base["expressionSHA256"], far["expressionSHA256"])
        self.assertGreater(near["secondaryUpdates"], far["secondaryUpdates"])
        self.assertGreaterEqual(far["fringeClearance"], 0.001)
        self.assertGreaterEqual(far["flapClearance"], 0.001)
        self.assertGreater(near["flapPeak"], 0.001)
        self.assertGreater(near["fringePeak"], 0.001)
        for run in (near, far, slowed):
            self.assertIn(run["clothContacts"], range(1, 65))
            self.assertGreater(run["hemFlex"], 0.002)
            self.assertGreater(run["flapRelease"], 0.004)
            self.assertIn(run["hairContacts"], range(1, 65))
            self.assertGreater(run["fringeRelease"], 0.002)
        self.assertEqual(far["clothContacts"], slowed["clothContacts"])
        self.assertAlmostEqual(far["hemFlex"], slowed["hemFlex"], delta=0.00001)
        self.assertEqual(far["hairContacts"], slowed["hairContacts"])
        # Only the rising carrier should pull the free edges down.
        level = command.copy()
        level[level.index("stairs")] = "level"
        flat = json.loads(subprocess.check_output([*level, "--secondary"], text=True, timeout=90))
        for key in ("fringeDrop", "flapDrop"):
            self.assertEqual(flat[key], 0)
            self.assertGreater(near[key], 0.0001)
            self.assertEqual(far[key], slowed[key])
        self.assertEqual(far["joints"], 24)

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_rig_lighting_preserves_pose_and_resolves_to_sdr(self):
        command = [str(DEMO), "--rig-clip-check", "--locomotion", "--course", "level", "--lighting"]
        def play(setup, *flags):
            proc = subprocess.run([*command, setup, "--curb", "--study", "--performance", "--phonemes",
                                   "--secondary", "--volume", "--reaction", *flags],
                                  capture_output=True, text=True, timeout=90)
            self.assertEqual(proc.returncode, 0, proc.stderr or proc.stdout)
            report = json.loads(proc.stdout)
            self.assertEqual(report["lighting"], setup)
            for surface in report["surfaces"]:
                self.assertLess(max(surface["nearBlack"], surface["clippedWhite"]), 0.03 * surface["pixels"])
            return report
        sky, room, night = [play(s) for s in ("overcast", "interior", "rain")]
        self.assertEqual(sky["poseSHA256"], room["poseSHA256"])
        self.assertEqual(sky["poseSHA256"], night["poseSHA256"])
        self.assertEqual(night["surfaces"], play("rain", "--slow")["surfaces"])
        self.assertEqual([r["exposureStops"] for r in (sky,room,night)], [0,-0.25,-1.25])
        self.assertEqual([r["wetness"] for r in (sky,room,night)], [0,0,0.9])
        for a,b,c in zip(sky["surfaces"],room["surfaces"],night["surfaces"]):
            self.assertGreater(b["meanRGB"][0] - b["meanRGB"][2], 4)
            self.assertGreater(c["meanRGB"][2] - c["meanRGB"][0], 3)
            self.assertLess(sum(c["meanRGB"]), sum(a["meanRGB"]))

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_snapshot_skin_on_fixed_study(self):
        command = [str(DEMO), "--rig-clip-check", "--locomotion", "--course", "level",
                   "--study", "--fixed", "--snapshot-skin"]
        for flags in ([], ["--volume"]):
            with tempfile.TemporaryDirectory() as directory:
                env = dict(os.environ, AEGIS_WEATHER_EVIDENCE_DIR=directory)
                run = subprocess.run(command + flags, text=True, capture_output=True, timeout=60, env=env)
                self.assertEqual(run.returncode, 0, run.stderr or run.stdout)
                result = json.loads(run.stdout)
                expected = {f"rig-{tick}.png": (640, 360) for tick in (72, 96)}
                if result["temporal"] != "unsupported":
                    expected.update({f"rig-{tick}-{kind}.png": (1280, 720) for tick in (72, 96)
                                     for kind in ("native", "resolved")})
                self.assertEqual(set(expected), set(os.listdir(directory)))
                for name, size in expected.items():
                    data = (Path(directory) / name).read_bytes()
                    self.assertEqual(data[:8], b"\x89PNG\r\n\x1a\n")
                    self.assertEqual(struct.unpack(">II", data[16:24]), size)
            self.assertEqual((result["vertices"], result["joints"]), (2637, 16))
            self.assertTrue(0 < result["rendererBytes"] <= 16 << 20)
            self.assertGreaterEqual(result["changedPixels"], 100)
            if result["temporal"] == "unsupported":
                self.assertNotIn("nativeParity", result)
                self.assertNotIn("movingCoverageErrors", result)
                self.assertEqual(result["faceComparisons"], [])
                self.assertEqual(result["movingPixels"], [])
                continue
            self.assertEqual(result["temporal"], "passed")
            self.assertIs(result["nativeParity"], True)
            self.assertEqual(result["movingCoverageErrors"], 0)
            faces = result["faceComparisons"]
            self.assertEqual([face["tick"] for face in faces], [72, 96])
            for face in faces:
                self.assertGreaterEqual(face["litPixels"], 200)
                self.assertEqual(face["darkOutliers"], 0)
            motion = result["movingPixels"]
            self.assertEqual(len(motion), 7)
            self.assertGreaterEqual(motion[1], 20)
            self.assertEqual(motion, [0, motion[1], 0, 0, motion[1], 0, motion[1]])

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_snapshot_skin_tracks_storefront_reveals(self):
        command = [str(DEMO), "--rig-clip-check", "--locomotion", "--course", "level",
                   "--study", "--storefront", "--snapshot-skin"]
        controls = {}
        for flags in ([], ["--volume"], ["--skin-shadow"], ["--skin-shadow", "--volume"]):
            shadow = "--skin-shadow" in flags
            volume = "--volume" in flags
            with tempfile.TemporaryDirectory() as directory:
                env = dict(os.environ, AEGIS_WEATHER_EVIDENCE_DIR=directory)
                run = subprocess.run(command + flags, text=True, capture_output=True, timeout=120, env=env)
                self.assertEqual(run.returncode, 0, run.stderr or run.stdout)
                result = json.loads(run.stdout)
                if result["temporal"] == "unsupported":
                    self.assertEqual(result, {"temporal": "unsupported"})
                    self.assertEqual(os.listdir(directory), [])
                    self.skipTest("Reactive temporal comparison unavailable")
                self.assertEqual(result["temporal"], "measured")
                self.assertEqual(result["correctionMethod"],
                                 "shadow-guided-planar-2x-v2" if shadow else "planar-lighting-2x-v1")
                names = {f"walk-{tick}-{kind}.png" for tick in (72, 80, 88)
                         for kind in ("native", "baseline", "masked", "corrected")}
                if shadow:
                    names.update(f"walk-{tick}-unshadowed{suffix}.png" for tick in (72, 80, 88)
                                 for suffix in ("", "-baseline", "-masked", "-corrected"))
                    names.update(f"walk-{tick}-{prefix}reset.png" for tick in (72, 80, 88)
                                 for prefix in ("", "unshadowed-"))
                self.assertEqual(set(os.listdir(directory)), names)
                for name in names:
                    data = (Path(directory) / name).read_bytes()
                    self.assertEqual(data[:8], b"\x89PNG\r\n\x1a\n")
                    self.assertEqual(struct.unpack(">II", data[16:24]), (1280, 720))
                self.assertEqual(len({(Path(directory) / f"walk-{i}-native.png").read_bytes()
                                      for i in (72, 80, 88)}), 3)
                native = [(Path(directory) / f"walk-{i}-native.png").read_bytes() for i in (72, 80, 88)]
                temporal = [(Path(directory) / f"walk-{i}-baseline.png").read_bytes() for i in (72, 80, 88)]
                candidates = [(Path(directory) / f"walk-{tick}-{mode}.png").read_bytes()
                              for mode in ("masked", "corrected") for tick in (72, 80, 88)]
                if shadow:
                    paired = [(Path(directory) / f"walk-{tick}-unshadowed-{mode}.png").read_bytes()
                              for mode in ("masked", "corrected") for tick in (72, 80, 88)]
                    self.assertEqual(paired, controls[volume][3])
                    self.assertTrue(all(a != b for a, b in zip(paired, candidates)))
                    original = [(Path(directory) / f"walk-{i}-unshadowed.png").read_bytes() for i in (72, 80, 88)]
                    self.assertEqual(original, controls[volume][0])
                    self.assertTrue(all(a != b for a, b in zip(original, native)))
                    self.assertEqual(result["rendererBytes"] - controls[volume][1], 1 << 20)
                    report = result["shadow"]
                    plain = [(Path(directory) / f"walk-{i}-unshadowed-baseline.png").read_bytes() for i in (72, 80, 88)]
                    self.assertEqual(plain, controls[volume][2])
                    self.assertTrue(all(a != b for a, b in zip(plain, temporal)))
                    for prefix, history in (("", temporal), ("unshadowed-", plain)):
                        frames = [(Path(directory) / f"walk-{i}-{prefix}reset.png").read_bytes()
                                  for i in (72, 80, 88)]
                        self.assertEqual(frames[0], history[0])
                        self.assertTrue(all(a != b for a, b in zip(frames[1:], history[1:])))
                    newly_lit = report["newlyLit"]
                    self.assertEqual(len(newly_lit["counts"]), 16)
                    self.assertTrue(all(0 <= n <= 32768 for n in newly_lit["counts"]))
                    total = sum(newly_lit["counts"])
                    self.assertTrue(0.01999 * total <= newly_lit["signal"] <= total)
                    for residual, ratio, verdict in (("residual", "ratio", "verdict"),
                                                      ("maskedResidual", "maskedRatio", "maskedVerdict"),
                                                      ("correctedResidual", "correctedRatio", "correctedVerdict"),
                                                      ("resetResidual", "resetRatio", "resetVerdict")):
                        self.assertTrue(0 <= newly_lit[residual] <= total)
                        if newly_lit["signal"] > 0:
                            self.assertAlmostEqual(newly_lit[ratio], newly_lit[residual] / newly_lit["signal"])
                        if min(newly_lit["counts"]) < 10 or total < 500:
                            self.assertEqual(newly_lit[verdict], "inconclusive")
                        else:
                            self.assertEqual(newly_lit[verdict], "passed" if newly_lit[ratio] <= 0.20 else "rejected")
                    for key in ("shadowPixels", "contactPixels", "intersectionOverUnion", "unshadowedGPUms"):
                        self.assertEqual(len(report[key]), 17)
                    self.assertGreaterEqual(min(report["shadowPixels"]), 500)
                    self.assertGreaterEqual(min(report["contactPixels"]), 10)
                    self.assertTrue(all(0.9 <= score <= 1 for score in report["intersectionOverUnion"]))
                    self.assertTrue(all(math.isfinite(t) and t > 0 for t in report["unshadowedGPUms"]))
                    self.assertEqual(report["shadowError"]["samples"], sum(report["shadowPixels"]))
                    for kind in ("baseline", "masked", "corrected"):
                        self.assertTrue(0 <= report["shadowError"][kind] <= 1)
                else:
                    self.assertNotIn("shadow", result)
                    controls[volume] = native, result["rendererBytes"], temporal, candidates
            self.assertTrue(0 < result["rendererBytes"] <= 32 << 20)
            self.assertAlmostEqual(result["cameraMeters"], 0.18, delta=0.0001)
            motion = result["movingPixels"]
            self.assertEqual(len(motion), 19)
            self.assertEqual(motion[:2], motion[-2:])
            self.assertEqual(motion[0], 0)
            self.assertTrue(all(20 <= n <= 640*360 for n in motion[1:17]))
            for key in ("nativeGPUms", "baselineGPUms", "correctedGPUms"):
                self.assertEqual(len(result[key]), 16)
                self.assertTrue(all(math.isfinite(v) and v > 0 for v in result[key]))
            stats = result["comparison"]
            self.assertEqual(stats["image"]["samples"], 16 * 1280 * 720)
            self.assertEqual(len(stats["actorMotionCounts"]), 16)
            self.assertGreater(min(stats["actorMotionCounts"]), 20)
            for key, counts, minimum in (("actor", "actorCounts", 5001), ("revealed", "revealCounts", 20)):
                self.assertEqual(len(stats[counts]), 16)
                self.assertGreaterEqual(min(stats[counts]), minimum)
                self.assertEqual(stats[key]["samples"], sum(stats[counts]))
            regions = [stats[key] for key in ("image", "actor", "revealed")]
            for item in regions:
                for kind in ("baseline", "masked", "corrected"):
                    self.assertTrue(0 <= item[kind] <= 1)
            for kind in ("masked", "corrected"):
                if not stats["maskedChanges"] or not stats[kind + "Changes"]:
                    self.assertEqual(result[kind], "inconclusive")
                    continue
                accepted = all(item[kind] <= item["baseline"] + 0.002 for item in regions)
                if kind == "corrected":
                    accepted &= stats["revealed"][kind] <= stats["revealed"]["masked"]
                self.assertEqual(result[kind], "passed" if accepted else "rejected")

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_rig_vertex_history_keeps_current_only_output(self):
        command = [str(DEMO), "--rig-clip-check", "--locomotion", "--course", "level", "--lighting",
                   "overcast", "--curb", "--study", "--performance", "--phonemes", "--secondary", "--volume"]
        rejected = subprocess.run([*command, "--history"], capture_output=True, text=True, timeout=15)
        self.assertNotEqual(rejected.returncode, 0)
        self.assertIn("Usage:", rejected.stderr)
        def play(*flags):
            proc = subprocess.run([*command, "--fixed", *flags], capture_output=True, text=True, timeout=90)
            self.assertEqual(proc.returncode, 0, proc.stderr or proc.stdout)
            return json.loads(proc.stdout)
        base, checked = play(), play("--history")
        self.assertEqual(checked["surfaces"], base["surfaces"])
        self.assertEqual(checked["poseSHA256"], base["poseSHA256"])
        h = checked["history"]
        self.assertEqual(h, play("--history", "--slow")["history"])
        self.assertEqual(h["pairs"], 3)
        self.assertGreaterEqual(h["movingVertices"], 100)
        self.assertGreaterEqual(h["minimumShiftedPixels"], 20)
        self.assertLessEqual(h["jitterError"], 0.002)
        self.assertGreaterEqual(h["naiveGhosts"], 20)
        self.assertEqual(h["fallbackGhosts"], 0)

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_rig_crossing_yields_at_two_detail_levels(self):
        command = [str(DEMO), "--rig-clip-check", "--locomotion", "--course", "level",
                   "--lighting", "overcast", "--study", "--performance", "--volume"]
        def play(*flags):
            proc = subprocess.run([*command, *flags], capture_output=True, text=True, timeout=90)
            self.assertEqual(proc.returncode, 0, proc.stderr or proc.stdout)
            return json.loads(proc.stdout)
        control = play()
        near, far = play("--social"), play("--social", "--fixed")
        slow = play("--social", "--slow")
        self.assertEqual(control["rootSHA256"], near["rootSHA256"])
        self.assertNotEqual(control["poseSHA256"], near["poseSHA256"])
        self.assertEqual(near["poseSHA256"], far["poseSHA256"])
        self.assertEqual(near["poseSHA256"], slow["poseSHA256"])
        self.assertEqual([near["neighborPoses"],far["neighborPoses"]], [7,3])
        self.assertGreater(near["tableBytes"], far["tableBytes"])
        self.assertLessEqual(near["tableBytes"], 8 << 20)
        for run in (near,far,slow):
            self.assertGreaterEqual(run["closest"], 0.56)
            self.assertLess(run["unresponsive"], 0.55)
            self.assertGreaterEqual(run["neighborPixels"], 500)
            self.assertEqual(run["attentionTicks"], near["attentionTicks"])
            self.assertEqual(run["yieldTicks"], near["yieldTicks"])
            self.assertGreaterEqual(run["yieldTicks"], 10)

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_4k_control_checks_replay_without_a_presentation_claim(self):
        result = subprocess.run([str(DEMO), "--snapshot-route-check", "--4k-offscreen"],
                                text=True, capture_output=True, timeout=90)
        self.assertEqual(result.returncode, 0, result.stderr or result.stdout)
        self.assertIn("3840x2160 scheduled 64 replay matches 32 direct matches 16 presented 0", result.stdout)
        self.assertIn("4K control outstanding leases 0", result.stdout)
        self.assertEqual(result.stdout.count(
            "Sector pressure scripted trims 2 cache hits 1 required decodes 1 prefetch failures 1"), 2)
        self.assertNotIn("Joined drawable callbacks", result.stdout)
        self.assertEqual(result.stdout.count("32 offscreen ticks, 2 crossings, 2 invalid origins rejected"), 2)
        self.assertEqual(result.stdout.count("Live snapshot motion 25 sampled 25"), 2)
        self.assertEqual(result.stdout.count("Recovered denied resize"), 4)
        self.assertIn("Visual checkpoints 8 missing cut rejected", result.stdout)

    @unittest.skipUnless(WITH_METAL, "requires offscreen Metal")
    def test_native_pressure_can_be_observed_without_presentation(self):
        result = subprocess.run([str(DEMO), "--snapshot-route-check", "--offscreen", "--system-pressure"],
                                text=True, capture_output=True, timeout=90)
        self.assertEqual(result.returncode, 0, result.stderr or result.stdout)
        self.assertEqual(result.stdout.count("macOS pressure samples 33 unknown "), 2)
        self.assertEqual(result.stdout.count("Sector pressure native "), 2)
        self.assertEqual(result.stdout.count("32 offscreen ticks, 2 crossings"), 2)
        self.assertEqual(result.stdout.count("outstanding 0"), 2)
        self.assertNotIn("Sector pressure scripted", result.stdout)
        rows = []
        for line in result.stdout.splitlines():
            if line.startswith("Route residency v1 "):
                self.assertLess(len(line), 1024)
                prefix, fields = line.split(" {", 1)
                rows.append((prefix.split()[-1], json.loads("{" + fields)))
        self.assertEqual(len(rows), 2 * (33 + 1 + 6 + 1))
        for start in (0, 41):
            session = rows[start:start + 41]
            observed = [row for phase, row in session if phase == "pressure"]
            self.assertEqual([row["tick"] for row in observed], list(range(33)))
            previous = (0, 0, 0)
            for row in observed:
                counts = tuple(row[key] for key in ("normal", "warning", "critical"))
                self.assertTrue(all(a >= b for a, b in zip(counts, previous)))
                if not any(counts):
                    self.assertTrue("latest" not in row and "sampled" not in row)
                    self.assertEqual(row["prefetched"], 0)
                else:
                    self.assertIn(row["latest"], range(3))
                    self.assertIn(row["sampled"], range(3))
                previous = counts
            phases = [(phase, row) for phase, row in session if phase != "pressure"]
            self.assertEqual([phase for phase, _ in phases],
                             ["replace"] + ["preserved", "overlap", "resumed"] * 2 + ["drained"])
            for _, row in phases[:-1]:
                self.assertGreater(row["alignment"], 0)
                self.assertEqual(row["alignment"] & (row["alignment"] - 1), 0)
                self.assertLessEqual(max(row["available"], row["used"]), row["heap"])
                self.assertLessEqual(row["heap"], row["reserved"])
                self.assertGreater(row["metal"], 0)
                self.assertGreater(row["footprint"], 0)
            for index, width in ((1, 512), (4, 640)):
                old, both, live = [row for _, row in phases[index:index+3]]
                self.assertEqual(both["width"], width)
                self.assertEqual(live["width"], width)
                self.assertNotEqual(old["width"], width)
                self.assertEqual(both["allTargets"], old["allTargets"] + both["reserved"])
                self.assertGreater(both["retiring"], 0)
                self.assertEqual(live["allTargets"], both["allTargets"] - old["reserved"])
            drained = phases[-1][1]
            for field in ("estimate", "logical", "leases"):
                self.assertEqual(drained[field], 0)
            for field in ("decodePeak", "stagingPeak", "residentPeak", "retiringPeak"):
                self.assertGreater(drained[field], 0)
            self.assertLessEqual(drained["estimatePeak"], 64 << 20)
            self.assertLessEqual(drained["leasePeak"], 24)
            for field, peak in (("footprint", "sampledFootprintPeak"), ("metal", "sampledMetalPeak")):
                self.assertGreaterEqual(drained[peak], max(row[field] for _, row in phases[:-1]))

    def test_invalid_arguments_fail_with_usage(self):
        cases = [["--rig-clip-check", "--locomotion", "--study", "--human-light", "--diffusion"],
                 ["--rig-lab", "--locomotion", "--lighting", "rain", "--study", "--human-light"],
                 ["--rig-clip-check", "--locomotion", "--diffusion"],
                 ["--rig-lab", "--locomotion", "--diffusion"],
                 ["--rig-clip-check", "--locomotion", "--course", "ramp", "--study", "--social"],
                 ["--rig-clip-check", "--locomotion", "--course", "level", "--study", "--social", "--portrait"],
                 ["--rig-clip-check", "--locomotion", "--course", "level", "--study", "--social", "--curb"],
                 ["--rig-clip-check", "--locomotion", "--history"],
                 ["--rig-clip-check", "--locomotion", "--course", "level", "--snapshot-skin"],
                 ["--rig-clip-check", "--locomotion", "--course", "level", "--study", "--storefront"],
                 ["--rig-clip-check", "--locomotion", "--course", "level", "--study", "--fixed", "--snapshot-skin", "--skin-shadow"],
                 ["--rig-clip-check", "--locomotion", "--course", "level", "--study", "--skin-shadow"],
                 ["--rig-clip-check", "--locomotion", "--course", "level", "--study", "--storefront", "--fixed", "--snapshot-skin"],
                 ["--rig-clip-check", "--locomotion", "--course", "ramp", "--study", "--storefront", "--snapshot-skin"],
                 ["--rig-lab", "--locomotion", "--course", "level", "--study", "--storefront", "--snapshot-skin"],
                 ["--rig-lab", "--locomotion", "--course", "level", "--study", "--fixed", "--snapshot-skin"],
                 ["--rig-clip-check", "--locomotion", "--weight-shift"],
                 ["--rig-clip-check", "--locomotion", "--course", "stairs", "--double-support"],
                 ["--rig-clip-check", "--locomotion", "--course", "stairs", "--weight-shift", "--weight-shift"],
                 ["--rig-lab", "--locomotion", "--course", "stairs", "--study", "--fixed", "--history"],
                 ["--rig-clip-check", "--locomotion", "--lighting", "rain"],
                 ["--rig-clip-check", "--locomotion", "--course", "level", "--cup", "--study"],
                 ["--rig-clip-check", "--locomotion", "--course", "level", "--study", "--opposition"],
                 ["--rig-clip-check", "--locomotion", "--course", "level", "--grip", "large", "--study", "--opposition", "--opposition"],
                 ["--rig-clip-check", "--locomotion", "--course", "level", "--grip", "small", "--cup", "--cup", "--study"],
                 ["--rig-clip-check", "--locomotion", "--course", "level", "--grip", "unknown", "--study"],
                 ["--rig-clip-check", "--locomotion", "--course", "level", "--grip", "small"],
                 ["--rig-clip-check", "--locomotion", "--course", "stairs", "--grip", "large", "--study"],
                 ["--rig-clip-check", "--locomotion", "--course", "level", "--grip", "small", "--study", "--performance"],
                 ["--rig-clip-check", "--locomotion", "--lighting", "unknown", "--study"],
                 ["--rig-clip-check", "--locomotion", "--lighting", "interior", "--study", "--warm"],
                 ["--rig-clip-check", "--locomotion", "--secondary"],
                 ["--rig-clip-check", "--locomotion", "--course", "stairs", "--study", "--performance", "--surfaces"],
                 ["--rig-clip-check", "--locomotion", "--course", "stairs", "--study", "--performance",
                  "--secondary", "--tailored"],
                 ["--rig-clip-check", "--surfaces", "--tailored"],
                 ["--rig-clip-check", "--surfaces", "--wardrobe", "--tailored", "--tailored"],
                 ["--rig-lab", "--locomotion", "--surfaces"],
                 ["--rig-clip-check", "--locomotion", "--performance"],
                 ["--rig-clip-check", "--locomotion", "--study", "--phonemes"],
                 ["--rig-clip-check", "--locomotion", "--portrait"],
                 ["--rig-clip-check", "--locomotion", "--study", "--portrait", "--fixed"],
                 ["--rig-clip-check", "--locomotion", "--walk-pack", "unused", "--study"],
                 ["--rig-clip-check", "--locomotion", "--reaction"],
                 ["--snapshot-route-check", "--preview", "--offscreen"],
                 ["--snapshot-route-check", "--system-pressure"],
                 ["--snapshot-route-check", "--4k-offscreen", "--system-pressure"],
                 ["--snapshot-route-check", "--4k-offscreen", "--preview"],
                 ["--snapshot-route-check", "--4k-offscreen", "--capture"],
                 ["--metal4-diagnostic", "--include-pixels"],
                 ["--metal4-diagnostic", "--scene-graph", "invalid"],
                 ["--metal4-diagnostic", "--scene-graph", "--inject-mismatch"],
                 ["--metal4-diagnostic", "--scene-graph", "--include-pixels", "--include-pixels"],
                 ["--adaptive-report", "--window-smoke"], ["--fps", "auto", "--window-smoke"],
                 ["--snapshot-weather-lab", "--snapshot-weather-lab"],
                 ["--snapshot-interaction-lab", "--snapshot-lab"],
                 ["--snapshot-interaction-lab", "--drive", "extra"],
                 ["--snapshot-interaction-lab", "--doors"],
                 ["--snapshot-interaction-metal-check", "--adaptive-resolution", "--tiers"],
                 ["--snapshot-interaction-metal-check", "--adaptive-resolution", "--4k-offscreen", "--tiers", "--overlap"],
                 ["--snapshot-interaction-lab", "--drive", "--adaptive-resolution"],
                 ["--snapshot-interaction-lab", "--drive", "--doors", "--adaptive-resolution", "extra"],
                 ["--snapshot-interaction-metal-check", "--capture-door", "--capture"],
                 ["--snapshot-interaction-metal-check", "--drive"], ["--snapshot-interaction-check", "extra"],
                 ["--snapshot-interaction-check", "--worker-costs", "extra"],
                 ["--snapshot-interaction-check", "--paired"],
                 ["--snapshot-interaction-check", "--worker-costs", "--paired", "extra"],
                 ["--snapshot-weather-lab", "--snapshot-lab"], ["--snapshot-lab", "--snapshot-weather-lab"],
                 ["--snapshot-weather-lab", "--window-smoke"], ["--snapshot-weather-lab", "--fps", "60"],
                 ["--snapshot-weather-lab", "--record-presentation", "unused"],
                 ["--fps", "auto", "--record-presentation", "unused"], ["--fps", "auto", "--fps", "60"],
                 ["--fps"], ["--fps", "121"], ["--fps", "0"],
                 ["--fps", "--window-smoke"], ["--record-presentation"],
                 ["--record-presentation", "--window-smoke"],
                 ["--fps", "30", "--fps", "60"], ["--window-smoke", "--window-smoke"],
                 ["--camera-continuity", "--camera-continuity"], ["--material-lab", "--material-lab"],
                 ["--mapped-material-lab", "--mapped-material-lab"],
                 ["--shadow-lab", "--shadow-lab"],
                 ["--filtered-shadows"], ["--follow-shadow-target"], ["--shadow-cascades"],
                 ["--shadow-lab", "--shadow-cascades", "--shadow-cascades"],
                 ["--shadow-depth-slices"], ["--shadow-caster-culling"],
                 ["--shadow-lab", "--shadow-caster-culling", "--shadow-caster-culling"], ["--shadow-lab", "--shadow-depth-slices", "--shadow-cascades"],
                 ["--shadow-lab", "--shadow-depth-slices", "--follow-shadow-target"],
                 ["--shadow-lab", "--follow-shadow-target", "--follow-shadow-target"], ["--shadow-lab", "--filtered-shadows", "--filtered-shadows"],
                 ["--environment-lab", "--environment-lab"], ["--diffuse-linear-srgb-hdr"],
                 ["--diffuse-linear-srgb-hdr", "--window-smoke"],
                 ["--environment-lab", "--diffuse-linear-srgb-hdr", "probe.hdr"],
                 ["--frustum-culling", "--frustum-culling"],
                ["--filter-street-grain", "--filter-street-grain"],
                ["--snapshot-lab", "--filter-street-grain"],
                 ["--material-lab", "--mapped-material-lab"], ["--mapped-material-lab", "--material-lab"],
                 ["--instanced-materials", "--instanced-materials"],
                 ["--frontage-lab", "--frontage-lab"], ["--hdr-resolve", "--hdr-resolve"],
                 ["--pbr-neutral"], ["--pbr-neutral", "nan"], ["--pbr-neutral", "9"],
                 ["--pbr-neutral", "0", "--hdr-resolve"], ["--hdr-resolve", "--pbr-neutral", "0"],
                 ["--pbr-neutral", "0", "--pbr-neutral", "1"],
                 ["--auto-exposure", "--auto-exposure"], ["--auto-exposure", "--hdr-resolve"],
                 ["--hdr-resolve", "--auto-exposure"], ["--auto-exposure", "--pbr-neutral", "0"],
                 ["--pbr-neutral", "0", "--auto-exposure"],
                 ["--gallery-controls"], ["--gallery-controls", "--gallery-controls"],
                 ["--mesh-gallery"], ["--mesh-gallery", "left.mesh.json"],
                 ["--mesh-gallery", "left.mesh.json", "--window-smoke"],
                 ["--mesh-gallery", "left.mesh.json", "right.mesh.json", "--camera-continuity"],
                 ["--hardware-report", "--window-smoke"], ["--rig-pack-check"], ["--rig-pack-check", "--window-smoke"], ["--sector-route-check", "--window-smoke"],
                 ["--sector-route", "--mesh-gallery"], ["--async-sector-route-check", "--window-smoke"],
                 ["--async-sector-route", "--mesh-gallery"], ["--streamed-sector-route-check", "--window-smoke"],
                 ["--streamed-sector-route", "--prefetch", "--window-smoke"],
                 ["--async-sector-route", "--prefetch"], ["--sector-route", "--prefetch"],
                 ["--streamed-sector-route-report", "--async-prefetch", "--feedback"],
                 ["--streamed-sector-route", "--mesh-gallery"], ["--streamed-sector-route-report", "--window-smoke"], ["--exposure-transition-check", "--window-smoke"],
                 ["--streamed-sector-route-report", "--goal-pack"],
                 ["--streamed-sector-replay-capture"],
                 ["--streamed-sector-replay-capture", "a" * 40, "swift", "out"],
                 ["--streamed-sector-replay-capture", "a" * 40, "swift", "out", "--preview"],
                 ["--streamed-sector-replay-capture", "HEAD", "swift", "out", "--prepare"],
                 ["--streamed-sector-replay-capture", "a" * 40, "", "out", "--prepare"],
                 ["--streamed-sector-replay-preflight", "--window-smoke"],
                 ["--streamed-sector-replay-check", "a" * 40, "swift", "--sample"],
                 ["--streamed-sector-replay-check", "a" * 40, "swift", "--sample", "--paced"],
                 ["--streamed-sector-replay-check"], ["--streamed-sector-replay-check", "HEAD", "swift"],
                 ["--streamed-sector-replay-check", "a" * 40, "swift", "--window-smoke"],
                 ["--streamed-sector-route-report", "--goal-pack", "--window-smoke"],
                 ["--temporal-lab-check", "--window-smoke"], ["--temporal-lab-report", "--window-smoke"],
                 ["--temporal-residency-report", "--window-smoke"], ["--temporal-lab", "--hdr-resolve"],
                 ["--temporal-lab", "--fps"], ["--temporal-lab", "--fps", "121"],
                 ["--temporal-lab", "--fps", "30", "--fps", "120"],
                 ["--temporal-lab", "--record-presentation", "--window-smoke"],
                 ["--temporal-lab", "--record-presentation", "a", "--record-presentation", "b"],
                 ["--temporal-lab", "--current-only", "--current-only"],
                 ["--rig-clip-check", "--locomotion", "--window-smoke"],
                 ["--rig-clip-check", "--locomotion", "--walk-pack"],
                 ["--rig-clip-check", "--locomotion", "--course", "ramp", "--curb"],
                 ["--rig-lab", "--locomotion", "--course", "unknown"],
                 ["--rig-lab", "--locomotion", "--walk-pack", "--warm"],
                 ["--rig-clip-check", "--locomotion", "--export-walk", "--frames"],
                 ["--rig-lab", "--locomotion", "--frames"],
                 ["--rig-lab", "--locomotion", "--slow", "--slow"],
                 ["--rig-clip-check", "--locomotion", "--unknown"],
                 ["--residential-front-frames", "extra"], ["--residential-temporal-check", "--4k"],
                 ["--residential-light-reference", "extra"],
                 ["--residential-lab", "--record"], ["--residential-lab", "--restore", ""],
                 ["--residential-lab", "--local-light-shadows", "--record", "unused"],
                 ["--residential-check", "--4k", "--4k"], ["--residential-lab", "--4k"],
                 ["--unexpected"]]
        for arguments in cases:
            with self.subTest(arguments=arguments):
                result = subprocess.run([str(DEMO), *arguments], capture_output=True, text=True, timeout=5)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Usage: aegis-demo", result.stderr)


if __name__ == "__main__":
    unittest.main()
