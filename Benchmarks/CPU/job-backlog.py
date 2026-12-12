"""Build a temporary optimized scheduler probe. Print per-trial CSV timings in ns."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
source = (root / "Sources/Core/EngineJobSystem.swift").read_text()
marker = """        lock.lock()
        defer { lock.unlock() }
        guard dependencies.count"""
if source.count(marker) != 1:
    raise SystemExit("Expected exactly one submit lock site")
probe = """        lock.lock()
        let acquired = DispatchTime.now().uptimeNanoseconds
        defer {
            submitLockNS = DispatchTime.now().uptimeNanoseconds - acquired
            lock.unlock()
        }
        guard dependencies.count"""
with tempfile.TemporaryDirectory() as scratch:
    copy = Path(scratch) / "EngineJobSystem.swift"
    copy.write_text(source.replace(marker, probe))
    binary = Path(scratch) / "probe"
    subprocess.run(["swiftc", "-O", "-swift-version", "6", "-parse-as-library",
                    "-module-cache-path", str(root / ".build/job-probe-cache"),
                    str(copy), str(Path(__file__).with_name("JobBacklog.swift")),
                    "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True, timeout=240)
