"""Bake a game-owned landscape brief into a standalone Metal source prefix."""
import argparse
import json
import math
from pathlib import Path
import subprocess
import tempfile

# Cover, cultivation, weathering, snow potential. Recipes may mix all four.
PRESETS = {
    "alpine": (.68, 0, .18, 1),
    "farmland": (.34, 1, .08, 0),
    "old-town": (.3, .04, 1, 0),
    "industrial": (.08, 0, .83, 0),
    "coastal": (.23, 0, .73, 0),
    "wetland": (1, 0, .52, 0),
}


def number(value, low, high):
    if type(value) not in (float, int) or not low <= value <= high or not math.isfinite(value):
        raise ValueError("invalid landscape parameter")
    return f"{value:.8e}f"


def unique(items):
    if len(dict(items)) != len(items):
        raise ValueError("duplicate field")
    return dict(items)


def compile_brief(raw):
    if len(raw) > 16384:
        raise ValueError("brief exceeds 16 KiB")
    doc = json.loads(raw, object_pairs_hook=unique)
    grade = doc.pop("daylight", None) if type(doc) is dict and "daylight" in doc else {
        "contrast": 1, "pivot": .18, "offsetEV": 0
    }
    if type(grade) is not dict or set(grade) != {"contrast", "pivot", "offsetEV"}:
        raise ValueError("expected contrast, pivot and offsetEV")
    if (type(doc) is not dict or set(doc) != {"version", "cloud", "snowLine", "zones"}
            or type(doc["version"]) is not int or doc["version"] != 1
            or type(doc["zones"]) is not list or not 1 <= len(doc["zones"]) <= 16):
        raise ValueError("expected version 1 and 1 to 16 zones")
    rows = []
    for zone in doc["zones"]:
        if (type(zone) is not dict or set(zone) != {"center", "radii", "profile"}
                or any(type(zone[k]) is not list or len(zone[k]) != 2 for k in ("center", "radii"))):
            raise ValueError("expected an ellipse in local metres")
        profile = zone["profile"]
        if isinstance(profile, str):
            profile = PRESETS.get(profile)
        if not isinstance(profile, (list, tuple)) or len(profile) != 4:
            raise ValueError("unknown landscape profile")
        shape = [number(x, -1e7, 1e7) for x in zone["center"]]
        shape.extend(number(x, .1, 1e7) for x in zone["radii"])
        weights = [number(x, 0, 1) for x in profile]
        rows.append("    {float4(" + ",".join(shape) + "),float4(" + ",".join(weights) + ")}")
    template = Path(__file__).with_name("Landscape.metal.in").read_text(encoding="utf8")
    for module in ("LandscapeExposure.metal.in", "LandscapeGeology.metal.in"):
        template += Path(__file__).with_name(module).read_text(encoding="utf8")
    return (template.replace("@zones@", ",\n".join(rows))
            .replace("@slope@", number(grade["contrast"], .8, 1.52))
            .replace("@pivot@", number(grade["pivot"], .04, .5))
            .replace("@offset@", number(grade["offsetEV"], -.65, .45))
            .replace("@cloud@", number(doc["cloud"], 0, 1))
            .replace("@line@", number(doc["snowLine"], -10000, 10000)))


def cook(source, output, pairs=()):
    if len(pairs) > 16 or any(len(pair) != 2 for pair in pairs):
        raise ValueError("at most 16 complete pairs")
    target = output.resolve()
    inputs = [source, *(Path(x) for pair in pairs for x in pair)]
    if any(path.resolve() == target or (output.exists() and output.samefile(path)) for path in inputs):
        raise ValueError("output would overwrite source")
    with source.open("rb") as stream:
        raw = stream.read(16385)
    result = compile_brief(raw)
    if pairs:
        tool = Path(__file__).with_name("fit-landscape.swift")
        args = [str(path) for pair in pairs for path in pair]
        fit = subprocess.run(["swift", str(tool), *args], check=True, stdout=subprocess.PIPE)
        doc = json.loads(raw, object_pairs_hook=unique)
        doc["daylight"] = json.loads(fit.stdout)
        result = compile_brief(json.dumps(doc, separators=(",", ":")))
    with tempfile.NamedTemporaryFile(dir=output.parent, delete=False) as stream:
        pending = Path(stream.name)
        try:
            stream.write(result.encode("utf8"))
            stream.close()
            pending.replace(output)
        finally:
            pending.unlink(missing_ok=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--pair", nargs=2, action="append", default=[],
                        metavar=("REFERENCE", "UNGRADED_RENDER"),
                        help="override daylight using up to 16 pairs of local SDR images")
    args = parser.parse_args()
    cook(args.source, args.output, args.pair)
