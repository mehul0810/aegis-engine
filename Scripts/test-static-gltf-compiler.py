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


def fixture(*, planar_fans=False):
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
        items = (4, 0, 1, 4, 1, 2, 4, 2, 3, 4, 3, 0) if planar_fans else (0, 1, 2, 0, 2, 3)
        accessor_view = view(struct.pack(f"<{len(items)}H", *items), 34963)
        accessors.append({"bufferView": accessor_view, "componentType": 5123, "count": len(items), "type": "SCALAR"})
        return index

    panels = ((0.125, 1.0), (1.0, 1.875)) if planar_fans else ((0.1, 1.0), (1.0, 1.9))
    for left, right in panels:
        top = 4.25 if planar_fans else 4.2
        points = [left, 0.5, 9, right, 0.5, 9, right, top, 9, left, top, 9]
        texcoords = [0, 0, 1, 0, 1, 1, 0, 1]
        if planar_fans:
            points.extend([(left + right) / 2, (top + 0.5) / 2, 9])
            texcoords.extend([0.5, 0.5])
        count = len(points) // 3
        position = floats(points, count, "VEC3")
        normal = floats([0, 0, 1] * count, count, "VEC3")
        uv = floats(texcoords, count, "VEC2")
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


def check_output_label(result, destination):
    data = destination.read_bytes()
    if data[:8] in (b"AEGISMSH", b"AEGMSHBN"):
        kind = "AEGIS mesh" if data[:8] == b"AEGISMSH" else "legacy binary"
        label = f"{kind} v{int.from_bytes(data[8:10], 'little')}"
    else:
        label = f"V{json.loads(data)['version']} JSON"
    if not result.stdout.strip().endswith(f"→ {len(data)} {label} bytes."):
        raise SystemExit(f"compiler report disagrees with {destination.name}: {result.stdout}")


def invoke(executable, source, destination, *, binary=False, direct_binary=False, planar_lod=False):
    flag = "--compile-static-glb" if source.suffix == ".glb" else "--compile-static-gltf"
    if direct_binary:
        flag += "-binary"
    command = [str(executable), flag, str(source), str(destination)]
    if binary:
        command.append("--binary")
    if planar_lod:
        command.append("--planar-lod")
    result = subprocess.run(command, capture_output=True, text=True, check=False, timeout=20)
    if result.returncode == 0:
        check_output_label(result, destination)
    return result


def check_layered_paint(executable, root):
    document = fixture()
    extension = "KHR_materials_clearcoat"
    document["extensionsUsed"] = [extension]
    paint = document["materials"][1]
    paint["pbrMetallicRoughness"].update(metallicFactor=0.75, roughnessFactor=0.5)
    coat = {"clearcoatFactor": 0.875, "clearcoatRoughnessFactor": 0.125}
    paint["extensions"] = {extension: coat}
    source, glb = root / "paint.gltf", root / "paint.glb"
    source.write_text(json.dumps(document), encoding="utf-8")
    glb.write_bytes(make_glb(json.loads(source.read_text(encoding="utf-8"))))
    for kind, signature, version in (("json", None, 8), ("sectioned", b"AEGISMSH", 5),
                                     ("compact", b"AEGMSHBN", 4)):
        products = []
        for item in (source, glb):
            output = root / f"{item.name}.{kind}"
            run = invoke(executable, item, output, direct_binary=kind == "sectioned", binary=kind == "compact")
            if run.returncode:
                raise SystemExit(f"paint {kind} import failed: {run.stdout}{run.stderr}")
            products.append(output.read_bytes())
        if products[0] != products[1]:
            raise SystemExit(f"paint {kind} output differs between glTF and GLB")
        if signature:
            if not products[0].startswith(signature) or int.from_bytes(products[0][8:10], "little") != version:
                raise SystemExit(f"wrong paint {kind} signature or version")
        else:
            packed = json.loads(products[0])
            plain, layered = packed["materials"]
            if (packed["version"] != version or [s["material"] for s in packed["submeshes"]] != [0, 1]
                    or any(plain.get(k, 0) != 0 or layered.get(k) != v for k, v in coat.items())):
                raise SystemExit("clearcoat did not stay on the authored submesh")
    coat["clearcoatFactor"] = 1.01
    source.write_text(json.dumps(document), encoding="utf-8")
    denied = root / "invalid-paint.json"
    if invoke(executable, source, denied).returncode == 0 or denied.exists():
        raise SystemExit("out-of-range coat must fail without a published pack")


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


