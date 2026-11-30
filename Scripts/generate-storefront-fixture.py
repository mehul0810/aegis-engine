#!/usr/bin/env python3
"""Write an original, opaque glTF storefront for static asset pipeline checks."""

import argparse
import base64
import json
from pathlib import Path
import runpy
import struct


def generate():
    binary = bytearray()
    views = []
    accessors = []
    primitives = []

    def view(payload, target=None):
        binary.extend(b"\0" * (-len(binary) % 4))
        entry = {"buffer": 0, "byteOffset": len(binary), "byteLength": len(payload)}
        if target is not None:
            entry["target"] = target
        binary.extend(payload)
        views.append(entry)
        return len(views) - 1

    def accessor(rows, shape, indices=False):
        width = len(rows[0])
        format_code, component, target = ("H", 5123, 34963) if indices else ("f", 5126, 34962)
        payload = b"".join(struct.pack("<" + format_code * width, *row) for row in rows)
        accessors.append({"bufferView": view(payload, target), "componentType": component,
                          "count": len(rows), "type": shape})
        return len(accessors) - 1

    # Each group has a separate material. The opening is empty, including behind the lintel.
    groups = (
        (((-3, 0, -0.65), (-0.7, 3, 0)), ((0.7, 0, -0.65), (3, 3, 0)),
         ((-0.7, 2.4, -0.65), (0.7, 3, 0))),
        (((-3.1, 2.9, -0.75), (3.1, 3.15, 0.2)),
         ((-0.83, 0, -0.16), (-0.7, 2.42, 0.08)), ((0.7, 0, -0.16), (0.83, 2.42, 0.08))),
        (((-2.65, 0.9, 0.01), (-1.15, 2.3, 0.08)), ((1.15, 0.9, 0.01), (2.65, 2.3, 0.08))),
        (((-2.75, 0.82, 0.04), (-1.05, 0.91, 0.22)), ((1.05, 0.82, 0.04), (2.75, 0.91, 0.22))),
    )
    for material, boxes in enumerate(groups):
        positions, normals, uvs, indices = [], [], [], []
        for (x0, y0, z0), (x1, y1, z1) in boxes:
            faces = (
                ((0, 0, 1), ((x0, y0, z1), (x1, y0, z1), (x1, y1, z1), (x0, y1, z1))),
                ((0, 0, -1), ((x1, y0, z0), (x0, y0, z0), (x0, y1, z0), (x1, y1, z0))),
                ((-1, 0, 0), ((x0, y0, z0), (x0, y0, z1), (x0, y1, z1), (x0, y1, z0))),
                ((1, 0, 0), ((x1, y0, z1), (x1, y0, z0), (x1, y1, z0), (x1, y1, z1))),
                ((0, 1, 0), ((x0, y1, z1), (x1, y1, z1), (x1, y1, z0), (x0, y1, z0))),
                ((0, -1, 0), ((x0, y0, z0), (x1, y0, z0), (x1, y0, z1), (x0, y0, z1))),
            )
            for normal, corners in faces:
                base = len(positions)
                positions.extend(corners)
                normals.extend([normal] * 4)
                uvs.extend(((0, 1), (1, 1), (1, 0), (0, 0)))
                indices.extend((base + i,) for i in (0, 1, 2, 0, 2, 3))
        attributes = {"POSITION": accessor(positions, "VEC3"), "NORMAL": accessor(normals, "VEC3"),
                      "TEXCOORD_0": accessor(uvs, "VEC2")}
        primitives.append({"attributes": attributes, "indices": accessor(indices, "SCALAR", indices=True),
                           "material": material})

    # Procedural masonry color and roughness. No external source images.
    color = bytearray()
    packed = bytearray()
    for y in range(128):
        for x in range(128):
            row, within_row = divmod(y, 16)
            column, within_column = divmod(x + 16 * (row % 2), 32)
            grain = ((x * 13) ^ (y * 29) ^ (x * y)) % 15
            mortar = within_row < 2 or within_column < 2
            variation = (row * 11 + column * 17) % 18
            if mortar:
                color.extend((116 + grain, 109 + grain, 101 + grain, 255))
            else:
                color.extend((133 + variation + grain, 77 + variation + grain, 56 + variation + grain, 255))
            packed.extend((255, (235 if mortar else 194) + grain, 0, 255))

    png = runpy.run_path(Path(__file__).with_name("test-static-gltf-compiler.py"))["synthetic_png"]
    images = [{"bufferView": view(png(128, 128, pixels)), "mimeType": "image/png"}
              for pixels in (color, packed)]
    materials = [
        {"pbrMetallicRoughness": {"baseColorTexture": {"index": 0}, "metallicRoughnessTexture": {"index": 1}}},
        {"pbrMetallicRoughness": {"baseColorFactor": [0.18, 0.25, 0.23, 1],
                                  "metallicFactor": 0.12, "roughnessFactor": 0.68}},
        {"pbrMetallicRoughness": {"baseColorFactor": [0.035, 0.07, 0.09, 1],
                                  "metallicFactor": 0.7, "roughnessFactor": 0.27}},
        {"pbrMetallicRoughness": {"baseColorFactor": [0.32, 0.29, 0.24, 1],
                                  "metallicFactor": 0, "roughnessFactor": 0.84}},
    ]
    return {
        "asset": {"version": "2.0", "generator": "AEGIS original storefront fixture"},
        "scene": 0, "scenes": [{"nodes": [0]}], "nodes": [{"mesh": 0}],
        "meshes": [{"primitives": primitives}],
        "buffers": [{"byteLength": len(binary), "uri": "data:application/octet-stream;base64,"
                     + base64.b64encode(binary).decode("ascii")}],
        "bufferViews": views, "accessors": accessors, "materials": materials, "images": images,
        "textures": [{"source": index, "sampler": 0} for index in range(len(images))],
        "samplers": [{"magFilter": 9729, "minFilter": 9987, "wrapS": 33071, "wrapT": 33071}],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    output = parser.parse_args().output
    with output.open("x", encoding="utf-8") as stream:
        json.dump(generate(), stream, separators=(",", ":"))


if __name__ == "__main__":
    main()
