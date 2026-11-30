#!/usr/bin/env python3
"""Exercise the bounded offline glTF compiler using an original synthetic fixture."""

import base64
import json
import pathlib
import struct
import subprocess
import sys
import tempfile
import zlib


def fixture():
    binary = bytearray()
    views = []
    accessors = []
    primitives = []

    def view(payload, target):
        while len(binary) % 4:
            binary.append(0)
        offset = len(binary)
        binary.extend(payload)
        index = len(views)
        views.append({"buffer": 0, "byteOffset": offset, "byteLength": len(payload), "target": target})
        return index

    def floats(values, count, shape):
        index = len(accessors)
        accessor_view = view(struct.pack("<" + "f" * len(values), *values), 34962)
        accessors.append({"bufferView": accessor_view, "componentType": 5126, "count": count, "type": shape})
        return index

    def indices():
        index = len(accessors)
        accessor_view = view(struct.pack("<6H", 0, 1, 2, 0, 2, 3), 34963)
        accessors.append({"bufferView": accessor_view, "componentType": 5123, "count": 6, "type": "SCALAR"})
        return index

    for left, right in ((0.1, 1.0), (1.0, 1.9)):
        position = floats([left, 0.5, 9, right, 0.5, 9, right, 4.2, 9, left, 4.2, 9], 4, "VEC3")
        normal = floats([0, 0, 1] * 4, 4, "VEC3")
        uv = floats([0, 0, 1, 0, 1, 1, 0, 1], 4, "VEC2")
        index = indices()
        material = len(primitives)
        primitives.append({"attributes": {"POSITION": position, "NORMAL": normal, "TEXCOORD_0": uv},
                           "indices": index, "material": material, "mode": 4})

    return {
        "asset": {"version": "2.0", "generator": "AEGIS synthetic CLI regression"},
        "scene": 0,
        "scenes": [{"nodes": [0]}],
        "nodes": [{"mesh": 0}],
        "meshes": [{"primitives": primitives}],
        "buffers": [{"uri": "data:application/octet-stream;base64," + base64.b64encode(binary).decode("ascii"),
                     "byteLength": len(binary)}],
        "bufferViews": views,
        "accessors": accessors,
        "materials": [
            {"pbrMetallicRoughness": {"baseColorFactor": [0.95, 0.03, 0.02, 1],
                                      "metallicFactor": 0, "roughnessFactor": 0.8}},
            {"pbrMetallicRoughness": {"baseColorFactor": [0.02, 0.08, 0.95, 1],
                                      "metallicFactor": 0.35, "roughnessFactor": 0.25}},
        ],
    }


def invoke(executable, source, destination, binary=False):
    flag = "--compile-static-glb" if source.suffix == ".glb" else "--compile-static-gltf"
    if binary:
        flag += "-binary"
    return subprocess.run([str(executable), flag, str(source), str(destination)],
                          capture_output=True, text=True, check=False)


def make_glb(document):
    entry = document["buffers"][0]
    prefix = "data:application/octet-stream;base64,"
    uri = entry.pop("uri")
    if not uri.startswith(prefix):
        raise SystemExit("synthetic JSON fixture did not contain the expected embedded buffer")
    binary = base64.b64decode(uri[len(prefix):], validate=True)
    encoded_json = json.dumps(document, separators=(",", ":")).encode("utf-8")
    encoded_json += b" " * (-len(encoded_json) % 4)
    binary += b"\0" * (-len(binary) % 4)
    chunks = struct.pack("<II", len(encoded_json), 0x4E4F534A) + encoded_json
    chunks += struct.pack("<II", len(binary), 0x004E4942) + binary
    return struct.pack("<III", 0x46546C67, 2, 12 + len(chunks)) + chunks


def synthetic_png(width, height, rgba):
    def chunk(kind, payload):
        return (struct.pack(">I", len(payload)) + kind + payload
                + struct.pack(">I", zlib.crc32(kind + payload) & 0xFFFFFFFF))

    rows = b"".join(b"\0" + rgba[y * width * 4:(y + 1) * width * 4] for y in range(height))
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"")


