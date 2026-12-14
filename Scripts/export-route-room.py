"""Original metre-scale room with a two-metre door on its +Z engine wall."""
from pathlib import Path
import runpy
import sys

import bpy


def export():
    args = sys.argv[:sys.argv.index("--")]
    if not bpy.app.background or "--disable-autoexec" not in args or "--factory-startup" not in args:
        raise ValueError("Use a fresh background Blender with automatic execution disabled")
    out = Path(sys.argv[sys.argv.index("--") + 1])
    out.mkdir(mode=0o700)
    helpers = runpy.run_path(str(Path(__file__).with_name("generate-blender-storefront.py")))
    # Blender +Y becomes engine -Z. Every wall shares StreetInterior's 24 cm thickness.
    helpers["create"]("room", [
        ((-3, -3, 0), (-1, -2.76, 3), 0), ((1, -3, 0), (3, -2.76, 3), 0),
        ((-3, 2.76, 0), (3, 3, 3), 0),
        ((-3, -2.76, 0), (-2.76, 2.76, 3), 0), ((2.76, -2.76, 0), (3, 2.76, 3), 0),
        ((-1, -3, 2.4), (1, -2.76, 3), 1), ((-3, -3, 3), (3, 3, 3.15), 1),
        ((-4, -8, -0.1), (4, 4, 0), 2),
    ], out)
    result = bpy.ops.export_scene.gltf(filepath=str(out / "room.glb"), export_format="GLB",
                                       export_animations=False, use_selection=True, export_yup=True)
    if result != {"FINISHED"}:
        raise ValueError("Room export failed")
    helpers["write_static_gltf"]("room", out / "room.glb", out)


if __name__ == "__main__":
    export()
