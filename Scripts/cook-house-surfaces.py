"""Offline-only Poly Haven material packing for the Courtyard House sample."""
import argparse
from array import array
from hashlib import sha256
from pathlib import Path
import subprocess
import sys

# See Documentation/development/courtyard-house.md for CC0 sources and tool version.
SOURCES = {
    "concrete_floor_01_diff_1k.jpg": "db7c800f1464359b5f359fc743e82ac51b34e014fdfd53844f4af34bb1949229",
    "concrete_floor_01_nor_gl_1k.jpg": "28be1f6fa82eeab137c84954bf7ea0f5d8a4434352d01c29f15e20926eb7227e",
    "concrete_floor_01_rough_1k.jpg": "f5239e1c6db5f0ddb4c2397e881a5938ab511386aab19a23c20d40f4ab2c181b",
    "leafy_grass_diff_1k.jpg": "cfa40bc9d9417d1852db8753a8d5917f110c40101179f63543c382e39bc05e4a",
    "leafy_grass_nor_gl_1k.jpg": "832328216adc0a7e1f70a31d5ee48c9ab7f2152d83816122736cf42ac4b2ebd6",
    "leafy_grass_rough_1k.jpg": "0c2a1d91aacb8e54a496051b59854e51e456fe858abeade778e308359ef16463",
    "je_gray_park_1k.hdr": "01343977405ac7337688d1545a8993843a17732c593e9b5be895c0f1268b5b93",
}


def decode(root, name, width, height, fmt, stride):
    with (root / name).open("rb") as source:
        data = source.read(4_000_001)
    if len(data) > 4_000_000 or sha256(data).hexdigest() != SOURCES[name]:
        raise ValueError(f"unexpected source: {name}")
    pixels = subprocess.run([
        "ffmpeg", "-v", "error", "-nostdin", "-threads", "1", "-i", "pipe:0",
        "-frames:v", "1", "-vf", f"scale={width}:{height}:flags=area+accurate_rnd+bitexact",
        "-pix_fmt", fmt, "-f", "rawvideo", "pipe:1"
    ], check=True, input=data, stdout=subprocess.PIPE, timeout=30).stdout
    if len(pixels) != width * height * stride:
        raise ValueError(f"bad dimensions: {name}")
    return pixels


def surface(root, name, size):
    def pixels(channel):
        return decode(root, f"{name}_{channel}_1k.jpg", size, size, "rgb24", 3)

    color = pixels("diff")
    normals = bytearray(pixels("nor_gl"))
    # Source normal +Y points up in the image. The house tangent frame
    # follows increasing row number on the slab's top face.
    normals[1::3] = bytes(255-y for y in normals[1::3])
    normals[2::3] = bytes(max(128,z) for z in normals[2::3])
    return color + normals + pixels("rough")[1::3]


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
    args = parser.parse_args()
    products = {"meadow": surface(args.inputs, "leafy_grass", 128),
                "aggregate": surface(args.inputs, "concrete_floor_01", 512),
                "park": horizon(args.inputs)}
    args.output.mkdir()
    for name, data in products.items():
        (args.output / (name + ".surface")).write_bytes(data)
        print(name, sha256(data).hexdigest())


if __name__ == "__main__":
    main()