def textured_fixture(pixels=None, *, planar_fans=False):
    document = fixture(planar_fans=planar_fans)
    entry = document["buffers"][0]
    prefix = "data:application/octet-stream;base64,"
    binary = bytearray(base64.b64decode(entry["uri"][len(prefix):], validate=True))
    if pixels is None:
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
    document["samplers"] = [{"magFilter": 9729, "minFilter": 9987,
                             "wrapS": 33071, "wrapT": 33071}]
    document["materials"][0]["normalTexture"] = {"index": 0, "texCoord": 0, "scale": 1}
    return document


def check_mask(executable, root):
    grille = pathlib.Path(__file__).resolve().parents[1] / "Tests/Fixtures/AlphaMaskV1/grille.gltf"
    target = root / "cutout.agmask"

    def cook(source, destination):
        return subprocess.run([str(executable), "--compile-static-gltf-mask", str(source), str(destination)],
                              capture_output=True, text=True, timeout=20)

    blend = json.loads(grille.read_bytes())
    blend["materials"][0]["alphaMode"] = "BLEND"
    invalid = root / "blended.gltf"
    invalid.write_text(json.dumps(blend))
    rejected = cook(invalid, target)
    if not rejected.returncode or "BLEND" not in rejected.stdout or target.exists():
        raise SystemExit(f"Expected clean BLEND rejection: {rejected}")
    other = root / "repeat.agmask"
    for path in (target, other):
        result = cook(grille, path)
        if result.returncode or not path.read_bytes().startswith(b"AEGISMK1"):
            raise SystemExit(f"Invalid mask output: {result}")
    first = target.read_bytes()
    if first != other.read_bytes() or not cook(grille, target).returncode or target.read_bytes() != first:
        raise SystemExit("Mask build was not repeatable or overwrote an existing file")


def check_planar_lod(executable, root):
    def source():
        return textured_fixture(planar_fans=True)[0]

    gltf, glb = root / "fans.gltf", root / "fans.glb"
    gltf.write_text(json.dumps(source()), encoding="utf-8")
    glb.write_bytes(make_glb(source()))
    original = root / "original-fans.mesh.json"
    invoke(executable, gltf, original).check_returncode()
    full = json.loads(original.read_bytes())
    if len(full["vertices"]) != 10 or len(full["indices"]) != 24:
        raise SystemExit("Default compilation changed the source geometry")
    expected = dict(full,
                    vertices=[v for i, v in enumerate(full["vertices"]) if i not in (4, 9)],
                    indices=[0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7],
                    submeshes=[dict(indexStart=6*i, indexCount=6, material=i) for i in range(2)])
    invalid = root / "no-fan.gltf"
    invalid.write_text(json.dumps(fixture()), encoding="utf-8")
    malformed = root / "incomplete.glb"
    malformed.write_bytes(glb.read_bytes()[:-1])
    for direct in (False, True):
        dest = root / f"reduced-{direct}"
        invoke(executable, gltf, dest, direct_binary=direct, planar_lod=True).check_returncode()
        packed = dest.read_bytes()
        if direct:
            parent = root / "original-fans.mesh"
            invoke(executable, glb, parent, direct_binary=True).check_returncode()
            if not packed.startswith(b"AEGISMSH") or len(packed) >= parent.stat().st_size:
                raise SystemExit("No reduction in the sectioned pack")
        elif json.loads(packed) != expected:
            raise SystemExit("Unexpected fan geometry, texture, material, winding or range")
        retry = root / f"retry-{direct}"
        for bad, reason in ((invalid, "No reducible planar"), (malformed, "malformed")):
            proc = invoke(executable, bad, retry, direct_binary=direct, planar_lod=True)
            if proc.returncode != 1 or retry.exists() or reason not in proc.stdout + proc.stderr:
                raise SystemExit(f"{bad.name} left a partial artifact or did not report {reason}")
        if (not invoke(executable, glb, dest, direct_binary=direct, planar_lod=True).returncode
                or dest.read_bytes() != packed):
            raise SystemExit("A second cook replaced the previous pack")
        invoke(executable, glb, retry, direct_binary=direct, planar_lod=True).check_returncode()
        if retry.read_bytes() != packed:
            raise SystemExit("Fan recovery differs across glTF and GLB")
    if invoke(executable, gltf, root / "legacy", binary=True, planar_lod=True).returncode == 0:
        raise SystemExit("Conflicting legacy binary and LOD flags accepted")
    print("Planar LOD reproduced both material ranges and packs after refusal.")


