import contextlib
import copy
from datetime import timedelta
import io
import json
import os
from pathlib import Path
import runpy
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

bridge = runpy.run_path(str(Path(__file__).with_name("qualification-report.py")))
lab = bridge["LAB"]
encode, digest = lab["encode"], lab["digest"]
engine = "1" * 40
binary = "b" * 64


def row(name, status):
    item = lab["CATALOG"][name]
    return dict(id=name, status=status, workloadSHA256=digest(encode(item)), command=item["command"])


def fixture(records, status="incomplete", revision=engine):
    return encode(dict(schemaVersion=1, evidenceScope="synthetic", checkoutRevision=revision,
                       device=dict(os="test", architecture="arm64", chip="test"),
                       catalogSHA256=digest(encode(lab["CATALOG"])), status=status, scenarios=records))


def recovery_record():
    workload = lab["CATALOG"]["recovery"]
    result = [
        dict(complete=False, distanceMeters=1.0, residentSectors=2, sector=0),
        dict(complete=False, distanceMeters=16.0, residentSectors=2, sector=1),
        dict(complete=True, distanceMeters=18.0, residentSectors=2, sector=2),
        dict(complete=True, distanceMeters=8.01, residentSectors=2, sector=1),
        dict(complete=False, distanceMeters=1.0, residentSectors=2, sector=0),
    ]
    record = dict(id="recovery", status="passed", workloadSHA256=digest(encode(workload)),
                  command=workload["command"], seed=None, input=workload["input"],
                  binarySHA256=binary, repeatExact=True, result=result,
                  resultSHA256=digest(encode(result)), elapsedMS=1.0)
    return record


