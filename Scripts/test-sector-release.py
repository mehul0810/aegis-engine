#!/usr/bin/env python3
"""Exercise optimized cross-module specialization of the sector window on macOS."""
from pathlib import Path
import shutil
import subprocess
import tempfile


# Keep the wrapper generic and the executable testable. An in-module test
# or a debug build does not reproduce the private metadata link failure.
MANIFEST = """// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "SectorLinkCheck", platforms: [.macOS(.v14)], targets: [
    .target(name: "Core"),
    .executableTarget(name: "Viewer", dependencies: ["Core"]),
    .testTarget(name: "ViewerTests", dependencies: ["Viewer"])
])
"""

CLIENT = """import Core

struct Sector: Hashable { let x, z: Int }

struct Terrain<Payload> {
    typealias Window = WorldSectorWindow<Sector, Payload>
    private var storage = Window(maximumSectors: 16, maximumSectorBytes: 128,
                                 maximumResidentBytes: 2048)!

    func admitting(_ sectors: [Sector], upload: (Sector) throws -> Payload) throws -> Self {
        var next = self
        let entries = sectors.map {
            Window.Request(id: $0, origin: WorldPosition(meters: [Double($0.x), 0, Double($0.z)])!,
                           residentBytes: 128)
        }
        try next.storage.reconcile(entries) { try upload($0.id) }
        return next
    }

    func read(_ id: Sector) -> Payload? { storage.payload(for: id) }
}

let key = Sector(x: 10, z: 11)
print(try Terrain<Int>().admitting([key]) { $0.x }.read(key)!)
"""

TEST = """import XCTest
@testable import Viewer

final class SectorReleaseTests: XCTestCase {
    func testResident() throws {
        let location = Sector(x: 10, z: 11)
        let loaded = try Terrain<Int>().admitting([location]) { $0.z }
        XCTAssertEqual(loaded.read(location), 11)
        XCTAssertThrowsError(try loaded.admitting([location, location]) { $0.x })
        XCTAssertEqual(loaded.read(location), 11)
    }
}
"""


def run(package):
    core = Path(__file__).resolve().parents[1] / "Sources/Core"
    sources = package / "Sources/Core"
    sources.mkdir(parents=True)
    for name in ("WorldPosition.swift", "WorldSectorWindow.swift"):
        shutil.copyfile(core / name, sources / name)
    for name, contents in (("Package.swift", MANIFEST), ("Sources/Viewer/main.swift", CLIENT),
                           ("Tests/ViewerTests/Probe.swift", TEST)):
        path = package / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(contents, encoding="utf-8")
    subprocess.run(["swift", "test", "-c", "release", "-j", "2"], cwd=package,
                   check=True, timeout=300)
    result = subprocess.check_output([package / ".build/release/Viewer"], cwd=package, timeout=10)
    if result.strip() != b"10":
        raise ValueError("unexpected sector payload")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="aegis-sector-release-") as directory:
        run(Path(directory))