def check_exporter_names(executable, root, expected):
    output = root / "named.mesh.json"
    for field, name in (("scenes", None), ("nodes", 12), ("materials", "x\n"),
                        ("meshes", "é" * 128), ("accessors", "unsupported")):
        document = fixture()
        document[field][0]["name"] = name
        source = root / "invalid-name.glb"
        source.write_bytes(make_glb(document))
        result = invoke(executable, source, output)
        if result.returncode <= 0 or output.exists():
            raise SystemExit(f"invalid {field} label accepted or left a partial pack")

    for suffix in ("gltf", "glb"):
        document = fixture()
        for field in ("scenes", "nodes", "meshes", "materials"):
            for item in document[field]:
                item["name"] = "Synthetic Label " + "é" * 119 + "!"
        source = root / f"named.{suffix}"
        source.write_bytes(make_glb(document) if suffix == "glb" else json.dumps(document).encode())
        output = root / f"named-{suffix}.mesh.json"
        result = invoke(executable, source, output)
        if result.returncode or output.read_bytes() != expected or "Synthetic Label" in result.stdout + result.stderr:
            raise SystemExit(f"{suffix} exporter labels changed the pack or leaked to diagnostics")


def check_position_bounds(executable, root, expected):
    minimum, maximum = [0.1, 0.5, 9], [1, 4.2, 9]
    invalid = [
        (0, {"min": minimum}), (0, {"max": maximum}),
        (0, {"min": [0, 0.5, 9], "max": maximum}),
        (0, {"min": minimum, "max": [1, 4.1, 9]}),
        (0, {"min": minimum, "max": [True, 4.2, 9]}),
        (0, {"min": minimum, "max": [1, 4.2]}),
        (1, {"min": [0, 0, 1], "max": [0, 0, 1]}),
    ]
    output = root / "bounded.mesh.json"
    for index, fields in invalid:
        document = fixture()
        document["accessors"][index].update(fields)
        source = root / "invalid-bounds.gltf"
        source.write_text(json.dumps(document), encoding="utf-8")
        result = invoke(executable, source, output)
        if result.returncode <= 0 or output.exists():
            raise SystemExit(f"invalid accessor bounds failed rejection: {index} {fields}")

    for suffix in ("gltf", "glb"):
        document = fixture()
        document["accessors"][0].update(min=minimum, max=maximum)
        document["accessors"][4].update(min=[1, 0.5, 9], max=[1.9, 4.2, 9])
        source = root / f"bounded.{suffix}"
        source.write_bytes(make_glb(document) if suffix == "glb" else json.dumps(document).encode())
        result = invoke(executable, source, output)
        if result.returncode or output.read_bytes() != expected:
            raise SystemExit(f"{suffix} position bounds changed the pack: {result.stderr}")
        output = root / "bounded-glb.mesh.json"