class BridgeTests(unittest.TestCase):
    def test_weather_rechecks_control_even_with_recomputed_digest(self):
        images = dict(clear="1"*64, control="2"*64, storm="3"*64)
        good = dict(pngSHA256=images, width=960, height=540)

        def receipt(result):
            record = dict(row("weather", "passed"), binarySHA256=binary, elapsedMS=4,
                          result=result, resultSHA256=digest(encode(result)))
            return fixture([record], "passed")

        for bad in (None, dict(good, width=480), dict(good, pngSHA256={}),
                    dict(good, pngSHA256=dict(images, clear="invalid")),
                    dict(good, pngSHA256=dict(images, storm=images["control"]))):
            with self.assertRaises(ValueError):
                bridge["report"](receipt(bad), engine, binary)
            with self.assertRaises(ValueError):
                lab["compare"](json.loads(receipt(bad)), json.loads(receipt(good)))
        report = bridge["report"](receipt(good), engine, binary)
        self.assertEqual(next(r for r in report["rows"] if r["id"] == "weather")["lab"],
                         "diagnostic-only")

    def test_cli_generates_lab_report_outside_inventory_mode(self):
        root = Path(bridge["ROOT"])
        script = Path(__file__).with_name("qualification-report.py")
        revision = subprocess.run(["git", "rev-parse", "HEAD"], cwd=root, check=True,
                                  capture_output=True, text=True).stdout.strip()
        record = recovery_record()
        with tempfile.TemporaryDirectory(prefix="aegis-qualification-report-") as directory:
            receipt = Path(directory) / "lab.json"
            receipt.write_bytes(fixture([record], status="passed", revision=revision))
            # A caller's unrelated Git environment must not redirect the lab pin.
            env = dict(os.environ, GIT_DIR=str(Path(directory) / "absent"))
            completed = subprocess.run([sys.executable, str(script), str(receipt),
                                        "--binary-sha256", binary], cwd=root, env=env,
                                       capture_output=True, text=True)
        self.assertEqual(completed.returncode, 0, completed.stdout + completed.stderr)
        output = json.loads(completed.stdout)
        recovery = next(row for row in output["rows"] if row["id"] == "recovery")
        self.assertEqual(recovery["lab"], "diagnostic-only")
        self.assertEqual(recovery["consumer"], "missing")
        self.assertEqual(output["performance"], "unsupported")
        self.assertFalse(output["promotion"])

    def test_cli_usage_does_not_echo_unknown_arguments(self):
        script = Path(__file__).with_name("qualification-report.py")
        for options in (["--inventory"], ["lab", "--binary-sha256", binary]):
            result = subprocess.run([sys.executable, str(script), *options, "--unknown=/private/file"],
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 2)
            self.assertEqual(result.stdout, "")
            self.assertIn("--help", result.stderr)
            self.assertNotIn("private", result.stderr)

    def test_checkout_timeout_only_reports_known_phases(self):
        for phase in ("launch", "output", "exit", "/private/path"):
            output = io.StringIO()
            with patch.object(sys, "argv", ["report", "lab", "--binary-sha256", binary]), \
                 patch.dict(lab, checkout_revision=Mock(side_effect=lab["CaptureTimeout"](phase))), \
                 contextlib.redirect_stdout(output):
                self.assertEqual(bridge["main"](), 2)
            expected = dict(schemaVersion=1, status="rejected", check="checkout-timeout")
            if phase != "/private/path":
                expected["phase"] = phase
            self.assertEqual(json.loads(output.getvalue()), expected)

    def test_checkout_output_timeout_discloses_only_boolean_observations(self):
        for phase, exited, received in [("output", True, False), ("output", False, True),
                                        ("exit", False, True), ("output", "/private/file", 1)]:
            error = lab["CaptureTimeout"](phase, child_exited=exited, received_output=received)
            output = io.StringIO()
            with patch.object(sys, "argv", ["report", "lab", "--binary-sha256", binary]), \
                 patch.dict(lab, checkout_revision=Mock(side_effect=error)), contextlib.redirect_stdout(output):
                self.assertEqual(bridge["main"](), 2)
            expected = dict(schemaVersion=1, status="rejected", check="checkout-timeout", phase=phase)
            if phase == "output" and type(exited) is bool:
                expected.update(childExited=exited, receivedOutput=received)
            self.assertEqual(json.loads(output.getvalue()), expected)

    def test_cli_rejects_without_exposing_input_or_exception(self):
        for failure, stage in [(TimeoutError("private"), "checkout-timeout"),
                               (ValueError("private"), "checkout"),
                               (None, "lab-file")]:
            with self.subTest(stage=stage), tempfile.TemporaryDirectory() as directory:
                output = io.StringIO()
                with patch.object(sys, "argv", ["report", str(Path(directory) / "private"),
                                               "--binary-sha256", binary]), \
                     patch.dict(lab, checkout_revision=Mock(side_effect=failure, return_value=engine)), \
                     contextlib.redirect_stdout(output):
                    self.assertEqual(bridge["main"](), 2)
                self.assertEqual(json.loads(output.getvalue()), dict(
                    schemaVersion=1, status="rejected", check=stage))

    def test_release_preflight_requires_one_pinned_set(self):
        report = dict(engineRevision="a"*40, consumerRevision="b"*40, rows=[
            dict(id="a", receipt="match", lowerLevelDependencies=[]),
            dict(id="b", receipt="different-pins", releaseSHA256="c"*64,
                 packageSHA256="d"*64, hardwareByTier={"mac": "e"*64}, lowerLevelDependencies=["c"]),
            dict(id="c", receipt="absent", lowerLevelDependencies=[])])
        check = bridge["release_preflight"]
        rows = check(report, ["b", "a", "c"])
        self.assertEqual([r["gaps"] for r in rows], [
            ["different-pins", "dependency-below-level-three"],
            ["missing-release-dossier"], ["absent", "missing-release-dossier"]])
        with patch.dict(report["rows"][1], dossierVersion=1):
            self.assertIn("unbound-runtime-receipts", check(report, ["b"])[0]["gaps"])
        for names in ([], ["unknown"], ["b", "b"]):
            with self.assertRaises(ValueError):
                check(report, names)
        with self.assertRaises(ValueError):
            check(dict(report, engineRevision=None), ["a"])

    def test_offline_receipts_cannot_use_runtime_release_dossiers(self):
        doc, error = bridge["VALIDATOR"]["load_registry"]()
        self.assertIsNone(error)
        offline = next(c for c in doc["capabilities"]
                       if c.get("qualification", {}).get("workload", {}).get("kind") == "offline_tool")
        q = offline["qualification"]
        report = bridge["inventory"](doc, q["engineRevision"], q["consumer"]["revision"])
        keys = [offline["id"]]
        result = bridge["release_preflight"](report, keys)
        self.assertIn("missing-offline-release-dossier", result[0]["gaps"])
        self.assertNotIn("missing-release-dossier", result[0]["gaps"])
        self.assertNotIn("different-pins", result[0]["gaps"])
        report["releasePreflight"] = result
        self.assertTrue(any("missing-offline-release-dossier" in line
                            for line in bridge["inventory_table"](report)))

    def test_offline_preflight_separates_packages_hosts_and_runtime(self):
        rows = [dict(id=n, receipt="match", releaseSHA256=n*64, packageSHA256="f"*64,
                     workload={"kind": "offline_tool"}, offlineHostSHA256="e"*64,
                     lowerLevelDependencies=[]) for n in "ab"]
        report = dict(engineRevision="a"*40, consumerRevision="b"*40, rows=rows)
        def gaps():
            return bridge["release_preflight"](report, ["a", "b"])[0]["gaps"]
        self.assertEqual(gaps(), [])
        with patch.dict(rows[1], offlineHostSHA256="a"*64, packageSHA256="b"*64):
            self.assertEqual(gaps(), ["different-release-packages", "different-offline-hosts"])
        with patch.dict(rows[1], workload={"kind": "runtime"}, hardwareByTier={"mac": "e"*64}):
            self.assertEqual(gaps(), ["mixed-release-workloads"])

    def test_release_set_needs_one_package_and_common_tier_report(self):
        rows = [dict(id=n, receipt="match", releaseSHA256=n*64, packageSHA256="f"*64,
                     hardwareByTier={k: k*64 for k in tiers}, lowerLevelDependencies=[])
                for n, tiers in zip("abc", ("ab", "bc", "ac"))]
        report = dict(engineRevision="a"*40, consumerRevision="b"*40, rows=rows)
        check = bridge["release_preflight"]
        self.assertEqual([r["gaps"] for r in check(report, ["a", "b", "c"])],
                         [["no-common-hardware-report"]] * 3)
        rows[2]["hardwareByTier"]["b"] = "d"*64
        self.assertTrue(all(r["gaps"] for r in check(report, ["a", "b", "c"])))
        rows[2]["packageSHA256"] = "e"*64
        self.assertEqual(check(report, ["a", "b", "c"])[0]["gaps"],
                         ["different-release-packages", "no-common-hardware-report"])
        self.assertFalse(any(r["gaps"] for r in check(report, ["a", "b"])))
        rows[2]["hardwareByTier"]["b"] = "b"*64
        self.assertEqual(check(report, ["c", "b"])[0]["gaps"], ["different-release-packages"])
        rows[2]["packageSHA256"] = "f"*64
        self.assertFalse(any(r["gaps"] for r in check(report, ["a", "b", "c"])))

    def test_roadmap_cli_expands_dependency_refresh_without_promotion(self):
        command = [sys.executable, "-B", str(Path(__file__).with_name("qualification-report.py")), "--roadmap"]
        def inspect(*paths):
            args = [arg for p in paths for arg in ("--changed", p)]
            return json.loads(subprocess.check_output(command + args))
        path = "Sources/Core/EngineRuntime.swift"
        result = inspect(path, path)
        self.assertFalse(result["promotion"])
        self.assertEqual(result["refresh"]["direct"], ["engine_lifecycle"])
        order = result["refresh"]["reviewOrder"]
        self.assertEqual(len(order), len(set(order)))
        self.assertLess(order.index("engine_lifecycle"), order.index("job_system"))
        self.assertLess(order.index("job_system"), order.index("generic_world_streaming"))
        self.assertNotIn("heightfield_normal", order)
        self.assertEqual(inspect()["refresh"]["reviewOrder"], [])
        unknown = inspect("unmapped.bin")
        self.assertEqual(unknown["refresh"]["unmappedPathCount"], 1)
        self.assertEqual(len(unknown["refresh"]["reviewOrder"]), sum(result["counts"].values()))
        shader = inspect("Shaders/Geometry/Street.metal")["refresh"]
        self.assertIn("pbr_materials_and_hdr", shader["direct"])
        self.assertTrue(shader["sharedInput"])
        self.assertIn("generic_scene_render_snapshots", shader["reviewOrder"])
        self.assertIn("temporal_reconstruction_and_metalfx", shader["reviewOrder"])
        self.assertEqual(inspect("Package.swift")["refresh"]["reviewOrder"], shader["reviewOrder"])
        self.assertTrue(all("maturityLevel" not in family for family in result["families"]))
        self.assertIn("runtime_reliability", subprocess.check_output(command + ["--table"], text=True))
        for values in (["../secret"], ["/secret"], ["x"] * 129):
            result = subprocess.run(command + [a for p in values for a in ("--changed", p)],
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 2)
            self.assertNotIn("secret", result.stdout + result.stderr)

    def test_inventory_keeps_scopes_and_pin_pairs_separate(self):
        doc, error = bridge["VALIDATOR"]["load_registry"]()
        self.assertIsNone(error)
        item = next(c for c in doc["capabilities"] if c["maturityLevel"] == 3)
        q = item["qualification"]
        pins = (q["engineRevision"], q["consumer"]["revision"])
        report = bridge["inventory"](doc, *pins)
        self.assertFalse(report["promotion"])
        self.assertEqual(sum(report["counts"].values()), len(doc["capabilities"]))
        self.assertEqual([r["id"] for r in report["rows"]], [c["id"] for c in doc["capabilities"]])
        below = {c["id"] for c in doc["capabilities"] if c["maturityLevel"] < 3}
        for row, cap in zip(report["rows"], doc["capabilities"]):
            self.assertEqual(row["lowerLevelDependencies"], [d for d in cap["dependencies"] if d in below])
            if cap["maturityLevel"] < 3:
                self.assertEqual(row["receipt"], "absent")
                self.assertNotIn("runSHA256", row)
                continue
            receipt = cap["qualification"]
            self.assertEqual(row["receipt"] == "match",
                             (receipt["engineRevision"], receipt["consumer"]["revision"]) == pins)
            self.assertEqual(row["scope"], receipt["supportedScope"])
            self.assertEqual(row["exclusions"], receipt["exclusions"])
            roles = {"runtime_run", "offline_run"}
            self.assertCountEqual(row["runSHA256"], [r["sha256"] for r in receipt["evidence"]
                                                     if r["role"] in roles])
        for index in (0, 1):
            changed = list(pins)
            changed[index] = ("1" if pins[index][0] == "0" else "0") + pins[index][1:]
            altered = bridge["inventory"](doc, *changed)
            match = next(r for r in altered["rows"] if r["id"] == item["id"])
            self.assertEqual(match["receipt"], "different-pins")
            self.assertEqual(match["mismatchedPins"], [["engine"], ["consumer"]][index])
        both = bridge["inventory"](doc, "a"*40, "b"*40)
        row = next(r for r in both["rows"] if r["id"] == item["id"])
        self.assertEqual(row["mismatchedPins"], ["engine", "consumer"])
        both["releasePreflight"] = bridge["release_preflight"](both, [item["id"]])
        table = list(bridge["inventory_table"](both))
        self.assertIn("different-pins | engine, consumer | different-pins", next(
            line for line in table if line.startswith(item["id"] + " |")))
        self.assertTrue(any(line.endswith(" | unchecked") for line in table))
        for bad in ((None, pins[1]), (pins[0], None), ("HEAD", pins[1])):
            with self.assertRaises(ValueError):
                bridge["inventory"](doc, *bad)
        del q["review"]
        with self.assertRaises(ValueError):
            bridge["inventory"](doc, *pins)

    def test_outcomes_and_bounds(self):
        cases = [row("recovery", "failed"), row("vehicles", "blocked"), row("weather", "unsupported")]
        result = bridge["report"](fixture(cases), engine, binary)
        values = {r["id"]: r["lab"] for r in result["rows"]}
        self.assertEqual([values[x] for x in ("temporal", "recovery", "vehicles", "weather")],
                         ["missing", "fail", "skipped", "unsupported"])
        for data in (fixture(cases * 2), fixture(cases, "passed"), b" " * 65537 + fixture(cases)):
            with self.assertRaises(ValueError):
                bridge["report"](data, engine, binary)

    def test_workload_timeout_remains_failed_and_redacted(self):
        legacy = row("recovery", "timed_out")
        for record in (legacy, dict(legacy, timeoutPhase="exit")):
            result = bridge["report"](fixture([record]), engine, binary)
            item = next(r for r in result["rows"] if r["id"] == "recovery")
            self.assertEqual((item["lab"], item["reason"]), ("fail", "timeout"))
            self.assertEqual(item.get("timeoutPhase"), record.get("timeoutPhase"))
        for bad in (dict(legacy, timeoutPhase="/private/path"),
                    dict(legacy, status="failed", timeoutPhase="exit")):
            with self.assertRaises(ValueError):
                bridge["report"](fixture([bad]), engine, binary)

    def test_mixed_products(self):
        record = dict(row("materials", "passed"), binarySHA256=binary, elapsedMS=3,
                      result={}, resultSHA256=digest(encode({})))
        data = fixture([record], "passed")
        for expected, status in [(binary, "diagnostic-only"), (None, "unsupported")]:
            matrix = bridge["report"](data, engine, binary, benchmark=expected)
            self.assertEqual(next(x for x in matrix["rows"] if x["id"] == "materials")["lab"], status)
        with self.assertRaises(ValueError):
            bridge["report"](data, engine, binary, benchmark="c" * 64)

    def test_consumer_contract(self):
        helper = runpy.run_path(str(Path(__file__).with_name("test-capabilities.py")))
        cap = bridge["CAPABILITY"]
        q = helper["synthetic_qualification"](cap)
        q["workload"]["id"] = bridge["WORKLOAD"]["id"]
        t = q["tierResults"][0]
        capture = encode(dict(engine=engine, consumer="2"*40, scope=q["supportedScope"],
                              budget=q["acceptanceBudgets"], hardware=t["hardwareReport"]["report"],
                              capturedAtUTC=t["capturedAtUTC"]))
        t["runEvidenceSha256"] = digest(capture)
        t.pop("resultSha256")
        t["resultSha256"] = helper["canonical_digest"](t)
        for evidence in q["evidence"]:
            if "workloadId" in evidence:
                evidence["workloadId"] = q["workload"]["id"]
            if evidence["role"] == "runtime_run":
                evidence.update(sha256=digest(capture), resultSha256=t["resultSha256"])
        entry = dict(id=cap, maturityLevel=3, qualification=q)
        data = encode(entry)
        args = [data, capture, engine, "2"*40, q["acceptanceBudgets"]["sha256"], digest(data)]
        game = bridge["consumer"](*args)
        self.assertEqual(game["consumer"], "pass")
        combined = bridge["report"](fixture([recovery_record()], "passed"), engine, binary, game)
        static = next(r for r in combined["rows"] if r["id"] == game["id"])
        self.assertEqual(static["consumerResultSHA256"], t["resultSha256"])
        self.assertNotIn("labResultSHA256", static)
        for index in range(1, 6):
            bad = args.copy()
            bad[index] = capture + b" " if index == 1 else "3" * len(args[index])
            with self.assertRaises(ValueError):
                bridge["consumer"](*bad)
        del q["review"]
        args[0] = encode(entry)
        args[-1] = digest(args[0])
        with self.assertRaises(ValueError):
            bridge["consumer"](*args)


    def test_mapped_consumer_keeps_lab_and_scope_separate(self):
        helper = runpy.run_path(str(Path(__file__).with_name("test-capabilities.py")))
        name = "recovery"
        catalog = lab["CATALOG"][name]
        q = helper["synthetic_qualification"](catalog["capability"])
        q["workload"].update(lab["consumer_gate"](name))
        t = q["tierResults"][0]
        capture = dict(engine=engine, consumer="2"*40, scope=q["supportedScope"],
                       budget=q["acceptanceBudgets"], hardware=t["hardwareReport"]["report"],
                       capturedAtUTC=t["capturedAtUTC"], workload=q["workload"],
                       tier=t["tier"], outputMode=t["outputMode"])
        payload = encode(capture)
        t["runEvidenceSha256"] = digest(payload)
        t.pop("resultSha256")
        t["resultSha256"] = helper["canonical_digest"](t)
        for evidence in q["evidence"]:
            if "workloadId" in evidence:
                evidence.update(workloadId=q["workload"]["id"], workloadVersion=q["workload"]["version"])
            if evidence["role"] == "runtime_run":
                evidence.update(sha256=digest(payload), resultSha256=t["resultSha256"])
        entry = encode(dict(id=catalog["capability"], maturityLevel=3, qualification=q))
        args = (entry, payload, engine, "2"*40, q["acceptanceBudgets"]["sha256"], digest(entry))
        candidate = bridge["consumer"](*args, scenario=name)
        report = bridge["report"](fixture([row(name, "failed")]), engine, binary,
                                  mapped_games=[candidate])
        result = next(item for item in report["rows"] if item["id"] == name)
        self.assertEqual((result["lab"], result["consumer"]), ("fail", "pass"))
        self.assertEqual(result["workloadId"], q["workload"]["id"])
        self.assertEqual(result["entrySHA256"], digest(entry))
        self.assertEqual(result["consumerResultSHA256"], t["resultSha256"])
        self.assertNotIn("labResultSHA256", result)
        passed = recovery_record()
        self.assertNotEqual(passed["resultSHA256"], t["resultSha256"])
        for pin in (binary, None):
            combined = bridge["report"](fixture([passed], "passed"), engine, pin, mapped_games=[candidate])
            joined = next(r for r in combined["rows"] if r["id"] == name)
            self.assertEqual(joined["consumerResultSHA256"], t["resultSha256"])
            if pin:
                self.assertEqual(joined["labResultSHA256"], passed["resultSHA256"])
                self.assertEqual(joined["resultSHA256"], passed["resultSHA256"])
            else:
                self.assertEqual(joined["lab"], "unsupported")
                self.assertNotIn("labResultSHA256", joined)
                self.assertEqual(joined["resultSHA256"], t["resultSha256"])
        self.assertFalse(report["promotion"])
        self.assertEqual(report["performance"], "unsupported")
        self.assertTrue(all(item["consumer"] == "missing" for item in report["rows"]
                            if item["id"] != name))
        for other in ("temporal", "crossing", "unknown"):
            with self.assertRaises(ValueError):
                bridge["consumer"](*args, scenario=other)
        with self.assertRaises(ValueError):
            bridge["report"](fixture([row(name, "failed")]), engine, binary,
                             mapped_games=[candidate, candidate])
        for field, value in (("tier", "wrong"), ("outputMode", "wrong"),
                             ("workload", {"id": "unknown"})):
            altered = encode(dict(capture, **{field: value}))
            altered_q = copy.deepcopy(q)
            altered_tier = altered_q["tierResults"][0]
            altered_tier["runEvidenceSha256"] = digest(altered)
            altered_tier.pop("resultSha256")
            altered_tier["resultSha256"] = helper["canonical_digest"](altered_tier)
            for evidence in altered_q["evidence"]:
                if evidence["role"] == "runtime_run":
                    evidence.update(sha256=digest(altered), resultSha256=altered_tier["resultSha256"])
            altered_entry = encode(dict(id=catalog["capability"], maturityLevel=3, qualification=altered_q))
            with self.assertRaisesRegex(ValueError, "capture workload or tier mismatch"):
                bridge["consumer"](altered_entry, altered, engine, "2"*40,
                                   altered_q["acceptanceBudgets"]["sha256"], digest(altered_entry), scenario=name)

    def test_diagnostic_mapped_receipts_keep_other_lab_rows_and_reject(self):
        name = "recovery"
        data = fixture([row(name, "failed")])
        with tempfile.TemporaryDirectory(prefix="aegis-rejected-mapped-") as directory:
            path = Path(directory) / "lab.json"
            path.write_bytes(data)
            command = ["report", str(path), "--binary-sha256", binary,
                       "--diagnose-mapped-consumers", "--mapped-consumer", name,
                       str(Path(directory) / "missing-entry"), str(Path(directory) / "capture"),
                       "2"*40, "3"*64, "4"*64]
            output = io.StringIO()
            with patch.object(sys, "argv", command), patch.dict(lab, checkout_revision=Mock(return_value=engine)), \
                 contextlib.redirect_stdout(output):
                self.assertEqual(bridge["main"](), 2)
            report = json.loads(output.getvalue())
            selected = next(row for row in report["rows"] if row["id"] == name)
            self.assertEqual((selected["lab"], selected["consumer"], selected["consumerReason"]),
                             ("fail", "rejected", "receipt-unavailable"))
            self.assertNotIn("entrySHA256", selected)
            self.assertNotIn(directory, output.getvalue())
            self.assertFalse(report["promotion"])
            self.assertTrue(any(row["consumer"] == "missing" for row in report["rows"]))
            command.remove("--diagnose-mapped-consumers")
            output = io.StringIO()
            with patch.object(sys, "argv", command), patch.dict(lab, checkout_revision=Mock(return_value=engine)), \
                 contextlib.redirect_stdout(output):
                self.assertEqual(bridge["main"](), 2)
            self.assertEqual(json.loads(output.getvalue()),
                             dict(schemaVersion=1, status="rejected", check="mapped-consumer"))

    def test_mapped_cli_rejects_duplicate_scenario_before_opening_paths(self):
        command = ["report", "lab", "--binary-sha256", binary]
        for _ in range(2):
            command += ["--mapped-consumer", "recovery", "/private/missing", "/private/capture",
                        "2"*40, "3"*64, "4"*64]
        output = io.StringIO()
        with patch.object(sys, "argv", command), patch.dict(lab, checkout_revision=Mock(return_value=engine)), \
             contextlib.redirect_stdout(output):
            self.assertEqual(bridge["main"](), 2)
        self.assertEqual(json.loads(output.getvalue()),
                         dict(schemaVersion=1, status="rejected", check="mapped-consumer"))


class RuntimeAuditTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.folder = tempfile.TemporaryDirectory(prefix="aegis-runtime-audit-")
        cls.root = Path(cls.folder.name)
        document, error = bridge["VALIDATOR"]["load_registry"]()
        assert error is None
        cls.entry = next(item for item in document["capabilities"]
                         if item.get("maturityLevel") == 3
                         and item.get("qualification", {}).get("workload", {}).get("kind") == "runtime"
                         and len(item["qualification"]["requiredTiers"]) == 1)
        cls.q = cls.entry["qualification"]
        cls.tier = cls.q["requiredTiers"][0]
        cls.hardware = cls.q["tierResults"][0]["hardwareReport"]["sha256"]
        cls.profile = cls.root / "profile.json"
        cls.profile.write_bytes(encode(dict(schemaVersion=1, framesPerLap=2, minimumFPS=1.5,
                                            peakResidentBytes=2000, growthBytes=10, p99FrameMS=600)))
        cls.profile_hash = digest(cls.profile.read_bytes())
        cls.traces = []
        for number, duration in enumerate((1800, 1800, 7200)):
            path = cls.root / f"trace{number}"
            with path.open("w") as stream:
                for lap in range(duration + 1):
                    first = 1 + number * 20000 + lap
                    stream.write(json.dumps(dict(lap=lap + 1, timestamps=[first, first + 0.5],
                                                 residentBytes=700, gpuBytes=900)) + "\n")
            cls.traces.append(path)
        cls.package = digest(b"synthetic package")
        controls = {key: dict(result="passed", sha256=digest(key.encode()))
                    for key in bridge["VALIDATOR"]["RELEASE_CONTROLS"]}
        reviewed = bridge["VALIDATOR"]["_parse_qualification_utc_timestamp"](cls.q["review"]["reviewedAtUTC"])
        base = (reviewed + timedelta(days=1)).replace(hour=0, minute=0, second=0, microsecond=0)
        utc = lambda instant: instant.strftime("%Y-%m-%dT%H:%M:%SZ")
        sessions = [dict(startUTC=utc(base + timedelta(hours=i)), endUTC=utc(base + timedelta(hours=j)),
                         result="passed", captureSHA256=digest(path.read_bytes()), p99FrameMS=500,
                         peakResidentBytes=1000, growthBytes=0)
                    for path, (i, j) in zip(cls.traces, ((0, 1), (1, 2), (2, 5)))]
        cls.dossier = dict(schemaVersion=1, qualificationSHA256=bridge["VALIDATOR"]["_canonical_sha256"](cls.q),
                           packageSHA256=cls.package, reviewer="Synthetic reviewer", decision="approved",
                           reviewedAtUTC=utc(base + timedelta(days=1)), tiers={cls.tier: dict(
                               hardwareSHA256=cls.hardware, controls=controls,
                               limits=dict(frozenAtUTC=utc(base - timedelta(hours=1)), p99FrameMS=600,
                                           peakResidentBytes=2000, growthBytes=10), sessions=sessions)})

    @classmethod
    def tearDownClass(cls):
        cls.folder.cleanup()

    def setUp(self):
        self.draft = copy.deepcopy(self.dossier)
        self.sessions = [(path, 1000) for path in self.traces]

    def audit(self, **overrides):
        args = dict(tier=self.tier, engine=self.q["engineRevision"], consumer_revision=self.q["consumer"]["revision"],
                    package=self.package, hardware=self.hardware,
                    reviewed=bridge["VALIDATOR"]["_canonical_sha256"](self.draft), profile_digest=self.profile_hash)
        args.update(overrides)
        return bridge["audit_runtime"](self.entry, encode(self.draft), self.profile, self.sessions, **args)

    def approve(self):
        self.draft.pop("approvalSHA256", None)
        self.draft["approvalSHA256"] = bridge["VALIDATOR"]["_canonical_sha256"](self.draft)

    def bind(self):
        tier = self.draft["tiers"][self.tier]
        self.draft.update(schemaVersion=3, reviewSHA256=digest(b"synthetic release review"))
        tier["profileSHA256"] = self.profile_hash
        fields = dict(schemaVersion=3, packageSHA256=self.draft["packageSHA256"],
                      qualificationSHA256=self.draft["qualificationSHA256"], tier=self.tier,
                      hardwareSHA256=self.hardware, profileSHA256=self.profile_hash, limits=tier["limits"])
        candidate = digest(encode(fields))
        for control in tier["controls"].values():
            control["candidateSHA256"] = candidate
        for index, (receipt, trace) in enumerate(zip(tier["sessions"], self.traces), 1):
            header = encode(dict(schemaVersion=1, candidateSHA256=candidate, session=index)) + b"\n"
            body = trace.read_bytes()
            path = self.root / f"bound-{index}.jsonl"
            path.write_bytes(header + body)
            self.sessions[index - 1] = (path, 1000)
            stamps = b"".join(struct.pack(">d", t) for line in body.splitlines() for t in json.loads(line)["timestamps"])
            receipt.update(captureSHA256=digest(header + body), frameTimesSHA256=digest(stamps),
                           candidateSHA256=candidate)
        self.approve()
        return candidate

    def test_bound_candidate_and_audit_cli(self):
        candidate = self.bind()
        script = [sys.executable, "-B", str(Path(__file__).with_name("qualification-report.py"))]
        common = [self.entry["id"], "--tier", self.tier, "--engine", self.q["engineRevision"],
                  "--consumer", self.q["consumer"]["revision"], "--package-sha256", self.package,
                  "--hardware-sha256", self.hardware, "--profile", str(self.profile)]

        def run(args, code):
            result = subprocess.run(script + args, capture_output=True, text=True)
            self.assertEqual(result.returncode, code, result.stdout + result.stderr)
            self.assertNotIn(str(self.root), result.stdout + result.stderr)
            report = json.loads(result.stdout)
            self.assertFalse(report["promotion"])
            return report

        freeze = self.draft["tiers"][self.tier]["limits"]["frozenAtUTC"]
        prepare = ["--runtime-candidate", *common, "--frozen-at", freeze]
        self.assertEqual(run(prepare, 0)["candidateSHA256"], candidate)
        run(prepare[:-1] + ["2026-02-30T00:00:00Z"], 2)
        run(["3"*40 if a == self.q["engineRevision"] else a for a in prepare], 1)
        path = self.root / "private-dossier.json"
        path.write_bytes(encode(self.draft))
        audit = ["--audit-runtime", *common, "--require-bound", "--dossier", str(path),
                 "--reviewed-sha256", digest(encode(self.draft)), "--profile-sha256", self.profile_hash]
        for trace, rss in self.sessions:
            audit.extend(["--session", str(trace), str(rss)])
        result = run(audit, 0)
        self.assertEqual(result["candidateSHA256"], candidate)
        self.assertEqual(result["dossierVersion"], 3)
        self.assertIn("hardware-identity", result["unverified"])
        self.assertIn("control-artifacts", result["unverified"])
        self.assertEqual(len(result["sessions"]), 3)
        run(audit[:-2] + [str(self.traces[2]), "1000"], 2)
        self.assertEqual(run(audit, 0)["status"], "consistent")

    def test_stale_runtime_receipts_rejected_even_after_renewing_approval(self):
        self.bind()
        tier = self.draft["tiers"][self.tier]
        session = tier["sessions"][0]
        control = tier["controls"]["restartReplay"]
        for obj, key, value in [
                (self.draft, "packageSHA256", "e"*64), (tier, "profileSHA256", "e"*64),
                (tier["limits"], "frozenAtUTC", session["startUTC"]),
                (tier["limits"], "growthBytes", 12), (tier["limits"], "peakResidentBytes", 2000.0),
                (session, "candidateSHA256", "a"*64), (control, "candidateSHA256", "a"*64),
                (session, "frameTimesSHA256", session["captureSHA256"]),
                (control, "sha256", self.package), (control, "sha256", self.profile_hash),
                (control, "sha256", tier["controls"]["apiCompatibility"]["sha256"]),
                (control, "sha256", self.q["evidence"][0]["sha256"]),
                (self.draft, "reviewSHA256", control["sha256"]),
                (self.draft, "reviewSHA256", session["captureSHA256"]),
                (self.draft, "schemaVersion", 1), (self.draft, "schemaVersion", 2),
                (tier, "profileSHA256", []), (tier, "unsupported", "value")]:
            with self.subTest(key=key, value=value), patch.dict(obj, {key: value}):
                self.approve()
                with self.assertRaisesRegex(bridge["AuditMismatch"], "dossier-contract"):
                    self.audit(package=self.draft["packageSHA256"])
        self.approve()
        for obj, key in [(self.draft, "reviewer"), (control, "sha256"), (session, "captureSHA256")]:
            with patch.dict(obj, {key: "d"*64}), self.assertRaisesRegex(bridge["AuditMismatch"], "dossier-contract"):
                self.audit()
        self.assertEqual(self.audit()["status"], "consistent")

    def test_trace_relabelling_does_not_establish_a_new_session(self):
        self.bind()
        tier = self.draft["tiers"][self.tier]
        first, second = tier["sessions"][:2]
        path = self.sessions[1][0]
        header = path.read_bytes().split(b"\n", 1)[0] + b"\n"
        copied = self.traces[0].read_bytes().replace(b'": ', b'":').replace(b'"gpuBytes":900', b'"gpuBytes":901')
        path.write_bytes(header + copied)
        second["captureSHA256"] = digest(path.read_bytes())
        self.approve()
        with self.assertRaisesRegex(bridge["AuditMismatch"], "frame-times"):
            self.audit()
        second["frameTimesSHA256"] = first["frameTimesSHA256"]
        self.approve()
        with self.assertRaisesRegex(bridge["AuditMismatch"], "dossier-contract"):
            self.audit()

    def test_canonical_candidate_must_be_reproducible_from_raw_profile(self):
        self.draft["tiers"][self.tier]["limits"]["p99FrameMS"] = 600.0
        self.bind()
        with self.assertRaisesRegex(bridge["AuditMismatch"], "frozen-candidate"):
            self.audit()

    def test_profile_and_original_trace_must_match_even_with_new_summary_receipts(self):
        self.bind()
        changed = self.root / "different-profile"
        changed.write_bytes(encode(dict(json.loads(self.profile.read_bytes()), minimumFPS=1.25)))
        with patch.object(self, "profile", changed), self.assertRaisesRegex(bridge["AuditMismatch"], "bound-profile"):
            self.audit(profile_digest=digest(changed.read_bytes()))
        original = self.sessions[0][0].read_bytes()
        self.draft["packageSHA256"] = "e"*64
        self.bind()
        self.sessions[0][0].write_bytes(original)
        self.draft["tiers"][self.tier]["sessions"][0]["captureSHA256"] = digest(original)
        self.approve()
        with self.assertRaisesRegex(ValueError, "invalid or incomplete session"):
            self.audit(package="e"*64)

    def test_three_real_synthetic_traces_and_cli(self):
        result = self.audit()
        self.assertEqual(result["status"], "consistent")
        self.assertFalse(result["promotion"])
        self.assertIn("package-identity", result["unverified"])
        self.assertIn("candidate-binding", result["unverified"])
        self.assertIsNone(result["candidateSHA256"])
        with self.assertRaisesRegex(bridge["AuditMismatch"], "unbound-runtime-receipts"):
            self.audit(require_bound=True)
        self.assertEqual(len(result["sessions"]), 3)
        dossier_path = self.root / "private-dossier.json"
        dossier_path.write_bytes(encode(self.draft))
        command = [sys.executable, str(Path(__file__).with_name("qualification-report.py")),
                   "--audit-runtime", self.entry["id"], "--tier", self.tier,
                   "--engine", self.q["engineRevision"], "--consumer", self.q["consumer"]["revision"],
                   "--package-sha256", self.package, "--hardware-sha256", self.hardware,
                   "--reviewed-sha256", bridge["VALIDATOR"]["_canonical_sha256"](self.draft),
                   "--profile-sha256", self.profile_hash, "--dossier", str(dossier_path),
                   "--profile", str(self.profile)]
        for path in self.traces:
            command.extend(("--session", str(path), "1000"))
        process = subprocess.run(command, capture_output=True, text=True)
        self.assertEqual(process.returncode, 0, process.stdout + process.stderr)
        self.assertEqual(json.loads(process.stdout)["status"], "consistent")
        self.assertNotIn(str(self.root), process.stdout)
        changed_rss = command.copy()
        changed_rss[-1] = "1001"
        failed = subprocess.run(changed_rss, capture_output=True, text=True)
        self.assertEqual(failed.returncode, 1)
        self.assertEqual(json.loads(failed.stdout)["check"], "measurements")
        reordered = command.copy()
        first, second = reordered.index(str(self.traces[0])), reordered.index(str(self.traces[1]))
        reordered[first], reordered[second] = reordered[second], reordered[first]
        failed = subprocess.run(reordered, capture_output=True, text=True)
        self.assertEqual(failed.returncode, 1)
        self.assertEqual(json.loads(failed.stdout)["check"], "capture")

    def test_pins_profile_budget_measurements_and_duplicate_captures_are_rejected(self):
        for change in (dict(engine="3"*40), dict(package="3"*64), dict(hardware="3"*64),
                       dict(reviewed="3"*64), dict(profile_digest="3"*64)):
            with self.subTest(change=change), self.assertRaises(bridge["AuditMismatch"]):
                self.audit(**change)
        tier = self.draft["tiers"][self.tier]
        tier["limits"]["p99FrameMS"] = 601
        with self.assertRaises(bridge["AuditMismatch"]):
            self.audit()
        tier["limits"]["p99FrameMS"] = 600
        tier["sessions"][0]["p99FrameMS"] = 501
        with self.assertRaises(bridge["AuditMismatch"]):
            self.audit()
        tier["sessions"][0]["p99FrameMS"] = 500
        tier["sessions"][1]["captureSHA256"] = tier["sessions"][0]["captureSHA256"]
        with self.assertRaises(bridge["AuditMismatch"]):
            self.audit()

    def test_invalid_session_count_rss_and_symlink(self):
        for sessions in (self.sessions[:2], self.sessions + self.sessions[:1], [(self.traces[0], 0)] * 3):
            self.sessions = sessions
            with self.assertRaises(ValueError):
                self.audit()
        link = self.root / "trace-link"
        link.symlink_to(self.traces[0])
        self.sessions = [(link, 1000), (self.traces[1], 1000), (self.traces[2], 1000)]
        with self.assertRaises(OSError):
            self.audit()
        fifo = self.root / "trace-fifo"
        os.mkfifo(fifo)
        self.sessions[0] = (fifo, 1000)
        with self.assertRaises(ValueError):
            self.audit()

    def test_changed_capture_failed_fps_and_short_pilot(self):
        changed = self.root / "changed-trace"
        changed.write_bytes(self.traces[0].read_bytes().replace(b'"gpuBytes": 900', b'"gpuBytes": 901', 1))
        self.sessions[0] = (changed, 1000)
        with self.assertRaisesRegex(bridge["AuditMismatch"], "capture"):
            self.audit()
        self.sessions[0] = (self.traces[0], 1000)
        profile = self.root / "strict-profile"
        data = json.loads(self.profile.read_bytes())
        data["minimumFPS"] = 2.1
        profile.write_bytes(encode(data))
        original = self.profile
        self.profile = profile
        try:
            with self.assertRaisesRegex(bridge["AuditMismatch"], "budget"):
                self.audit(profile_digest=digest(profile.read_bytes()))
        finally:
            self.profile = original
        pilot = self.root / "pilot"
        with self.traces[0].open() as source, pilot.open("w") as output:
            for _, line in zip(range(31), source):
                output.write(line)
        self.sessions[0] = (pilot, 1000)
        with self.assertRaises(ValueError):
            self.audit()

    def test_cli_redacts_missing_private_paths(self):
        missing = self.root / "private-missing-trace"
        dossier_path = self.root / "private-dossier.json"
        dossier_path.write_bytes(encode(self.draft))
        command = [sys.executable, str(Path(__file__).with_name("qualification-report.py")),
                   "--audit-runtime", self.entry["id"], "--tier", self.tier,
                   "--engine", self.q["engineRevision"], "--consumer", self.q["consumer"]["revision"],
                   "--package-sha256", self.package, "--hardware-sha256", self.hardware,
                   "--reviewed-sha256", bridge["VALIDATOR"]["_canonical_sha256"](self.draft),
                   "--profile-sha256", self.profile_hash, "--dossier", str(dossier_path),
                   "--profile", str(self.profile)]
        for path in (missing, self.traces[1], self.traces[2]):
            command.extend(("--session", str(path), "1000"))
        result = subprocess.run(command, capture_output=True, text=True)
        self.assertEqual(result.returncode, 2)
        self.assertEqual(json.loads(result.stdout)["status"], "rejected")
        self.assertNotIn("private", result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
