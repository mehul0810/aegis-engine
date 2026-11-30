#!/usr/bin/env python3
"""Regression tests for the AI-readable capability contract."""

from __future__ import annotations

import copy
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("validate_capabilities", ROOT / "Scripts/validate-capabilities.py")
assert SPEC is not None and SPEC.loader is not None
validator = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(validator)


class CapabilityRegistryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        document, error = validator.load_registry()
        if error is not None:
            raise AssertionError(error)
        cls.document = document

    def test_repository_registry_and_evidence_are_valid(self) -> None:
        self.assertEqual(validator.validate_document(self.document), [])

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
            path.write_text(json.dumps(candidate), encoding="utf-8")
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
