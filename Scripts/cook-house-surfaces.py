"""Offline-only CC0 material packing for the Courtyard House sample."""
import argparse
import base64
import json
import math
import struct
from array import array
from hashlib import sha256
from pathlib import Path
import subprocess
import sys

# See Documentation/development/courtyard-house.md for CC0 sources and tool version.
SOURCES = {
    "beige_wall_001_diff_1k.jpg": "72104704d0b9bd3713c5f6238971252b63eccf6e61263059c674caa8f3d0fa6d",
    "beige_wall_001_nor_gl_1k.jpg": "cec747be50f91da0693986080b6f59ef868d53cb2ab7d577982165ece63ed75e",
    "beige_wall_001_rough_1k.jpg": "fc8328f47f4d2d82d5311a75bcb5c8cd8979d171a0ee097ad9e44ca9c5a00d60",
    "rough_linen_diff_1k.jpg": "04897d7611d7390ddf5b2c6f7273f448dfc48341fdbd1f4f207fa30b331d7f57",
    "rough_linen_nor_gl_1k.jpg": "e2402166d1a489f7414814e69e1836ab672aa24e30bec2d41fea356f81687e53",
    "rough_linen_rough_1k.jpg": "734ad6718841a6e296aacaa6e9ee2e1686eed5f62bb8d71c915c5605e162bcb4",
    "wood_table_001_diff_1k.jpg": "460dd08d240f4a1f02982415048c3c5c200f385db212da18dc7e2df68bf4d0be",
    "wood_table_001_nor_gl_1k.jpg": "9bf7ddf5721e225c20290f1772ae37f9bdfd49658f6d458259eb794e2149d3cf",
    "wood_table_001_rough_1k.jpg": "a2ca9ae89dfe7b8e2e5e92f0aa43467845417de8a50205b5852ef0d57c7624f9",
    "marble_01_diff_1k.jpg": "b10dabea976d68baa976a0d4e8dac58789df8d26a1b50697f320106f1b00a229",
    "marble_01_nor_gl_1k.jpg": "77c2a9b549a6a408659f8197be91945aeb0abc33e697f1dd2ce24ee8dc7c2bc0",
    "marble_01_rough_1k.jpg": "a3e9f373d22aebc449af73f6a18c9817e2146f17e567a083609ba8fbb62a72f5",
    "red_brick_03_diff_1k.jpg": "9c58254c099b2d211478f50a427fcdde622af24249ff2e94da41fb836f8c857f",
    "red_brick_03_nor_gl_1k.jpg": "9bfd45e24720d851017c1e1678b70219c72239b2ac6b25e11d57d458bdab8503",
    "red_brick_03_rough_1k.jpg": "cd865623c1422926848024e877103e9dfe857b2ca8221fce49264b74c9ff48b1",
    "brown_planks_03_diff_1k.jpg": "8dfae22286fa9bb0ed62ce7326e8bc14c284e567d38fd64b5a453838080ecf19",
    "brown_planks_03_nor_gl_1k.jpg": "868c153165ecaa7dd7259cb58214f06f6f86c80ac71fc92a827dff07708be077",
    "brown_planks_03_rough_1k.jpg": "0395027c927a48b62c5d0615a055a369e5718c01b11189f53aaac5ff5879c05a",
    "leaf.jpg": "b58531b626a09af4e74e5c9763f5133cf92bed1ade2801936ebc901b54b4f245",
    "plant.gltf": "4db4005db3e8fea6fc7b99cddbd0904fd3f5f5ddceccbabe05b7fa04ede9bcd8",
    "cheiridopsis_succulent.bin": "9f6dcd10acd9799d0cfe17edbaf3350f10028f2ecde152aafde86bd95513d347",
    "Ground037_1K-JPG_Color.jpg": "d92bec8a35b9cb16ec79b421ca0f572a7400286eae109beafa266629ef49a6cf",
    "Ground037_1K-JPG_NormalGL.jpg": "ea59dbdcfa5bf2f28bdd4aa896d4e5f96c4cce5939100dcc6db4bbbcdebfe38d",
    "Ground037_1K-JPG_Roughness.jpg": "3786b088e981aae562f06b6477972d379cffd09a5cc542ab42f9ffd94f9bcb0e",
    "concrete_floor_01_diff_1k.jpg": "db7c800f1464359b5f359fc743e82ac51b34e014fdfd53844f4af34bb1949229",
    "concrete_floor_01_nor_gl_1k.jpg": "28be1f6fa82eeab137c84954bf7ea0f5d8a4434352d01c29f15e20926eb7227e",
    "concrete_floor_01_rough_1k.jpg": "f5239e1c6db5f0ddb4c2397e881a5938ab511386aab19a23c20d40f4ab2c181b",
    "leafy_grass_diff_1k.jpg": "cfa40bc9d9417d1852db8753a8d5917f110c40101179f63543c382e39bc05e4a",
    "leafy_grass_nor_gl_1k.jpg": "832328216adc0a7e1f70a31d5ee48c9ab7f2152d83816122736cf42ac4b2ebd6",
    "leafy_grass_rough_1k.jpg": "0c2a1d91aacb8e54a496051b59854e51e456fe858abeade778e308359ef16463",
    "je_gray_park_1k.hdr": "01343977405ac7337688d1545a8993843a17732c593e9b5be895c0f1268b5b93",
}


def pinned(root, name):
    with (root / name).open("rb") as source:
        data = source.read(4_000_001)
    if len(data) > 4_000_000 or sha256(data).hexdigest() != SOURCES[name]:
        raise ValueError(f"unexpected source: {name}")
    return data