def main():
    if len(sys.argv) != 2:
        raise SystemExit("usage: test-static-gltf-compiler.py /path/to/aegis-benchmark")
    executable = pathlib.Path(sys.argv[1])
    if not executable.is_file():
        raise SystemExit(f"benchmark executable not found: {executable}")
    with tempfile.TemporaryDirectory(prefix="aegis-gltf-") as directory:
        root = pathlib.Path(directory)
        check_mask(executable, root)
        check_planar_lod(executable, root)
        source = root / "fixture.gltf"
        source.write_text(json.dumps(fixture(), separators=(",", ":")), encoding="utf-8")
        outputs = [root / "one.mesh.json", root / "two.mesh.json"]
        for output in outputs:
            result = invoke(executable, source, output)
            if result.returncode != 0:
                raise SystemExit(f"valid fixture failed: {result.stdout}{result.stderr}")
            compiled = json.loads(output.read_text(encoding="utf-8"))
            if (compiled.get("version") != 6 or len(compiled.get("vertices", [])) != 8
                    or len(compiled.get("indices", [])) != 12
                    or len(compiled.get("materials", [])) != 2
                    or len(compiled.get("submeshes", [])) != 2):
                raise SystemExit("compiled output did not preserve the legacy V6 shared geometry and material ranges")
            if compiled["submeshes"] != [
                {"indexCount": 6, "indexStart": 0, "material": 0},
                {"indexCount": 6, "indexStart": 6, "material": 1},
            ]:
                raise SystemExit("compiled V6 material ranges were not stable or correctly partitioned")
        if outputs[0].read_bytes() != outputs[1].read_bytes():
            raise SystemExit("compiler output changed across identical input runs")

        glb = root / "fixture.glb"
        glb.write_bytes(make_glb(fixture()))
        glb_output = root / "glb.mesh.json"
        result = invoke(executable, glb, glb_output)
        if result.returncode != 0:
            raise SystemExit(f"valid GLB fixture failed: {result.stdout}{result.stderr}")
        if glb_output.read_bytes() != outputs[0].read_bytes():
            raise SystemExit("GLB and JSON glTF did not compile to identical legacy V6 bytes")

        check_position_bounds(executable, root, glb_output.read_bytes())
        check_exporter_names(executable, root, glb_output.read_bytes())
        converted = root / "converted.agmesh"
        result = subprocess.run([executable, "--convert-static-mesh-json", glb_output, converted],
                                capture_output=True, text=True, timeout=20, check=True)
        check_output_label(result, converted)
        direct = root / "direct.agmesh"
        if invoke(executable, source, direct, direct_binary=True).returncode or direct.read_bytes() != converted.read_bytes():
            raise SystemExit("legacy JSON conversion changed sectioned mesh output")

        check_layered_paint(executable, root)
        emissive_document = fixture()
        emissive_document["materials"][0]["emissiveFactor"] = [0.1, 0.4, 1.0]
        emissive_source = root / "emissive.gltf"
        emissive_source.write_text(json.dumps(emissive_document, separators=(",", ":")), encoding="utf-8")
        emissive_glb = root / "emissive.glb"
        emissive_glb.write_bytes(make_glb(json.loads(json.dumps(emissive_document))))
        emissive_json_outputs = [root / "emissive-json.mesh.json", root / "emissive-glb.mesh.json"]
        for input_path, output_path in zip((emissive_source, emissive_glb), emissive_json_outputs):
            result = invoke(executable, input_path, output_path)
            if result.returncode != 0:
                raise SystemExit(f"emissive CLI fixture failed: {result.stdout}{result.stderr}")
            packed = json.loads(output_path.read_text(encoding="utf-8"))
            factor = packed.get("materials", [{}])[0].get("emissiveFactor")
            if (packed.get("version") != 7 or not isinstance(factor, list) or len(factor) != 3
                    or any(not isinstance(value, (int, float)) or abs(value - expected) > 1e-6
                           for value, expected in zip(factor, (0.1, 0.4, 1.0)))):
                raise SystemExit("nonzero glTF emissive factor did not produce a V7 material")
        if emissive_json_outputs[0].read_bytes() != emissive_json_outputs[1].read_bytes():
            raise SystemExit("emissive GLB and JSON glTF did not compile to identical V7 bytes")

        for suffix, binary in (("sectioned", True), ("compact", False)):
            outputs_for_format = [root / f"emissive-{suffix}-gltf.bin", root / f"emissive-{suffix}-glb.bin"]
            for input_path, output_path in zip((emissive_source, emissive_glb), outputs_for_format):
                result = invoke(executable, input_path, output_path,
                               direct_binary=binary, binary=not binary)
                if result.returncode != 0:
                    raise SystemExit(f"emissive {suffix} binary CLI fixture failed: {result.stdout}{result.stderr}")
            expected_signature = b"AEGISMSH" if binary else b"AEGMSHBN"
            expected_version = 4 if binary else 3
            for output_path in outputs_for_format:
                output_bytes = output_path.read_bytes()
                if (not output_bytes.startswith(expected_signature)
                        or int.from_bytes(output_bytes[8:10], "little") != expected_version):
                    raise SystemExit(f"emissive {suffix} binary did not use version {expected_version}")
            if outputs_for_format[0].read_bytes() != outputs_for_format[1].read_bytes():
                raise SystemExit(f"emissive GLB and JSON glTF differ in {suffix} binary output")

        textured_document, expected_pixels = textured_fixture()
        textured_json = root / "textured.gltf"
        textured_json.write_text(json.dumps(textured_document, separators=(",", ":")), encoding="utf-8")
        textured_glb = root / "textured.glb"
        textured_glb.write_bytes(make_glb(textured_fixture()[0]))
        compact_outputs = [root / "from-gltf.meshbin", root / "from-glb.meshbin"]
        for input_path, output_path in zip((source, glb), compact_outputs):
            result = invoke(executable, input_path, output_path, binary=True)
            if result.returncode != 0:
                raise SystemExit(f"compiler rejected binary output: {result.stderr}")
        compact = compact_outputs[0].read_bytes()
        if (not compact.startswith(b"AEGMSHBN") or compact != compact_outputs[1].read_bytes()
                or len(compact) >= len(outputs[0].read_bytes())):
            raise SystemExit("binary outputs mismatched or were larger than the synthetic V6 pack")

        textured_json_output = root / "textured-json.mesh.json"
        textured_glb_output = root / "textured-glb.mesh.json"
        for input_path, output_path in ((textured_json, textured_json_output),
                                        (textured_glb, textured_glb_output)):
            result = invoke(executable, input_path, output_path)
            if result.returncode != 0:
                raise SystemExit(f"embedded base-color fixture failed: {result.stdout}{result.stderr}")
        packed = json.loads(textured_glb_output.read_text(encoding="utf-8"))
        image = packed["materials"][0].get("baseColor", {})
        if (textured_json_output.read_bytes() != textured_glb_output.read_bytes()
                or image.get("width") != 2 or image.get("height") != 2
                or base64.b64decode(image.get("srgbRGBA", "")) != expected_pixels):
            raise SystemExit("embedded PNG color data or JSON/GLB base-color parity failed")

        normal_source = root / "normal-mapped.gltf"
        normal_source.write_text(json.dumps(normal_mapped_fixture(), separators=(",", ":")), encoding="utf-8")
        normal_json_output = root / "normal-mapped.mesh.json"
        normal_binary_output = root / "normal-mapped.agmesh"
        for output, binary_output in ((normal_json_output, False), (normal_binary_output, True)):
            result = invoke(executable, normal_source, output, direct_binary=binary_output)
            if result.returncode != 0:
                raise SystemExit(f"normal-mapped CLI fixture failed: {result.stdout}{result.stderr}")
        normal_pack = json.loads(normal_json_output.read_text(encoding="utf-8"))
        normal_map = normal_pack["materials"][0].get("normalMap", {})
        if (len(normal_pack["vertices"]) != 8
                or any(len(vertex) != 12 for vertex in normal_pack["vertices"])
                or base64.b64decode(normal_map.get("linearRGBA", "")) != bytes((128, 128, 255, 255))
                or normal_binary_output.read_bytes()[:8] != b"AEGISMSH"):
            raise SystemExit("normal-map tangents or JSON/binary CLI output failed")

        linear_document, expected_pixels = textured_fixture()
        pbr = linear_document["materials"][0]["pbrMetallicRoughness"]
        pbr["metallicRoughnessTexture"] = pbr.pop("baseColorTexture")
        linear_document["samplers"][0]["minFilter"] = 9987
        linear_source = root / "linear.glb"
        linear_source.write_bytes(make_glb(linear_document))
        linear_output = root / "linear.mesh.json"
        result = invoke(executable, linear_source, linear_output)
        if result.returncode != 0:
            raise SystemExit(f"embedded linear map failed: {result.stdout}{result.stderr}")
        packed_map = json.loads(linear_output.read_text(encoding="utf-8"))["materials"][0]["metallicRoughnessMap"]
        if base64.b64decode(packed_map["linearRGBA"]) != expected_pixels:
            raise SystemExit("embedded metallic-roughness map did not preserve linear channel bytes")

        normal_document, normal_pixels = textured_fixture(
            bytes((128, 245, 176, 255, 128, 10, 176, 255,
                   128, 128, 255, 255, 128, 128, 255, 255))
        )
        material = normal_document["materials"][0]
        material["normalTexture"] = material["pbrMetallicRoughness"].pop("baseColorTexture")
        normal_document["samplers"][0]["minFilter"] = 9987
        buffer = normal_document["buffers"][0]
        prefix, encoded = buffer["uri"].split(",", 1)
        binary = bytearray(base64.b64decode(encoded, validate=True))
        binary.extend(b"\0" * (-len(binary) % 4))
        tangent = struct.pack("<16f", *([1, 0, 0, -1] * 4))
        view = len(normal_document["bufferViews"])
        normal_document["bufferViews"].append({"buffer": 0, "byteOffset": len(binary),
                                               "byteLength": len(tangent), "target": 34962})
        binary.extend(tangent)
        buffer["uri"] = prefix + "," + base64.b64encode(binary).decode("ascii")
        buffer["byteLength"] = len(binary)
        attributes = normal_document["meshes"][0]["primitives"][0]["attributes"]
        attributes["TANGENT"] = len(normal_document["accessors"])
        normal_document["accessors"].append({"bufferView": view, "componentType": 5126,
                                             "count": 4, "type": "VEC4"})
        normal_source = root / "normal.glb"
        normal_source.write_bytes(make_glb(normal_document))
        normal_output = root / "normal.mesh.json"
        result = invoke(executable, normal_source, normal_output)
        if result.returncode != 0:
            raise SystemExit(f"embedded normal map failed: {result.stdout}{result.stderr}")
        normal_pack = json.loads(normal_output.read_text(encoding="utf-8"))
        normal_map = normal_pack["materials"][0]["normalMap"]
        if (base64.b64decode(normal_map["linearRGBA"]) != normal_pixels
                or normal_pack["vertices"][0][8:] != [1, 0, 0, -1]):
            raise SystemExit("embedded normal map or authored tangent was changed by compilation")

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

    print("Static glTF/GLB CLI: deterministic legacy V6, emission V7 and clearcoat V8 JSON, both binary formats with legacy-compatible versions, embedded sRGB/linear/normal channels, emissive-factor round trips, tangents, no overwrite, malformed input, external path and symlink rejection passed.")


if __name__ == "__main__":
    main()