def textured_fixture():
    document = fixture()
    entry = document["buffers"][0]
    prefix = "data:application/octet-stream;base64,"
    binary = bytearray(base64.b64decode(entry["uri"][len(prefix):], validate=True))
    pixels = bytes((255, 0, 0, 255, 0, 128, 0, 255,
                    0, 0, 255, 255, 240, 240, 240, 255))
    encoded = synthetic_png(2, 2, pixels)
    binary.extend(b"\0" * (-len(binary) % 4))
    view = len(document["bufferViews"])
    document["bufferViews"].append({"buffer": 0, "byteOffset": len(binary), "byteLength": len(encoded)})
    binary.extend(encoded)
    entry["uri"] = prefix + base64.b64encode(binary).decode("ascii")
    entry["byteLength"] = len(binary)
    document["images"] = [{"bufferView": view, "mimeType": "image/png"}]
    document["textures"] = [{"source": 0, "sampler": 0}]
    document["samplers"] = [{"magFilter": 9729, "minFilter": 9729, "wrapS": 33071, "wrapT": 33071}]
    document["materials"][0]["pbrMetallicRoughness"]["baseColorTexture"] = {"index": 0, "texCoord": 0}
    document["materials"][0]["pbrMetallicRoughness"]["metallicRoughnessTexture"] = {"index": 0, "texCoord": 0}
    return document, pixels


def normal_mapped_fixture():
    document = fixture()
    entry = document["buffers"][0]
    prefix = "data:application/octet-stream;base64,"
    binary = bytearray(base64.b64decode(entry["uri"][len(prefix):], validate=True))

    for primitive in document["meshes"][0]["primitives"]:
        binary.extend(b"\0" * (-len(binary) % 4))
        tangent_offset = len(binary)
        binary.extend(struct.pack("<16f", *([1.0, 0.0, 0.0, 1.0] * 4)))
        view = len(document["bufferViews"])
        document["bufferViews"].append({"buffer": 0, "byteOffset": tangent_offset,
                                        "byteLength": 64, "target": 34962})
        accessor = len(document["accessors"])
        document["accessors"].append({"bufferView": view, "componentType": 5126,
                                      "count": 4, "type": "VEC4"})
        primitive["attributes"]["TANGENT"] = accessor

    encoded = synthetic_png(1, 1, bytes((128, 128, 255, 255)))
    binary.extend(b"\0" * (-len(binary) % 4))
    image_view = len(document["bufferViews"])
    document["bufferViews"].append({"buffer": 0, "byteOffset": len(binary),
                                    "byteLength": len(encoded)})
    binary.extend(encoded)
    entry["uri"] = prefix + base64.b64encode(binary).decode("ascii")
    entry["byteLength"] = len(binary)
    document["images"] = [{"bufferView": image_view, "mimeType": "image/png"}]
    document["textures"] = [{"source": 0, "sampler": 0}]
    document["samplers"] = [{"magFilter": 9729, "minFilter": 9729,
                             "wrapS": 33071, "wrapT": 33071}]
    document["materials"][0]["normalTexture"] = {"index": 0, "texCoord": 0, "scale": 1}
    return document