def decode(root, name, width, height, fmt, stride):
    data = pinned(root, name)
    pixels = subprocess.run([
        "ffmpeg", "-v", "error", "-nostdin", "-threads", "1", "-i", "pipe:0",
        "-frames:v", "1", "-vf", f"scale={width}:{height}:flags=area+accurate_rnd+bitexact",
        "-pix_fmt", fmt, "-f", "rawvideo", "pipe:1"
    ], check=True, input=data, stdout=subprocess.PIPE, timeout=30).stdout
    if len(pixels) != width * height * stride:
        raise ValueError(f"bad dimensions: {name}")
    return pixels


def succulent(root):
    # Only the pinned opaque primitive. Accessors 4–7 are tightly packed.
    doc = json.loads(pinned(root, "plant.gltf"))
    data = pinned(root, "cheiridopsis_succulent.bin")

    def values(index, fmt):
        view = doc["bufferViews"][index]
        start = view["byteOffset"]
        return struct.iter_unpack("<" + fmt, data[start:start + view["byteLength"]])

    # Use sixteenth-metre authoring units to retain the smallest leaf triangles.
    vertices = [[round(v, 7) for v in (16*x, 16*(y + 0.0129683), 16*z, *normal, *uv)]
                for (x, y, z), normal, uv in zip(values(4, "3f"), values(5, "3f"), values(6, "2f"))]
    indices = [i for i, in values(7, "H")]
    pixels = decode(root, "leaf.jpg", 256, 256, "rgba", 4)
    material = {"id": 0, "linearColor": [1, 1, 1], "metallicRoughness": {"metallic": 0, "roughness": 0.57},
                "baseColor": {"width": 256, "height": 256, "srgbRGBA": base64.b64encode(pixels).decode()}}
    pack = {"version": 6, "vertices": vertices, "indices": indices, "materials": [material],
            "submeshes": [{"indexStart": 0, "indexCount": len(indices), "material": 0}]}
    return json.dumps(pack, separators=(",", ":")).encode()


def surface(root, name, size):
    def pixels(channel):
        if name == "Ground037":
            suffix = {"diff": "Color", "nor_gl": "NormalGL", "rough": "Roughness"}[channel]
            return decode(root, f"{name}_1K-JPG_{suffix}.jpg", size, size, "rgb24", 3)
        return decode(root, f"{name}_{channel}_1k.jpg", size, size, "rgb24", 3)

    color = pixels("diff")
    normals = bytearray(pixels("nor_gl"))
    # Source normal +Y points up in the image. The house tangent frame
    # follows increasing row number on the slab's top face.
    normals[1::3] = bytes(255-y for y in normals[1::3])
    normals[2::3] = bytes(max(128,z) for z in normals[2::3])
    return color + normals + pixels("rough")[1::3]


def limewash(root):
    """Tint the fine plaster scan and restore relief lost to 4x downsampling."""
    size = 256
    data = bytearray(surface(root, "beige_wall_001", size))
    normals = 3 * size * size
    for i in range(size * size):
        # Periodic float marks in the paint over the photographed grain.
        u, v = math.tau * (i % size) / size, math.tau * (i // size) / size
        wash = 8 * math.sin(2*u + math.sin(4*v)) * math.cos(3*v + u)
        wash += 4 * math.sin(7*v + math.cos(5*u + v))
        grain = 6 * (data[3*i] - 158) - (data[2*normals+i] - 158)
        for c, tint in enumerate((220, 209, 191)):
            data[3*i+c] = min(255, max(0, round(tint + wash + grain)))

        # Increase the tangent slopes together, then renormalize before encoding.
        offset = normals + 3*i
        x, y, z = data[offset:offset+3]
        normal = (4 * (x-128), 4 * (y-127), z-127)
        scale = 127 / math.hypot(*normal)
        data[offset:offset+3] = bytes(round(128 + a*scale) for a in normal)
    return bytes(data)


def horizon(root):
    pixels = array("f", decode(root, "je_gray_park_1k.hdr", 1024, 512, "gbrpf32le", 12))
    if sys.byteorder != "little":
        pixels.byteswap()

    def encode(value):
        # Fixed exposure and a soft shoulder for the SDR background only.
        x = 6 * max(0, value)
        y = x / (1 + x)
        return round(255 * (12.92*y if y <= 0.0031308 else 1.055*y**(1/2.4)-0.055))

    count = 1024 * 512
    return bytes(encode(pixels[i + plane*count]) for i in range(count) for plane in (2, 0, 1))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("inputs", type=Path)
    parser.add_argument("output", type=Path)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--border", action="store_true")
    group.add_argument("--finishes", action="store_true")
    args = parser.parse_args()
    if args.border:
        plant = succulent(args.inputs)
        ground = surface(args.inputs, "Ground037", 256)
        args.output.mkdir()
        (args.output / "succulent.mesh.json").write_bytes(plant)
        (args.output / "moss.surface").write_bytes(ground)
        print("succulent", sha256(plant).hexdigest(), "moss", sha256(ground).hexdigest())
        return
    if args.finishes:
        products = {
            "stucco": limewash(args.inputs),
            "upholstery": surface(args.inputs, "rough_linen", 256),
            "hardwood": surface(args.inputs, "wood_table_001", 256),
            "stone": surface(args.inputs, "marble_01", 256),
            "masonry": surface(args.inputs, "red_brick_03", 256),
            "planks": surface(args.inputs, "brown_planks_03", 256),
        }
    else:
        products = {"meadow": surface(args.inputs, "leafy_grass", 128),
                    "aggregate": surface(args.inputs, "concrete_floor_01", 512),
                    "park": horizon(args.inputs)}
    args.output.mkdir()
    for name, data in products.items():
        (args.output / (name + ".surface")).write_bytes(data)
        print(name, sha256(data).hexdigest())


if __name__ == "__main__":
    main()
