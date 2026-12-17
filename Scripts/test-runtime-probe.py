"""Build an engine-authored SwiftPM client outside the package, using public products."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
FILES = ("main.swift", "audio.swift", "audioContacts.swift", "peers.swift",
         "cinema.swift", "scenes.swift", "cinema.tsv")


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT)


def run(directory, checkout):
    revision = git("rev-parse", "HEAD").decode().strip()
    identity = ROOT.name.lower().removesuffix(".git")
    if checkout:
        dependency = f'.package(name: "Engine", path: {json.dumps(str(ROOT))})'
        identity = "Engine"
    else:
        dependency = f'.package(url: {json.dumps(ROOT.as_uri())}, revision: "{revision}")'
    products = ", ".join(f'.product(name: "{name}", package: {json.dumps(identity)})'
                         for name in ("AegisCore", "AegisPhysics", "AegisPlatform"))
    manifest = f'''// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "RuntimeProbe", platforms: [.macOS(.v14)], dependencies: [{dependency}],
    targets: [.executableTarget(name: "RuntimeProbe", dependencies: [{products}],
        resources: [.copy("cinema.tsv")])])
'''
    (directory / "Package.swift").write_text(manifest)
    sources = directory / "Sources/RuntimeProbe"
    sources.mkdir(parents=True)
    digest = hashlib.sha256()
    for name in FILES:
        path = "Examples/RuntimeProbe/" + name
        data = (ROOT / path).read_bytes() if checkout else git("show", f"{revision}:{path}")
        (sources / name).write_bytes(data)
        digest.update(name.encode() + b"\0" + hashlib.sha256(data).digest())
    print("engine", "working tree" if checkout else revision, "client", digest.hexdigest(), flush=True)
    subprocess.run(["swift", "build", "-c", "release", "-j", "2", "--product", "RuntimeProbe"],
                   cwd=directory, check=True, timeout=900)
    if not checkout:
        pins = json.loads((directory / "Package.resolved").read_text())["pins"]
        if [p["state"]["revision"] for p in pins if p["identity"] == identity] != [revision]:
            raise ValueError("unexpected engine revision")
    subprocess.run([directory / ".build/release/RuntimeProbe"], cwd=directory, check=True, timeout=30)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkout", action="store_true", help="unpinned working-tree preflight")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="aegis-probe-") as scratch:
        run(Path(scratch), args.checkout)