def main():
    if len(sys.argv) != 2:
        raise SystemExit("usage: test-static-gltf-compiler.py /path/to/aegis-benchmark")
    executable = pathlib.Path(sys.argv[1])
    if not executable.is_file():
        raise SystemExit(f"benchmark executable not found: {executable}")
    with tempfile.TemporaryDirectory(prefix="aegis-gltf-") as directory:
        root = pathlib.Path(directory)
        source = root / "fixture.gltf"
        source.write_text(json.dumps(fixture(), separators=(",", ":")), encoding="utf-8")
        outputs = [root / "one.mesh.json", root / "two.mesh.json"]
        for output in outputs:
            result = invoke(executable, source, output)
            if result.returncode != 0:
                raise SystemExit(f"valid fixture failed: {result.stdout}{result.stderr}")
            compiled = json.loads(output.read_text(encoding="utf-8"))
            if (compiled.get("version") != 5 or len(compiled.get("vertices", [])) != 8
                    or len(compiled.get("indices", [])) != 12
                    or len(compiled.get("materials", [])) != 2
                    or len(compiled.get("submeshes", [])) != 2):
                raise SystemExit("compiled output did not contain the expected V5 shared geometry and material ranges")
            if compiled["submeshes"] != [
                {"indexCount": 6, "indexStart": 0, "material": 0},
                {"indexCount": 6, "indexStart": 6, "material": 1},
            ]:
                raise SystemExit("compiled V5 material ranges were not stable or correctly partitioned")
        if outputs[0].read_bytes() != outputs[1].read_bytes():
            raise SystemExit("compiler output changed across identical input runs")

        glb = root / "fixture.glb"
        glb.write_bytes(make_glb(fixture()))
        glb_output = root / "glb.mesh.json"
        result = invoke(executable, glb, glb_output)
        if result.returncode != 0:
            raise SystemExit(f"valid GLB fixture failed: {result.stdout}{result.stderr}")
        if glb_output.read_bytes() != outputs[0].read_bytes():
            raise SystemExit("GLB and JSON glTF did not compile to identical V5 bytes")

        textured_document, expected_pixels = textured_fixture()
        textured_json = root / "textured.gltf"
        textured_json.write_text(json.dumps(textured_document, separators=(",", ":")), encoding="utf-8")
        textured_glb = root / "textured.glb"
        textured_glb.write_bytes(make_glb(textured_fixture()[0]))
        textured_json_output = root / "textured-json.mesh.json"
        textured_glb_output = root / "textured-glb.mesh.json"
        for input_path, output_path in ((textured_json, textured_json_output),
                                        (textured_glb, textured_glb_output)):
            result = invoke(executable, input_path, output_path)
            if result.returncode != 0:
                raise SystemExit(f"embedded mapped-material fixture failed: {result.stdout}{result.stderr}")
        packed = json.loads(textured_glb_output.read_text(encoding="utf-8"))
        image = packed["materials"][0].get("baseColor", {})
        material_data = packed["materials"][0].get("metallicRoughnessMap", {})
        if (textured_json_output.read_bytes() != textured_glb_output.read_bytes()
                or image.get("width") != 2 or image.get("height") != 2
                or base64.b64decode(image.get("srgbRGBA", "")) != expected_pixels
                or material_data.get("width") != 2 or material_data.get("height") != 2
                or base64.b64decode(material_data.get("linearRGBA", "")) != expected_pixels):
            raise SystemExit("embedded PNG sRGB/linear channel data or JSON/GLB parity failed")

        normal_source = root / "normal-mapped.gltf"
        normal_source.write_text(json.dumps(normal_mapped_fixture(), separators=(",", ":")), encoding="utf-8")
        normal_json_output = root / "normal-mapped.mesh.json"
        normal_binary_output = root / "normal-mapped.agmesh"
        for output, binary_output in ((normal_json_output, False), (normal_binary_output, True)):
            result = invoke(executable, normal_source, output, binary=binary_output)
            if result.returncode != 0:
                raise SystemExit(f"normal-mapped CLI fixture failed: {result.stdout}{result.stderr}")
        normal_pack = json.loads(normal_json_output.read_text(encoding="utf-8"))
        normal_map = normal_pack["materials"][0].get("normalMap", {})
        if (len(normal_pack["vertices"]) != 8
                or any(len(vertex) != 12 for vertex in normal_pack["vertices"])
                or base64.b64decode(normal_map.get("linearRGBA", "")) != bytes((128, 128, 255, 255))
                or normal_binary_output.read_bytes()[:8] != b"AEGISMSH"):
            raise SystemExit("normal-map tangents or JSON/binary CLI output failed")

        bad_glb = root / "bad.glb"
        bad_glb.write_bytes(b"glTF" + b"\0" * 20)
        bad_glb_output = root / "should-not-exist-glb.json"
        result = invoke(executable, bad_glb, bad_glb_output)
        if result.returncode == 0 or bad_glb_output.exists():
            raise SystemExit("compiler accepted malformed GLB data or left output behind")

        before = outputs[0].read_bytes()
        result = invoke(executable, source, outputs[0])
        if result.returncode == 0 or outputs[0].read_bytes() != before:
            raise SystemExit("compiler overwrote an existing destination")

        bad = fixture()
        bad["buffers"][0]["uri"] = "../external.bin"
        invalid_source = root / "external.gltf"
        invalid_source.write_text(json.dumps(bad), encoding="utf-8")
        invalid_output = root / "should-not-exist.json"
        result = invoke(executable, invalid_source, invalid_output)
        if result.returncode == 0 or invalid_output.exists():
            raise SystemExit("compiler accepted an external resource or left output behind")

        symlink = root / "fixture-link.gltf"
        symlink.symlink_to(source)
        result = invoke(executable, symlink, root / "symlink-output.json")
        if result.returncode == 0 or (root / "symlink-output.json").exists():
            raise SystemExit("compiler followed a symlink input")

    print("Static glTF/GLB CLI: deterministic V5 output, embedded sRGB/linear/normal channels, binary container, no overwrite, malformed input, external path and symlink rejection passed.")


if __name__ == "__main__":
    main()
