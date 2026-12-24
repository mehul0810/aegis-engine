"""Replay the engine-owned driving example across fresh CLI processes with a locked local Git pin."""
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile

from clean_room_reports import unique_fields, validate_driving_route

ROOT = Path(__file__).resolve().parents[1]
GAME = ROOT / "Examples/CleanRoomGame"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def build(directory):
    revision = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
    source = directory / "Sources/CleanRoomGame"
    source.mkdir(parents=True)
    digest = hashlib.sha256()
    for relative in ("Sources/CleanRoomGame/main.swift", "Replay/DriveReplay.swift"):
        data = (GAME / relative).read_bytes()
        digest.update(relative.encode() + b"\0" + hashlib.sha256(data).digest())
        (source / ("Game.swift" if relative.endswith("main.swift") else "DriveReplay.swift")).write_bytes(data)
    (source / "ProbeIdentity.swift").write_text(f"""enum ProbeIdentity {{
        static let engine: [UInt8] = {list(bytes.fromhex(revision))}
        static let fixture: [UInt8] = {list(digest.digest())}
    }}
""")
    identity = ROOT.name.lower().removesuffix(".git")
    (directory / "Package.swift").write_text(f"""// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "CleanRoomGame", platforms: [.macOS(.v14)],
    dependencies: [.package(url: {json.dumps(ROOT.as_uri())}, revision: "{revision}")],
    targets: [.executableTarget(name: "CleanRoomGame",
        dependencies: [.product(name: "AegisCore", package: {json.dumps(identity)})],
        swiftSettings: [.define("REPLAY_PREFLIGHT")])])
""")
    subprocess.run(["swift", "build", "-c", "release", "-j", "2", "--product", "CleanRoomGame"],
                   cwd=directory, check=True, timeout=900)
    pins = json.loads((directory / "Package.resolved").read_text())["pins"]
    require([p["state"]["revision"] for p in pins if p["identity"] == identity] == [revision],
            "Unexpected engine pin")
    game = directory / ".build/release/CleanRoomGame"
    print("engine-owned preflight", revision, "fixture", digest.hexdigest(),
          "executable", hashlib.sha256(game.read_bytes()).hexdigest())
    return game


def exercise(directory, game):
    trace = directory / "drive"
    def invoke(*args, code=0):
        with (trace.open("rb") if args and args[0] != "record" else open("/dev/null", "rb")) as stream:
            result = subprocess.run([game, *args], cwd=directory, stdin=stream, capture_output=True, timeout=15)
        require(result.returncode == code, f"Unexpected {args} exit {result.returncode}")
        if code == 1:
            require(not result.stdout and result.stderr == b"Invalid replay or route\n", "Unsafe failure report")
            return
        if args == ("record",):
            return result.stdout
        return json.loads(result.stdout, object_pairs_hook=unique_fields)

    normal = invoke()
    validate_driving_route(normal)
    original = invoke("record")
    require(0 < len(original) <= 2 << 20 and original == invoke("record"), "Non-repeatable session")
    trace.write_bytes(original)
    match = invoke("check")
    require(match == dict(schemaVersion=1, status="matched", expectedCount=1668, actualCount=1668), "Bad match")
    changed = invoke("miss-throttle", code=2)
    require(changed == dict(match, status="diverged", frame=58,
            first=dict(kind="stateChanged", tick=58, subsystem="vehicle")), "Wrong first divergence")
    # An internally consistent checksum must not make a malformed checkpoint safe to log.
    marker = b'{"subsystem":"private-marker","tick":1,"value":0},'
    malformed = original[:-32].replace(b'"checkpoints":[', b'"checkpoints":[' + marker * 2, 1)
    require(marker in malformed, "Expected checkpoint array")
    duplicate = malformed + hashlib.sha256(malformed).digest()
    for bad in (original[:-1], b"x" + original[1:], bytes((2 << 20) + 1), duplicate):
        trace.write_bytes(bad)
        invoke("check", code=1)
    trace.write_bytes(original)
    require(invoke("check") == match and invoke() == normal and trace.read_bytes() == original, "Recovery failed")
    print("drive", normal["steps"], "arrival", normal["arrivalStep"], "checkpoints", match["actualCount"],
          "trace", hashlib.sha256(original).hexdigest(), "first", changed["first"], "frame", changed["frame"])


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="aegis-replay-drive-") as folder:
        package = Path(folder)
        exercise(package, build(package))
