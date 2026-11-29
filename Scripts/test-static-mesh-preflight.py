"""Exercise the offline preflight with small, generated scene fixtures."""

import base64
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

BENCHMARK = Path(sys.argv.pop(1)).resolve()
PACK_CAP = 768 * 1024


def mesh_pack(normal_size):
    def texture(size, key, pixel):
        encoded = base64.b64encode(bytes(pixel) * (size * size)).decode("ascii")
        return {"width": size, "height": size, key: encoded}

    return {
        "version": 4,
        "vertices": [
            [0, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 1],
            [1, 0, 0, 0, 1, 0, 1, 0, 1, 0, 0, 1],
            [0, 0, 1, 0, 1, 0, 0, 1, 1, 0, 0, 1],
        ],
        "indices": [0, 1, 2],
        "linearColor": [1, 1, 1],
        "baseColor": texture(256, "srgbRGBA", [160, 128, 96, 255]),
        "metallicRoughness": {"metallic": 0.1, "roughness": 0.8},
        "metallicRoughnessMap": texture(256, "linearRGBA", [0, 180, 100, 255]),
        "normalMap": texture(normal_size, "linearRGBA", [128, 128, 255, 255]),
    }


def multi_material_mesh_pack():
    def texture(width, height, key, pixel):
        encoded = base64.b64encode(bytes(pixel) * (width * height)).decode("ascii")
        return {"width": width, "height": height, key: encoded}

    return {
        "version": 5,
        "vertices": [
            [0, 0, 0, 0, 1, 0, 0, 0], [1, 0, 0, 0, 1, 0, 1, 0], [0, 0, 1, 0, 1, 0, 0, 1],
            [2, 0, 0, 0, 1, 0, 0, 0], [3, 0, 0, 0, 1, 0, 1, 0], [2, 0, 1, 0, 1, 0, 0, 1],
        ],
        "indices": [0, 1, 2, 3, 4, 5],
        "materials": [
            {
                "id": 7,
                "linearColor": [1, 1, 1],
                "baseColor": texture(1, 1, "srgbRGBA", [160, 128, 96, 255]),
                "metallicRoughness": {"metallic": 0.1, "roughness": 0.8},
                "metallicRoughnessMap": texture(2, 1, "linearRGBA", [0, 180, 100, 255]),
            },
            {"id": 11, "linearColor": [0.5, 0.5, 0.5]},
        ],
        "submeshes": [
            {"indexStart": 0, "indexCount": 3, "material": 7},
            {"indexStart": 3, "indexCount": 3, "material": 11},
        ],
    }


def json_bytes(pack):
    return json.dumps(pack, separators=(",", ":")).encode("ascii")


class MeshPreflightTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix="aegis-preflight-")
        self.addCleanup(directory.cleanup)
        self.directory = Path(directory.name)
        self.pack = self.directory / "synthetic prop.json"

    def run_preflight(self, *args):
        return subprocess.run(
            [str(BENCHMARK), "--static-mesh-preflight", *map(str, args)],
            capture_output=True, text=True, timeout=5,
        )

    def test_map_payloads_exceed_budget_and_smaller_export_passes(self):
        too_big = json_bytes(mesh_pack(normal_size=128))
        self.pack.write_bytes(too_big)
        result = self.run_preflight(self.pack)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Runtime limit: 786432 bytes", result.stdout)
        self.assertIn(f"exceeds the runtime limit by {len(too_big) - PACK_CAP} bytes", result.stdout)
        self.assertIn("baseColor: 256×256, 262144 RGBA8 bytes, 349528", result.stdout)
        self.assertIn("metallicRoughnessMap: 256×256, 262144 RGBA8 bytes, 349528", result.stdout)
        self.assertIn("normalMap: 128×128, 65536 RGBA8 bytes, 87384", result.stdout)
        self.assertIn("Map payloads alone exceed the runtime limit by 8 bytes", result.stdout)
        self.assertNotIn("Accepted by", result.stdout)
        self.assertEqual(self.pack.read_bytes(), too_big)

        smaller = json_bytes(mesh_pack(normal_size=96))
        self.pack.write_bytes(smaller)
        result = self.run_preflight(self.pack)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Accepted by the runtime decoder: 3 vertices, 1 triangle", result.stdout)
        self.assertIn(f"{PACK_CAP - len(smaller)} bytes remaining", result.stdout)

    def test_exact_byte_boun