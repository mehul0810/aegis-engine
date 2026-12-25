#!/usr/bin/env python3
"""Regression tests for the AI-readable capability contract."""

from __future__ import annotations

import copy
import hashlib
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("validate_capabilities", ROOT / "Scripts/validate-capabilities.py")
assert SPEC is not None and SPEC.loader is not None
validator = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(validator)


def canonical_digest(value: dict) -> str:
    payload = json.dumps(value, ensure_ascii=False, allow_nan=False, sort_keys=True,
                         separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(payload).hexdigest()


def synthetic_qualification(capability_id: str, workload_kind: str = "runtime") -> dict:
    engine_revision = "1" * 40
    consumer_revision = "2" * 40
    workload_id = "synthetic_workload"
    workload_version = "1.0"
    gates = ["frame_budget", "quality_floor"]
    budget = {
        "id": "synthetic_budget_v1",
        "frozen": True,
        "frozenAtUTC": "2026-12-01T00:00:00Z",
        "gates": [
            {"id": "frame_budget", "criterion": "P95 frame time stays within budget.",
             "comparison": "lte", "threshold": 16.7, "unit": "ms"},
            {"id": "quality_floor", "criterion": "Image quality score stays above the floor.",
             "comparison": "gte", "threshold": 0.9, "unit": "score"},
        ],
    }
    budget["sha256"] = canonical_digest(budget)
    record = {
        "schemaVersion": 1,
        "capabilityId": capability_id,
        "supportedScope": "Synthetic test scope only.",
        "engineRevision": engine_revision,
        "consumer": {"id": "synthetic_consumer", "revision": consumer_revision},
        "workload": {
            "id": workload_id,
            "version": workload_version,
            "revision": consumer_revision,
            "kind": workload_kind,
        },
        "acceptanceBudgets": budget,
        "evidence": [
            {
                "id": "synthetic_engine_build",
                "role": "engine_build",
                "kind": "private_summary",
                "summary": "Synthetic engine build evidence.",
                "sha256": "a" * 64,
                "revision": engine_revision,
            },
            {
                "id": "synthetic_consumer_build",
                "role": "consumer_build",
                "kind": "private_summary",
                "summary": "Synthetic independent consumer evidence.",
                "sha256": "b" * 64,
                "revision": consumer_revision,
            },
            {
                "id": "synthetic_workload_evidence",
                "role": "workload",
                "kind": "private_summary",
                "summary": "Synthetic workload evidence.",
                "sha256": "c" * 64,
                "revision": consumer_revision,
                "workloadId": workload_id,
                "workloadVersion": workload_version,
            },
        ],
        "failureRecoveryChecks": [
            {
                "id": "synthetic_recovery",
                "failure": "A synthetic test condition is introduced.",
                "recovery": "The synthetic workload returns to its baseline.",
                "result": "passed",
            }
        ],
        "review": {
            "decision": "approved",
            "reviewer": "synthetic-reviewer",
            "reviewedAtUTC": "2026-12-04T00:00:00Z",
        },
        "exclusions": [],
    }
    if workload_kind == "runtime":
        report = {
            "schemaVersion": 1,
            "macOSVersion": "15.0.0",
            "activeLogicalCPUCount": 8,
            "physicalMemoryBytes": 16 * 1024**3,
            "thermalState": "nominal",
            "gpu": {
                "name": "Synthetic GPU",
                "maximumBufferBytes": 1_073_741_824,
                "recommendedWorkingSetBytes": 4_294_967_296,
                "unifiedMemory": True,
                "supportedFamilies": ["apple8"],
                "supportsRayTracingAPI": False,
                "supportsMetalFXSpatial": True,
                "supportsMetalFXTemporal": True,
            },
            "display": {
                "displayID": 1,
                "advertisedMaximumFPS": 60,
                "modeWidthPixels": 3840,
                "modeHeightPixels": 2160,
                "modeRefreshHz": 60.0,
            },
        }
        report_sha256 = canonical_digest(report)
        record["requiredTiers"] = ["synthetic_tier_a"]
        record["tierResults"] = [
            {
                "tier": "synthetic_tier_a",
                "testedHardware": "Synthetic physical host",
                "outputMode": "native",
                "capturedAtUTC": "2026-12-02T00:00:00Z",
                "runEvidenceSha256": "e" * 64,
                "result": "passed",
                "hardwareReport": {
                    "sha256": report_sha256,
                    "report": report,
                },
                "gateResults": [{"id": gate, "status": "passed"} for gate in gates],
                "measurements": [
                    {"id": "frame_budget", "value": 12.5, "unit": "ms"},
                    {"id": "quality_floor", "value": 0.95, "unit": "score"},
                ],
            }
        ]
        record["tierResults"][0]["resultSha256"] = canonical_digest(
            {key: value for key, value in record["tierResults"][0].items() if key != "resultSha256"}
        )
        record["evidence"].append(
            {
                "id": "synthetic_hardware_report",
                "role": "hardware_report",
                "kind": "private_summary",
                "summary": "Synthetic NativeHardwareReport schema v1.",
                "sha256": report_sha256,
                "tier": "synthetic_tier_a",
            }
        )
        record["evidence"].append(
            {
                "id": "synthetic_runtime_run",
                "role": "runtime_run",
                "kind": "private_summary",
                "summary": "Synthetic physical capture report for the declared synthetic tier and workload.",
                "sha256": "e" * 64,
                "tier": "synthetic_tier_a",
                "capturedAtUTC": "2026-12-02T00:00:00Z",
                "engineRevision": engine_revision,
                "consumerRevision": consumer_revision,
                "workloadId": workload_id,
                "workloadVersion": workload_version,
                "outputMode": "native",
                "resultSha256": record["tierResults"][0]["resultSha256"],
            }
        )
    else:
        record["offlineRun"] = {
            "physicalHost": {
                "modelIdentifier": "SyntheticMac1,1",
                "macOSVersion": "15.0.0",
                "architecture": "arm64",
                "activeLogicalCPUCount": 8,
                "physicalMemoryBytes": 16 * 1024**3,
            },
            "startedAtUTC": "2026-12-02T00:00:00Z",
            "completedAtUTC": "2026-12-02T00:00:42Z",
            "elapsedSeconds": 42.0,
            "peakMemoryBytes": 64 * 1024**2,
            "memoryInapplicableReason": None,
            "result": "passed",
            "runEvidenceSha256": "d" * 64,
            "resultSha256": "0" * 64,
            "gateResults": [{"id": gate, "status": "passed"} for gate in gates],
            "measurements": [
                {"id": "frame_budget", "value": 12.5, "unit": "ms"},
                {"id": "quality_floor", "value": 0.95, "unit": "score"},
            ],
        }
        record["offlineRun"]["resultSha256"] = canonical_digest(
            {key: value for key, value in record["offlineRun"].items() if key != "resultSha256"}
        )
        record["evidence"].append(
            {
                "id": "synthetic_offline_run",
                "role": "offline_run",
                "kind": "private_summary",
                "summary": "Synthetic offline tool run on a physical host.",
                "sha256": record["offlineRun"]["runEvidenceSha256"],
                "resultSha256": record["offlineRun"]["resultSha256"],
                "engineRevision": engine_revision,
                "consumerRevision": consumer_revision,
                "workloadId": workload_id,
                "workloadVersion": workload_version,
                "startedAtUTC": record["offlineRun"]["startedAtUTC"],
                "completedAtUTC": record["offlineRun"]["completedAtUTC"],
            }
        )
    return record


class CapabilityRegistryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        document, error = validator.load_registry()
        if error is not None:
            raise AssertionError(error)
        cls.document = document

    def test_repository_registry_and_evidence_are_valid(self) -> None:
        self.assertEqual(validator.validate_document(self.document), [])

    def test_v2_qualification_history_is_retained_across_refreshes(self):
        path = ROOT / "CAPABILITIES.json"
        self.assertEqual(hashlib.sha256(path.read_bytes()).hexdigest(),
                         "f9aba7c70072c2b8c42619ed9479d8075e8c980cd11901abf9ca3580e1a28b72")
        legacy, error = validator.load_registry(path)
        self.assertIsNone(error)
        for entry in legacy["capabilities"]:
            if "qualification" in entry:
                sha = canonical_digest(entry["qualification"])
                path = validator.INDEX.parent / "qualifications" / (sha + ".json")
                raw = validator._read_member(ROOT, path, validator.MAX_RECORD_BYTES)
                self.assertEqual(hashlib.sha256(raw).hexdigest(), sha)
                self.assertEqual(json.loads(raw), entry["qualification"])

    def test_v2_export_is_complete_or_refused(self):
        output = subprocess.run([sys.executable, "-B", validator.__file__, "--export-v2"], capture_output=True)
        expected = json.dumps(self.document, ensure_ascii=False, separators=(",", ":")).encode() + b"\n"
        if len(expected) <= validator.MAX_REGISTRY_BYTES:
            self.assertEqual(output.returncode, 0)
            self.assertEqual(output.stdout, expected)
        else:
            self.assertEqual(output.returncode, 1)
            self.assertEqual(output.stdout, b"")
        with patch.object(validator, "MAX_REGISTRY_BYTES", validator.REGISTRY.stat().st_size), \
             patch.object(sys, "argv", ["validator", "--export-v2"]), patch.object(sys, "stdout") as out, \
             patch.object(sys, "stderr") as err:
            self.assertEqual(validator.main(), 1)
            out.buffer.write.assert_not_called()
            self.assertIn("v2 compatibility limit", str(err.write.call_args_list))

    def test_index_fails_closed_and_recovers(self):
        entry = next(c for c in self.document["capabilities"] if "qualification" in c)
        record = entry["qualification"]
        digest = canonical_digest(record)
        raw = (validator.REGISTRY.parent / "qualifications" / (digest + ".json")).read_bytes()
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            index = root / validator.INDEX
            directory = index.parent / "qualifications"
            directory.mkdir(parents=True)
            path = directory / (digest + ".json")
            item = dict(id=entry["id"], maturityLevel=3, qualificationSHA256=digest)

            family = dict(id="scope", issues=[1], relatedCapabilities=[entry["id"]], nextGate="Review")

            def write(*items, families=None):
                index.write_text(json.dumps(dict(schemaVersion=3, capabilities=items,
                                                 families=[family] if families is None else families)))

            write(item)
            with self.assertRaises(FileNotFoundError):
                validator.load_index(root)
            for bad in (b"", raw + b" ", b"x" * (validator.MAX_RECORD_BYTES + 1)):
                path.write_bytes(bad)
                with self.assertRaises(ValueError):
                    validator.load_index(root)
            path.unlink()
            os.mkfifo(path)
            with self.assertRaises(ValueError):
                validator.load_index(root)
            path.unlink()
            outside = root / "other"
            outside.write_bytes(raw)
            path.symlink_to(outside)
            with self.assertRaises(OSError):
                validator.load_index(root)
            path.unlink()
            path.write_bytes(raw)
            directory.rename(root / "records")
            directory.symlink_to(root / "records")
            with self.assertRaises(OSError):
                validator.load_index(root)
            directory.unlink()
            (root / "records").rename(directory)
            for change in (dict(id="other"), dict(qualificationSHA256="../bad"),
                           dict(qualificationSHA256=None), dict(qualification=record), dict(maturityLevel=2)):
                write(dict(item, **change))
                with self.assertRaises(ValueError):
                    validator.load_index(root)
            write(item, item)
            with patch.object(validator, "MAX_RECORD_TOTAL_BYTES", 2 * len(raw) - 1):
                with self.assertRaises(ValueError):
                    validator.load_index(root)
            for bad in (b'{"id":1,"id":1}', b'{"n":NaN}', b'[' * 65 + b']' * 65, raw + b"\n"):
                sha = hashlib.sha256(bad).hexdigest()
                (directory / (sha + ".json")).write_bytes(bad)
                write(dict(item, qualificationSHA256=sha))
                with self.assertRaises(ValueError):
                    validator.load_index(root)
            for invalid in ([], [family, family], [dict(family, issues=[True])],
                            [dict(family, relatedCapabilities=["other"])], [dict(family, relatedCapabilities=[])]):
                write(item, families=invalid)
                with self.assertRaises(ValueError):
                    validator.load_index(root)
            write(item)
            restored, families = validator.load_index(root)
            self.assertEqual(families, [family])
            self.assertEqual(restored["capabilities"][0]["qualification"], record)

    def test_evidence_index_preserves_combined_path_limit_and_containment(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            path = root / validator.EVIDENCE_INDEX
            path.parent.mkdir(parents=True)
            (root / "proof").touch()
            for special in ("fifo", "link"):
                if special == "fifo":
                    os.mkfifo(path)
                else:
                    target = root / "untrusted"
                    target.write_text('{"scope":["proof"]}')
                    path.symlink_to(target)
                errors, paths = [], {}
                validator._validate_index({"scope": []}, root, errors, paths)
                self.assertTrue(errors)
                self.assertFalse(paths)
                path.unlink()
            def check(data: str) -> list[str]:
                path.write_text(data, encoding="utf-8")
                errors: list[str] = []
                validator._validate_index({"scope": ["proof"]}, root, errors)
                return errors

            self.assertEqual(check('{"scope":["proof"]}'), [])
            for invalid in ('{}', '{"scope":[]}', '{"scope":["../outside"]}',
                            '{"scope":["proof"],"scope":["proof"]}', '{"scope":["missing"]}',
                            json.dumps({"scope": [validator.EVIDENCE_INDEX]}),
                            json.dumps({"scope": ["proof"] * validator.MAX_EVIDENCE_PATHS}),
                            " " * (validator.MAX_REGISTRY_BYTES + 1)):
                self.assertTrue(check(invalid))

    def test_only_reviewed_scopes_have_qualification_records(self) -> None:
        reviewed = {
            "fixed_step_simulation_clock", "damped_response3", "static_mesh_and_material_pack",
            "camera_occluder_local_origin", "heightfield_normal",
            "rectangular_opening_diffuse_visibility", "queued_hdr_lighting_lookup",
            "platform_capability_detection", "engine_lifecycle", "bounded_checkpoint_store",
            "environment_simulation", "snapshot_atmosphere", "generic_world_streaming",
            "pbr_materials_and_hdr",
            "axis_aligned_interior_geometry",
            "bounded_metal_cube_array_upload",
            "external_game_consumer",
            "gameplay_sdk_and_audio",
            "gpu_visibility_and_lod",
            "hardware_adaptive_quality",
            "offline_static_gltf_compiler",
            "production_asset_pipeline",
            "production_physics",
            "large_world_position_math",
            "generic_scene_render_snapshots",
            "snapshot_working_set",
            "core_math",
            "render_graph_and_resource_lifetimes",
            "visual_quality_assurance",
            "heightfield_tiles",
            "directional_shadows",
            "qualified_technique_discovery_contract",
            "job_system",
            "entity_component_system",
            "material_registry_and_multi_material_assets",
            "diffuse_image_based_lighting",
            "snapshot_local_lights",
            "raw_rgba8_raster",
            "resource_accounting_and_residency",
            "rigid_motion_vectors",
            "screen_space_contact_occlusion",
            "skeletal_animation_runtime",
            "specular_image_lighting_and_reflections",
            "temporal_reconstruction_and_metalfx",
        }
        entries = self.document["capabilities"]
        self.assertEqual({e["id"] for e in entries if e["maturityLevel"] >= 3}, reviewed)
        self.assertEqual({e["id"] for e in entries if "qualification" in e}, reviewed)
        for entry in entries:
            if entry["id"] not in reviewed:
                self.assertIn(entry["maturityLevel"], {0, 1, 2})

    def test_levels_zero_through_two_ignore_an_additive_qualification_field(self) -> None:
        candidate = copy.deepcopy(self.document)
        candidate["capabilities"][0]["qualification"] = {"unsupported": "ignored below Level 3"}
        self.assertEqual(validator.validate_document(candidate), validator.validate_document(self.document))

    def _level_three_candidate(self, workload_kind: str = "runtime") -> tuple[dict, dict]:
        candidate = copy.deepcopy(self.document)
        capability_id = ("synthetic_offline_qualification" if workload_kind == "offline_tool"
                         else "synthetic_level_three_qualification")
        capability = {
            "id": capability_id,
            "area": "tests",
            "summary": "Synthetic capability fixture used only to validate qualification records.",
            "limitations": "This in-memory fixture is not evidence about repository capabilities.",
            "evidence": ["Scripts/test-capabilities.py"],
            "maturityLevel": 3,
            "maturity": "production_validated",
            "dependencies": [],
            "qualification": synthetic_qualification(capability_id, workload_kind),
        }
        candidate["capabilities"].append(capability)
        return candidate, capability["qualification"]

    def test_two_field_level_three_promotion_is_rejected(self) -> None:
        candidate = copy.deepcopy(self.document)
        # Strip any existing evidence so this remains a negative control
        # even when a previously experimental capability earns a receipt.
        for capability in candidate["capabilities"]:
            capability.pop("qualification", None)
            capability.update(maturityLevel=3, maturity="production_validated")
        errors = validator.validate_document(candidate)
        for capability in candidate["capabilities"]:
            field = f"capabilities.{capability['id']}.qualification:"
            self.assertTrue(any(error.startswith(field) for error in errors), field)

    def test_complete_synthetic_level_three_qualification_is_accepted(self) -> None:
        candidate, _ = self._level_three_candidate()
        self.assertEqual(validator.validate_document(candidate), [])

    def test_level_three_rejects_an_unsupported_qualification_version(self) -> None:
        candidate, qualification = self._level_three_candidate()
        qualification["schemaVersion"] = 2
        errors = validator.validate_document(candidate)
        self.assertTrue(any("qualification.schemaVersion: expected qualification schema version 1" in error
                            for error in errors))

    def test_frozen_budget_thresholds_are_digest_bound(self) -> None:
        candidate, qualification = self._level_three_candidate()
        qualification["acceptanceBudgets"]["gates"][0]["threshold"] = 17.0
        errors = validator.validate_document(candidate)
        self.assertTrue(any("canonical frozen budget record" in error for error in errors))

    def test_measured_results_must_meet_the_frozen_threshold(self) -> None:
        candidate, qualification = self._level_three_candidate()
        qualification["tierResults"][0]["measurements"][0]["value"] = 20.0
        errors = validator.validate_document(candidate)
        self.assertTrue(any("misses its frozen threshold" in error for error in errors))

    def test_hardware_report_digest_binds_its_canonical_snapshot(self) -> None:
        candidate, qualification = self._level_three_candidate()
        report = qualification["tierResults"][0]["hardwareReport"]["report"]
        report["gpu"]["name"] = "Different synthetic GPU"
        errors = validator.validate_document(candidate)
        self.assertTrue(any("does not match the canonical NativeHardwareReport" in error
                            for error in errors))

    def test_optional_native_display_fields_may_be_omitted(self) -> None:
        candidate, qualification = self._level_three_candidate()
        hardware = qualification["tierResults"][0]["hardwareReport"]
        hardware["report"]["display"] = {"modeWidthPixels": 3840}
        hardware["sha256"] = canonical_digest(hardware["report"])
        evidence = next(item for item in qualification["evidence"] if item["role"] == "hardware_report")
        evidence["sha256"] = hardware["sha256"]
        tier = qualification["tierResults"][0]
        tier["resultSha256"] = canonical_digest({key: value for key, value in tier.items()
                                                  if key != "resultSha256"})
        run_evidence = next(item for item in qualification["evidence"] if item["role"] == "runtime_run")
        run_evidence["resultSha256"] = tier["resultSha256"]
        self.assertEqual(validator.validate_document(candidate), [])

    def test_native_hardware_report_v2_accepts_metal4_fields_with_bound_digest(self) -> None:
        candidate, qualification = self._level_three_candidate()
        hardware = qualification["tierResults"][0]["hardwareReport"]
        report = hardware["report"]
        report["schemaVersion"] = 2
        report["gpu"].update({
            "supportsMetal4Family": True,
            "supportsMetal4FXSpatial": False,
            "supportsMetal4FXTemporal": True,
        })
        hardware["sha256"] = canonical_digest(report)
        evidence = next(item for item in qualification["evidence"] if item["role"] == "hardware_report")
        evidence["sha256"] = hardware["sha256"]
        tier = qualification["tierResults"][0]
        tier["resultSha256"] = canonical_digest({key: value for key, value in tier.items()
                                                  if key != "resultSha256"})
        run_evidence = next(item for item in qualification["evidence"] if item["role"] == "runtime_run")
        run_evidence["resultSha256"] = tier["resultSha256"]
        self.assertEqual(validator.validate_document(candidate), [])

    def test_native_hardware_report_v2_optional_interpolation_support(self) -> None:
        _, qualification = self._level_three_candidate()
        report = qualification["tierResults"][0]["hardwareReport"]["report"]
        report["schemaVersion"] = 2
        report["gpu"].update({
            "supportsMetal4Family": True,
            "supportsMetal4FXSpatial": False,
            "supportsMetal4FXTemporal": True,
        })
        for fields in ({}, {"supportsMetalFXFrameInterpolation": True,
                            "supportsMetal4FXFrameInterpolation": False}):
            report["gpu"].update(fields)
            errors = []
            validator._validate_native_hardware_report(report, "report", errors)
            self.assertEqual(errors, [])
        report["gpu"]["supportsMetalFXFrameInterpolation"] = "true"
        errors = []
        validator._validate_native_hardware_report(report, "report", errors)
        self.assertTrue(any("supportsMetalFXFrameInterpolation: expected a boolean" in error
                            for error in errors))

    def test_release_requires_both_qualification_and_release_dossier(self):
        doc, q = self._level_three_candidate()
        entry = doc["capabilities"][-1]
        entry.update(maturityLevel=4, maturity="release_ready")
        self.assertTrue(validator.validate_document(doc))
        entry.pop("qualification")
        self.assertTrue(validator.validate_document(doc))

    def test_release_controls_and_measurements(self):
        doc, q = self._level_three_candidate()
        entry = doc["capabilities"][-1]
        tier = dict(hardwareSHA256=q["tierResults"][0]["hardwareReport"]["sha256"],
                    controls={k: dict(result="passed", sha256=canonical_digest(k))
                              for k in validator.RELEASE_CONTROLS},
                    limits=dict(frozenAtUTC="2026-12-05T00:00:00Z", p99FrameMS=35,
                                peakResidentBytes=1000, growthBytes=10),
                    sessions=[dict(startUTC=f"2026-12-05T0{i}:00:00Z",
                                   endUTC=f"2026-12-05T0{j}:00:00Z",
                                   result="passed", captureSHA256=canonical_digest(i),
                                   p99FrameMS=30, peakResidentBytes=900, growthBytes=0)
                              for i,j in [(0,1),(1,2),(2,4)]])
        release = dict(schemaVersion=1, packageSHA256="a"*64,
                       qualificationSHA256=canonical_digest(q), reviewer="synthetic",
                       decision="approved", reviewedAtUTC="2026-12-06T00:00:00Z",
                       tiers={q["requiredTiers"][0]: tier})
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            folder = root / "Documentation/development/release-evidence"
            folder.mkdir(parents=True)

            def check():
                entry["releaseSHA256"] = canonical_digest(release)
                path = folder / (entry["releaseSHA256"] + ".json")
                path.write_text(json.dumps(release))
                errors = []
                package = validator._validate_release(entry, root, "fixture", errors)
                self.assertEqual(package, None if errors else release["packageSHA256"])
                return errors

            self.assertEqual(check(), [])
            entry.update(maturityLevel=4, maturity="release_ready")
            # Redirect only dossier reads to the disposable fixture.
            validate_release = validator._validate_release
            packages, versions = {}, {}
            with patch.object(validator, "_validate_release",
                              side_effect=lambda item, _, label, errors, **kwargs:
                              validate_release(item, root, label, errors, **kwargs)):
                self.assertEqual(validator.validate_document(doc, release_packages=packages,
                                                             release_versions=versions), [])
            self.assertEqual(packages[entry["id"]], release["packageSHA256"])
            self.assertEqual(versions, {entry["id"]: 1})
            (folder / (entry["releaseSHA256"] + ".json")).write_text('{"v":1e999}')
            errors = []
            validator._validate_release(entry, root, "fixture", errors)
            self.assertTrue(errors)
            for target, key, invalid in [
                    (tier, "controls", {}), (release, "decision", "pending"),
                    (release, "packageSHA256", []),
                    (tier["controls"]["restartReplay"], "result", "skipped"),
                    (release, "qualificationSHA256", "0"*64), (tier, "hardwareSHA256", "0"*64),
                    (tier["limits"], "frozenAtUTC", "2026-12-05T00:00:01Z"),
                    (tier["sessions"][2], "endUTC", "2026-12-05T03:59:59Z"),
                    (tier["sessions"][1], "captureSHA256", canonical_digest(0)),
                    (tier["sessions"][0], "captureSHA256", q["tierResults"][0]["runEvidenceSha256"]),
                    (tier["sessions"][0], "captureSHA256", tier["controls"]["restartReplay"]["sha256"]),
                    (tier["sessions"][0], "captureSHA256", release["packageSHA256"]),
                    (tier["sessions"][0], "growthBytes", 11),
                    (tier["sessions"][0], "p99FrameMS", True)]:
                with self.subTest(key=key), patch.dict(target, {key:invalid}):
                    self.assertTrue(check())

            # A control in a later tier must not be accepted as an earlier
            # tier's sustained capture, regardless of dictionary order.
            other = copy.deepcopy(tier)
            for i, session in enumerate(other["sessions"]):
                session["captureSHA256"] = canonical_digest(10 + i)
            other_result = copy.deepcopy(q["tierResults"][0])
            other_result["tier"] = "other"
            q["requiredTiers"].append("other")
            q["tierResults"].append(other_result)
            release["qualificationSHA256"] = canonical_digest(q)
            release["tiers"]["other"] = other
            self.assertEqual(check(), [])
            other["controls"]["restartReplay"]["sha256"] = tier["sessions"][0]["captureSHA256"]
            self.assertTrue(check())

    def test_bound_runtime_tiers_cannot_exchange_receipts_or_repeat_frame_times(self):
        doc, q = self._level_three_candidate()
        entry = doc["capabilities"][-1]
        original = q["tierResults"][0]
        q["requiredTiers"].append("other")
        q["tierResults"].append(dict(original, tier="other"))
        release = dict(schemaVersion=3, qualificationSHA256=canonical_digest(q),
                       packageSHA256=canonical_digest("package"), reviewer="synthetic",
                       reviewSHA256=canonical_digest("review"), reviewedAtUTC="2026-12-06T00:00:00Z",
                       decision="approved", tiers={})
        for name in q["requiredTiers"]:
            tier = dict(hardwareSHA256=original["hardwareReport"]["sha256"],
                        profileSHA256=canonical_digest("profile"),
                        limits=dict(frozenAtUTC="2026-12-04T10:00:00Z", p99FrameMS=35,
                                    peakResidentBytes=1000, growthBytes=10))
            candidate = canonical_digest(dict(schemaVersion=3, qualificationSHA256=canonical_digest(q),
                                              packageSHA256=release["packageSHA256"], tier=name, **tier))
            tier["controls"] = {key: dict(result="passed", sha256=canonical_digest([name, key]),
                                          candidateSHA256=candidate) for key in validator.RELEASE_CONTROLS}
            tier["sessions"] = [dict(startUTC=f"2026-12-05T0{i}:00:00Z", endUTC=f"2026-12-05T0{j}:00:00Z",
                                     result="passed", candidateSHA256=candidate, captureSHA256=canonical_digest([name, i]),
                                     frameTimesSHA256=canonical_digest([name, i, "times"]),
                                     p99FrameMS=30, peakResidentBytes=900, growthBytes=0)
                                for i, j in [(0, 1), (1, 2), (2, 4)]]
            release["tiers"][name] = tier
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            folder = root / "Documentation/development/release-evidence"
            folder.mkdir(parents=True)

            def check():
                release.pop("approvalSHA256", None)
                release["approvalSHA256"] = canonical_digest(release)
                entry["releaseSHA256"] = canonical_digest(release)
                (folder / (entry["releaseSHA256"] + ".json")).write_text(json.dumps(release))
                errors, versions = [], {}
                validator._validate_release(entry, root, "fixture", errors, versions=versions)
                self.assertEqual(versions, {} if errors else {entry["id"]: 3})
                return errors

            first, second = release["tiers"].values()
            self.assertEqual(check(), [])
            for receipt in [first["sessions"][0], first["controls"]["cleanInstall"]]:
                with patch.dict(receipt, candidateSHA256=second["sessions"][0]["candidateSHA256"]):
                    self.assertTrue(any("different candidate" in e for e in check()))
            with patch.dict(second["sessions"][2], frameTimesSHA256=first["sessions"][0]["frameTimesSHA256"]):
                self.assertTrue(any("duplicate frame times" in e for e in check()))
            with patch.dict(second["controls"]["cleanInstall"], sha256=first["sessions"][1]["captureSHA256"]):
                self.assertTrue(any("duplicate capture" in e for e in check()))

    def test_offline_release_requires_a_single_reviewed_sustained_candidate(self):
        doc, q = self._level_three_candidate("offline_tool")
        entry = doc["capabilities"][-1]
        entry.update(maturityLevel=4, maturity="release_ready")
        limits = dict(frozenAtUTC="2026-12-05T00:00:00Z", minCooksPerHour=4, p99CookMS=60000,
                      peakResidentBytes=10000, growthBytes=100)
        profile = dict(hostSHA256=canonical_digest(q["offlineRun"]["physicalHost"]),
                       inputSHA256="1"*64, outputSHA256="2"*64, toolVersion="1.0",
                       presentationInapplicableReason="Batch tool writes files only.", limits=limits)
        release = dict(qualificationSHA256=canonical_digest(q), packageSHA256="a"*64, offline=profile)
        candidate = canonical_digest(release)
        release.update(schemaVersion=2, reviewSHA256="9"*64, reviewer="Independent synthetic reviewer",
                       decision="approved", reviewedAtUTC="2026-12-06T00:00:00Z")
        controls = {k: dict(result="passed", sha256=canonical_digest(k), candidateSHA256=candidate)
                    for k in validator.OFFLINE_CONTROLS}
        sessions = [dict(startUTC=f"2026-12-05T0{i}:00:00Z", endUTC=f"2026-12-05T0{j}:00:00Z",
                         result="passed", captureSHA256=canonical_digest(i), candidateSHA256=candidate,
                         completedCooks=4*(j-i), p99CookMS=50000, peakResidentBytes=9000, growthBytes=0)
                    for i, j in [(0, 1), (1, 2), (2, 4)]]
        profile.update(controls=controls, sessions=sessions)
        def approval():
            return canonical_digest(dict(candidateSHA256=candidate, controls=controls, sessions=sessions,
                                         **{k: release[k] for k in ("reviewSHA256", "reviewer",
                                                                    "reviewedAtUTC", "decision")}))
        release["approvalSHA256"] = approval()
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            folder = root / "Documentation/development/release-evidence"
            folder.mkdir(parents=True)

            def write():
                entry["releaseSHA256"] = canonical_digest(release)
                (folder / (entry["releaseSHA256"] + ".json")).write_text(json.dumps(release))

            def check():
                write()
                errors = []
                result = validator._validate_release(entry, root, "fixture", errors)
                self.assertEqual(result, None if errors else release["packageSHA256"])
                return errors

            self.assertEqual(check(), [])
            packages, versions = {}, {}
            validate_release = validator._validate_release
            with patch.object(validator, "_validate_release", side_effect=lambda item, _, label, errors, **kwargs:
                              validate_release(item, root, label, errors, **kwargs)):
                self.assertEqual(validator.validate_document(doc, release_packages=packages,
                                                             release_versions=versions), [])
            self.assertEqual(packages[entry["id"]], release["packageSHA256"])
            self.assertEqual(versions, {entry["id"]: 2})
            for target, key, change in [(sessions[0], "growthBytes", 1),
                                        (release, "reviewer", "A different reviewer")]:
                with patch.dict(target, {key: change}):
                    self.assertTrue(any("stale approval" in e for e in check()))
            for target, key, invalid in [
                    (release, "packageSHA256", "b"*64), (release, "reviewSHA256", None),
                    (release, "reviewSHA256", q["offlineRun"]["runEvidenceSha256"]),
                    (release, "reviewSHA256", sessions[1]["captureSHA256"]),
                    (release, "reviewSHA256", controls["upgrade"]["sha256"]),
                    (release, "reviewer", ""), (release, "decision", "pending"),
                    (release, "schemaVersion", 1), (release, "tiers", {}),
                    (release, "reviewedAtUTC", "2026-12-05T03:59:59Z"),
                    (profile, "hostSHA256", "a"*64), (profile, "toolVersion", "2.0"),
                    (profile, "presentationInapplicableReason", ""),
                    (profile, "inputSHA256", "3"*64), (profile, "outputSHA256", "3"*64),
                    (profile, "controls", {}), (limits, "minCooksPerHour", 1),
                    (controls["upgrade"], "candidateSHA256", "d"*64),
                    (controls["interruptedOutput"], "result", "failed"),
                    (sessions[0], "captureSHA256", q["offlineRun"]["runEvidenceSha256"]),
                    (sessions[0], "completedCooks", True), (sessions[1], "p99FrameMS", 5),
                    (sessions[1], "startUTC", "2026-12-05T00:59:59Z"),
                    (sessions[1], "candidateSHA256", "d"*64),
                    (sessions[1], "captureSHA256", sessions[0]["captureSHA256"]),
                    (sessions[2], "endUTC", "2026-12-05T03:59:59Z"),
                    (sessions[2], "completedCooks", 7), (sessions[2], "growthBytes", 101),
                    (sessions[2], "peakResidentBytes", 9000.5), (sessions[2], "p99CookMS", 60001)]:
                with self.subTest(key=key), patch.dict(target, {key: invalid}):
                    with patch.dict(release, approvalSHA256=approval()):
                        self.assertTrue(check())
            # Rebind the entire candidate to an earlier freeze. The captures
            # still cannot predate the exact reviewed Level 3 qualification.
            with patch.dict(release, copy.deepcopy(release)):
                earlier = release["offline"]
                earlier["limits"]["frozenAtUTC"] = "2025-12-05T00:00:00Z"
                frozen = {k: v for k, v in earlier.items() if k not in ("controls", "sessions")}
                old = canonical_digest(dict(qualificationSHA256=canonical_digest(q),
                                            packageSHA256=release["packageSHA256"], offline=frozen))
                for receipt in [*earlier["controls"].values(), *earlier["sessions"]]:
                    receipt["candidateSHA256"] = old
                for field in ("startUTC", "endUTC"):
                    for session in earlier["sessions"]:
                        session[field] = session[field].replace("2026", "2025")
                release["approvalSHA256"] = canonical_digest(dict(
                    candidateSHA256=old, controls=earlier["controls"], sessions=earlier["sessions"],
                    **{k: release[k] for k in ("reviewSHA256", "reviewer", "reviewedAtUTC", "decision")}))
                self.assertTrue(any("predates qualification" in e for e in check()))
            runtime = synthetic_qualification(entry["id"], "runtime")
            with patch.dict(entry, qualification=runtime), patch.dict(release, qualificationSHA256=canonical_digest(runtime)):
                self.assertIn("unsupported release version", check()[0])
            write()
            folder.rename(root / "redirected")
            folder.symlink_to(root / "redirected", target_is_directory=True)
            errors = []
            validator._validate_release(entry, root, "fixture", errors)
            self.assertTrue(errors)

    def test_level_three_requires_explicit_evidence(self) -> None:
        candidate, qualification = self._level_three_candidate()
        qualification["evidence"] = []
        errors = validator.validate_document(candidate)
        self.assertTrue(any("qualification.evidence" in error for error in errors))

    def test_level_three_rejects_mismatched_consumer_revision_and_workload(self) -> None:
        candidate, qualification = self._level_three_candidate()
        qualification["workload"]["revision"] = "9" * 40
        workload_evidence = next(item for item in qualification["evidence"] if item["role"] == "workload")
        workload_evidence["workloadVersion"] = "2.0"
        errors = validator.validate_document(candidate)
        self.assertTrue(any("workload.revision" in error for error in errors))
        self.assertTrue(any("workloadVersion" in error for error in errors))

    def test_level_three_rejects_a_skipped_required_tier(self) -> None:
        candidate, qualification = self._level_three_candidate()
        qualification["requiredTiers"].append("synthetic_tier_b")
        errors = validator.validate_document(candidate)
        self.assertTrue(any("missing required tier results synthetic_tier_b" in error for error in errors))

    def test_runtime_tier_requires_a_capture_evidence_reference(self) -> None:
        candidate, qualification = self._level_three_candidate()
        qualification["evidence"] = [item for item in qualification["evidence"]
                                     if item["role"] != "runtime_run"]
        errors = validator.validate_document(candidate)
        self.assertTrue(any("expected one runtime_run evidence record per claimed runtime tier" in error
                            for error in errors))

    def test_runtime_capture_evidence_must_match_tier_and_workload(self) -> None:
        candidate, qualification = self._level_three_candidate()
        run_evidence = next(item for item in qualification["evidence"] if item["role"] == "runtime_run")
        run_evidence["outputMode"] = "reconstructed"
        run_evidence["workloadVersion"] = "2.0"
        errors = validator.validate_document(candidate)
        self.assertTrue(any("runtime run outputMode does not match tier" in error for error in errors))
        self.assertTrue(any("workloadVersion: does not match qualification.workload.version" in error
                            for error in errors))

    def test_budget_must_be_frozen_before_capture_and_review(self) -> None:
        candidate, qualification = self._level_three_candidate()
        budget = qualification["acceptanceBudgets"]
        budget["frozenAtUTC"] = "2026-12-05T00:00:00Z"
        budget["sha256"] = canonical_digest({key: value for key, value in budget.items() if key != "sha256"})
        errors = validator.validate_document(candidate)
        self.assertTrue(any("capture must be at or after the frozen budget time" in error for error in errors))
        self.assertTrue(any("must be at or before the reviewer decision" in error for error in errors))

    def test_level_three_rejects_a_recorded_failed_gate(self) -> None:
        candidate, qualification = self._level_three_candidate()
        qualification["tierResults"][0]["gateResults"][0]["status"] = "failed"
        errors = validator.validate_document(candidate)
        self.assertTrue(any("required gate frame_budget failed" in error for error in errors))

    def test_level_three_rejects_unknown_hardware_report_version(self) -> None:
        candidate, qualification = self._level_three_candidate()
        qualification["tierResults"][0]["hardwareReport"]["report"]["schemaVersion"] = 3
        errors = validator.validate_document(candidate)
        self.assertTrue(any("NativeHardwareReport schema version 1 or 2" in error for error in errors))

    def test_malformed_qualification_enums_return_diagnostics(self) -> None:
        candidate, qualification = self._level_three_candidate()
        qualification["evidence"][0]["role"] = []
        qualification["tierResults"][0]["hardwareReport"]["report"]["thermalState"] = []
        errors = validator.validate_document(candidate)
        self.assertTrue(any("evidence[0].role" in error for error in errors))
        self.assertTrue(any("thermalState" in error for error in errors))

    def test_level_three_offline_tools_require_physical_host_time_and_memory(self) -> None:
        candidate, qualification = self._level_three_candidate("offline_tool")
        self.assertEqual(validator.validate_document(candidate), [])
        qualification["offlineRun"]["peakMemoryBytes"] = None
        qualification["offlineRun"]["memoryInapplicableReason"] = ""
        errors = validator.validate_document(candidate)
        self.assertTrue(any("memoryInapplicableReason" in error for error in errors))

    def test_offline_run_digest_binds_host_and_measurement_details(self) -> None:
        candidate, qualification = self._level_three_candidate("offline_tool")
        qualification["offlineRun"]["physicalHost"]["modelIdentifier"] = "DifferentSyntheticHost"
        errors = validator.validate_document(candidate)
        self.assertTrue(any("does not match the canonical offline run" in error for error in errors))

    def test_offline_run_evidence_digest_identifies_the_underlying_artifact(self) -> None:
        candidate, qualification = self._level_three_candidate("offline_tool")
        evidence = next(item for item in qualification["evidence"] if item["role"] == "offline_run")
        evidence["sha256"] = "f" * 64
        errors = validator.validate_document(candidate)
        self.assertTrue(any("offline_run evidence digest does not match the underlying run artifact" in error
                            for error in errors))

    def test_offline_tool_cannot_mix_runtime_capture_evidence(self) -> None:
        candidate, qualification = self._level_three_candidate("offline_tool")
        qualification["evidence"].append({
            "id": "synthetic_wrong_runtime_evidence",
            "role": "runtime_run",
            "kind": "private_summary",
            "summary": "Synthetic runtime evidence incorrectly attached to an offline tool.",
            "sha256": "f" * 64,
            "tier": "synthetic_tier_a",
            "capturedAtUTC": "2026-12-02T00:00:00Z",
            "engineRevision": "1" * 40,
            "consumerRevision": "2" * 40,
            "workloadId": "synthetic_workload",
            "workloadVersion": "1.0",
            "outputMode": "native",
            "resultSha256": "e" * 64,
        })
        errors = validator.validate_document(candidate)
        self.assertTrue(any("offline-tool qualification may not include runtime_run evidence" in error
                            for error in errors))

    def test_offline_public_evidence_hashes_the_run_artifact_not_its_summary(self) -> None:
        candidate, qualification = self._level_three_candidate("offline_tool")
        artifact = b"Synthetic offline tool log; not the public summary.\\n"
        with tempfile.TemporaryDirectory(prefix=".qualification-offline-", dir=ROOT) as directory:
            path = Path(directory) / "offline-run.log"
            path.write_bytes(artifact)
            run = qualification["offlineRun"]
            run["runEvidenceSha256"] = hashlib.sha256(artifact).hexdigest()
            run["resultSha256"] = canonical_digest(
                {key: value for key, value in run.items() if key != "resultSha256"}
            )
            evidence = next(item for item in qualification["evidence"] if item["role"] == "offline_run")
            evidence["kind"] = "public_file"
            evidence["path"] = path.relative_to(ROOT).as_posix()
            evidence["summary"] = "Synthetic public-safe offline run log."
            evidence["sha256"] = run["runEvidenceSha256"]
            evidence["resultSha256"] = run["resultSha256"]
            self.assertEqual(validator.validate_document(candidate), [])

    def test_public_qualification_evidence_paths_are_bounded_and_hashed(self) -> None:
        candidate, qualification = self._level_three_candidate()
        qualification["evidence"].append({
            "id": "synthetic_public_reference",
            "role": "additional",
            "kind": "public_file",
            "summary": "Synthetic public repository evidence.",
            "sha256": hashlib.sha256(b"Synthetic public evidence.\n").hexdigest(),
            "path": "../private-evidence.json",
        })
        errors = validator.validate_document(candidate)
        self.assertTrue(any("canonical and repository-relative" in error for error in errors))

    def test_public_qualification_evidence_file_digest_is_checked(self) -> None:
        candidate, qualification = self._level_three_candidate()
        evidence_path = ROOT / "AGENTS.md"
        evidence = {
            "id": "synthetic_public_reference",
            "role": "additional",
            "kind": "public_file",
            "summary": "Synthetic record references a public repository instruction file.",
            "sha256": hashlib.sha256(evidence_path.read_bytes()).hexdigest(),
            "path": "AGENTS.md",
        }
        qualification["evidence"].append(evidence)
        self.assertEqual(validator.validate_document(candidate), [])
        evidence["sha256"] = "0" * 64
        errors = validator.validate_document(candidate)
        self.assertTrue(any("SHA-256 does not match the file" in error for error in errors))

    def test_public_qualification_evidence_file_size_is_bounded(self) -> None:
        candidate, qualification = self._level_three_candidate()
        with tempfile.TemporaryDirectory(prefix=".qualification-evidence-", dir=ROOT) as directory:
            path = Path(directory) / "oversized.bin"
            path.write_bytes(b"x" * (validator.MAX_QUALIFICATION_EVIDENCE_FILE_BYTES + 1))
            qualification["evidence"].append({
                "id": "synthetic_oversized_reference",
                "role": "additional",
                "kind": "public_file",
                "summary": "Synthetic oversized public evidence.",
                "sha256": "a" * 64,
                "path": path.relative_to(ROOT).as_posix(),
            })
            errors = validator.validate_document(candidate)
        self.assertTrue(any("public evidence exceeds 1048576 bytes" in error for error in errors))

    def test_registry_loader_rejects_duplicate_json_keys(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-capabilities-") as directory:
            path = Path(directory) / "duplicate-key.json"
            path.write_text('{"schemaVersion":2,"schemaVersion":2}', encoding="utf-8")
            document, error = validator.load_registry(path)
        self.assertIsNone(document)
        self.assertIn("duplicate JSON key: schemaVersion", error)

    def test_world_extent_is_game_defined_and_lab_bounds_stay_local(self) -> None:
        world = self.document["worldExtent"]
        self.assertEqual(world["policy"], "game_defined")
        self.assertIsNone(world["engineWideMaximumExtentMeters"])
        street = next(item for item in world["labFormats"] if item["id"] == "StreetPack")
        self.assertEqual(street["scope"], "laboratory_only")
        self.assertEqual(street["limits"]["maximumFootprintMeters"], 256)

    def test_duplicate_ids_and_maturity_mismatch_are_rejected(self) -> None:
        candidate = copy.deepcopy(self.document)
        candidate["capabilities"][1]["id"] = candidate["capabilities"][0]["id"]
        candidate["capabilities"][0]["maturity"] = "release_ready"
        candidate["capabilities"][0]["maturityLevel"] = 2
        errors = validator.validate_document(candidate)
        self.assertTrue(any("duplicate identifier" in error for error in errors))
        self.assertTrue(any("does not match maturity level" in error for error in errors))

    def test_dependency_cycles_and_unknown_items_are_rejected(self) -> None:
        candidate = copy.deepcopy(self.document)
        candidate["capabilities"][0]["dependencies"] = [candidate["capabilities"][1]["id"]]
        candidate["capabilities"][1]["dependencies"] = [candidate["capabilities"][0]["id"]]
        candidate["implementationRoadmap"][0]["dependencies"].append("unknown_capability")
        errors = validator.validate_document(candidate)
        self.assertTrue(any("dependency cycle" in error for error in errors))
        self.assertTrue(any("unknown capability" in error for error in errors))

    def test_global_map_limit_and_wrong_lab_limit_are_rejected(self) -> None:
        candidate = copy.deepcopy(self.document)
        candidate["worldExtent"]["engineWideMaximumExtentMeters"] = 256
        candidate["worldExtent"]["labFormats"][0]["limits"]["maximumFootprintMeters"] = 512
        errors = validator.validate_document(candidate)
        self.assertTrue(any("no global map extent cap" in error for error in errors))
        self.assertTrue(any("StreetPack lab-only limits" in error for error in errors))

    def test_evidence_path_traversal_is_rejected(self) -> None:
        candidate = copy.deepcopy(self.document)
        candidate["capabilities"][0]["evidence"][0] = "../private-game/asset"
        errors = validator.validate_document(candidate)
        self.assertTrue(any("escapes repository" in error for error in errors))

    def test_registry_size_is_bounded_before_json_decode(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-capabilities-") as directory:
            path = Path(directory) / "oversized.json"
            path.write_bytes(b"{" + b" " * validator.MAX_REGISTRY_BYTES)
            document, error = validator.load_registry(path)
        self.assertIsNone(document)
        self.assertIn("exceeds", error)

    def test_invalid_utf8_registry_fails_without_raising(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-capabilities-") as directory:
            path = Path(directory) / "invalid-utf8.json"
            path.write_bytes(b"\xff")
            document, error = validator.load_registry(path)
        self.assertIsNone(document)
        self.assertIsNotNone(error)

    def test_excessively_nested_registry_fails_without_raising(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aegis-capabilities-") as directory:
            path = Path(directory) / "deeply-nested.json"
            path.write_bytes(b"[" * 2_000 + b"0" + b"]" * 2_000)
            with patch.object(validator.json, "loads", side_effect=AssertionError("decoder must not run")):
                document, error = validator.load_registry(path)
        self.assertIsNone(document)
        self.assertIn("nesting exceeds", error)

    def test_quoted_brackets_do_not_count_as_nesting(self) -> None:
        candidate = copy.deepcopy(self.document)
        quoted_brackets = (
            "[" * (validator.MAX_JSON_NESTING_DEPTH + 10)
            + '\\"'
            + "{" * (validator.MAX_JSON_NESTING_DEPTH + 10)
            + "\\\\"
            + "]" * (validator.MAX_JSON_NESTING_DEPTH + 10)
        )
        candidate["capabilities"][0]["summary"] = quoted_brackets
        with tempfile.TemporaryDirectory(prefix="aegis-capabilities-") as directory:
            path = Path(directory) / "quoted-brackets.json"
            path.write_text(json.dumps(candidate, separators=(",", ":")), encoding="utf-8")
            document, error = validator.load_registry(path)
        self.assertIsNone(error)
        self.assertEqual(document, candidate)

    def test_streetpack_registry_bounds_match_source(self) -> None:
        source = (ROOT / "Sources/Assets/StreetPack.swift").read_text(encoding="utf-8")
        self.assertIn("maximumBytes = 32 * 1024", source)
        self.assertIn("maximumBuildings = 64", source)
        self.assertIn("maximumInteriors = 8", source)
        self.assertIn("dimensions.x <= 256", source)
        self.assertIn("dimensions.y <= 256", source)
        self.assertIn("abs($0) <= 1024", source)


if __name__ == "__main__":
    unittest.main()
