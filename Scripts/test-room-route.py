"""Cook the original room twice in independent Blender processes and run the native sample."""
from hashlib import sha256
from pathlib import Path
import json
import subprocess
import sys
import tempfile


def run(command):
    subprocess.run(command, check=True, timeout=90)


def check(blender, products, root):
    exporter = Path(__file__).resolve().with_name("export-route-room.py")
    compiler = products / "aegis-benchmark"
    demo = products / "aegis-demo"
    clean = []
    for name in ["first", "second"]:
        folder = root / name
        run([blender, "--background", "--factory-startup", "--disable-autoexec", "--python-exit-code", "1",
             "--python", exporter, "--", folder])
        pack = folder / "room.mesh.json"
        run([compiler, "--compile-static-gltf", folder / "room.gltf", pack])
        clean.append({item: sha256((folder / item).read_bytes()).hexdigest()
                      for item in ("room.glb", "room.gltf", "room.mesh.json")})
    if clean[0] != clean[1]:
        raise ValueError("Clean exports disagree")
    print(json.dumps(clean[0], sort_keys=True), flush=True)
    run([demo, "--room-route-check", pack, "--offscreen"])


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="aegis-room-") as tmp:
        check(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), Path(tmp))
