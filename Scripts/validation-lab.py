#!/usr/bin/env python3
"""Development-only catalog. A request selects known IDs, never executable paths."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import selectors
import signal
import stat
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
BIN = ROOT / ".build/release"
LIMIT = 65536
VERSION = 1
TIMEOUT = 30


def scenario(title, capability, issue, flag=None, status="implemented", tool="aegis-demo"):
    return dict(title=title, capability=capability, issue=issue, status=status,
                command=[tool, flag] if flag else [], seed=None, input="built-in synthetic fixture")


CATALOG = {
    "temporal": scenario("Temporal reset and image parity", "temporal_reconstruction_and_metalfx", 10, "--temporal-lab-check"),
    "recovery": scenario("Asynchronous sector traversal and reset", "generic_world_streaming", 11, "--async-sector-route-check"),
    "rig": scenario("Rig playback controls", "skeletal_animation_runtime", 80, "--rig-clip-check"),
    "weather": scenario("Weather transitions", "environment_simulation", 17, "--snapshot-weather-check"),
    "exposure": scenario("HDR exposure adaptation", "pbr_materials_and_hdr", 7, "--exposure-transition-check"),
    "crossing": scenario("World upload and rebase timings", "generic_world_streaming", 11,
                         "--world-crossing-check", "diagnostic-only", "aegis-benchmark"),
    "materials": scenario("Material response", "pbr_materials_and_hdr", 97,
                          "--material-check", "diagnostic-only", "aegis-benchmark"),
    "residency": scenario("Temporal residency and teardown", "resource_accounting_and_residency", 4,
                          "--temporal-residency-report", "diagnostic-only"),
    "vehicles": scenario("Integrated vehicle recovery", "production_physics", 13, status="blocked"),
    "navigation": scenario("Cross-sector NPC navigation", "entity_component_system", 35, status="unavailable"),
    "adaptive": scenario("Device adaptive limits", "hardware_adaptive_quality", 127, "--adaptive-report", "diagnostic-only"),
}


def encode(value):
    return json.dumps(value, sort_keys=True, allow_nan=False, separators=(",", ":")).encode()


def digest(data):
    return hashlib.sha256(data).hexdigest()


def unique(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("duplicate field")
    return result


def select(ids):
    if (type(ids) is not list or not 1 <= len(ids) <= len(CATALOG)
            or any(type(item) is not str or item not in CATALOG for item in ids)
            or len(set(ids)) != len(ids)):
        raise ValueError("expected distinct catalog IDs")
    return ids


def manifest(data):
    if len(data) > 4096:
        raise ValueError("request exceeds 4096 bytes")
    obj = json.loads(data, object_pairs_hook=unique)
    if (type(obj) is not dict or set(obj) != {"schemaVersion", "scenarios"}
            or type(obj["schemaVersion"]) is not int or obj["schemaVersion"] != VERSION):
        raise ValueError("invalid request schema")
    return select(obj["scenarios"])


class CaptureTimeout(TimeoutError):
    phases = ("launch", "output", "exit")

    def __init__(self, phase, *, child_exited=None, received_output=None):
        super().__init__()
        self.phase = phase
        self.child_exited = child_exited
        self.received_output = received_output


def checkout_git():
    # Avoid the macOS developer-tool dispatcher when the system CLI tools
    # are installed. Never search PATH or retry a failed lookup with another Git.
    binary = Path("/Library/Developer/CommandLineTools/usr/bin/git")
    if sys.platform == "darwin":
        try:
            for component in [*reversed(binary.parents), binary]:
                info = component.lstat()
                if info.st_uid or info.st_mode & 0o022 or stat.S_ISLNK(info.st_mode):
                    return "/usr/bin/git"
            if stat.S_ISREG(info.st_mode) and info.st_mode & 0o111:
                return str(binary)
        except OSError:
            pass
    return "/usr/bin/git"


def checkout_revision():
    raw = capture([checkout_git(), "--git-dir=.git", "rev-parse", "--verify", "HEAD^{commit}"],
                  5, checkout=True)
    if not re.fullmatch(rb"[0-9a-f]{40}\n", raw):
        raise ValueError("invalid checkout revision")
    return raw[:-1].decode("ascii")


def capture(argv, timeout=TIMEOUT, evidence=None, *, checkout=False):
    # Each scenario is a direct, fixed binary. No shell or descendant build.
    end = time.monotonic() + timeout
    env = {k: v for k, v in os.environ.items() if not k.startswith("AEGIS_")}
    if checkout:
        env = {k: v for k, v in env.items() if not k.startswith("GIT_")}
        env.update(GIT_NO_LAZY_FETCH="1", GIT_NO_REPLACE_OBJECTS="1", GIT_TERMINAL_PROMPT="0")
    if evidence:
        env["AEGIS_WEATHER_EVIDENCE_DIR"] = evidence
    with subprocess.Popen(argv, cwd=ROOT, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, start_new_session=True) as process:
        try:
            if time.monotonic() >= end:
                raise CaptureTimeout("launch")
            data = bytearray()
            # Read the pipe itself even when a short-lived command exits without
            # a readiness notification. Never block on an inherited writer.
            os.set_blocking(process.stdout.fileno(), False)
            with selectors.DefaultSelector() as poll:
                poll.register(process.stdout, selectors.EVENT_READ)
                while True:
                    remaining = end - time.monotonic()
                    if remaining <= 0:
                        # Observe before cleanup. A direct child can exit while
                        # another writer holds the pipe. Neither case admits data.
                        raise CaptureTimeout("output", child_exited=process.poll() is not None,
                                             received_output=bool(data))
                    try:
                        chunk = os.read(process.stdout.fileno(), 8192)
                    except BlockingIOError:
                        poll.select(min(remaining, 0.1))
                        continue
                    if not chunk:
                        break
                    data.extend(chunk)
                    if len(data) > LIMIT:
                        raise ValueError("output limit")
            # EOF does not imply successful exit. Check status directly without
            # depending on an exit notification or granting a new timeout.
            while True:
                remaining = end - time.monotonic()
                if remaining <= 0:
                    raise CaptureTimeout("exit")
                status = process.poll()
                if status is not None:
                    if time.monotonic() >= end:
                        raise CaptureTimeout("exit")
                    break
                time.sleep(min(remaining, 0.01))
            if status:
                raise ValueError("workload rejected")
            if not data.strip():
                raise ValueError("empty result")
            return bytes(data)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()


def weather(argv):
    with tempfile.TemporaryDirectory() as directory:
        if capture(argv, evidence=directory).strip() != b"Weather Metal check passed.":
            raise ValueError("weather check failed")
        images = {}
        for name in ("clear", "control", "storm"):
            with (Path(directory) / (name + ".png")).open("rb") as stream:
                data = stream.read(4 * 1024 * 1024 + 1)
            if (len(data) > 4 * 1024 * 1024 or not data.startswith(b"\x89PNG\r\n\x1a\n")
                    or data[16:24] != bytes.fromhex("000003c00000021c")):
                raise ValueError("invalid image")
            images[name] = digest(data)
        result = {"pngSHA256": images, "width": 960, "height": 540}
        validate_weather(result)
        return result


def validate_weather(result):
    # A valid digest of a supplied result does not establish the image control.
    images = result.get("pngSHA256") if isinstance(result, dict) else None
    if (not isinstance(images, dict) or set(images) != {"clear", "control", "storm"}
            or any(not isinstance(value, str) or not re.fullmatch("[0-9a-f]{64}", value)
                   for value in images.values())
            or any(type(result.get(key)) is not int or result[key] != expected
                   for key, expected in (("width", 960), ("height", 540)))):
        raise ValueError("invalid weather receipt")
    if images["control"] == images["storm"]:
        raise ValueError("weather did not change")


def check(name, data):
    if name == "materials":
        return {"outputSHA256": digest(data)}
    result = json.loads(data, object_pairs_hook=unique)
    if name == "temporal":
        if (any(result.get(k) is not True for k in ("resetExact", "abandonedExact", "gameplayBypassExact",
                                                    "pendingPredecessorExact", "resizeWaitedForPending"))
                or result["initialContributed"] != 0 or result["resizeInitialContributed"] != 0
                or min(result["pairedContributed"], result["resizePairedContributed"]) <= 100):
            raise ValueError("temporal reference mismatch")
    elif name == "recovery":
        if ([x["sector"] for x in result] != [0, 1, 2, 1, 0] or result[0] != result[-1]
                or result[2]["complete"] is not True or result[0]["complete"] is not False
                or any(not 1 <= x["residentSectors"] <= 3 for x in result)):
            raise ValueError("recovery mismatch")
    return result


def run(name):
    item = CATALOG[name]
    record = dict(id=name, workloadSHA256=digest(encode(item)), seed=item["seed"],
                  input=item["input"], status=item["status"], command=item["command"])
    if not item["command"]:
        return record
    binary = BIN / item["command"][0]
    if not binary.is_file():
        return dict(record, status="unavailable", reason="build release products first")
    start = time.monotonic()
    try:
        h = hashlib.sha256()
        with binary.open("rb") as stream:
            for part in iter(lambda: stream.read(1024 * 1024), b""):
                h.update(part)
        record["binarySHA256"] = h.hexdigest()
        def sample():
            argv = [binary, item["command"][1]]
            return weather(argv) if name == "weather" else check(name, capture(argv))
        result = sample()
        if name in ("temporal", "recovery"):
            if encode(sample()) != encode(result):
                raise ValueError("replay mismatch")
            record["repeatExact"] = True
        encoded = encode(result)
        record.update(status="passed", resultSHA256=digest(encoded))
        if len(encoded) <= 8192:
            record["result"] = result
    except (TimeoutError, subprocess.TimeoutExpired) as error:
        record.update(status="timed_out")
        if isinstance(error, CaptureTimeout) and error.phase in CaptureTimeout.phases:
            record["timeoutPhase"] = error.phase
    except (OSError, ValueError, KeyError, TypeError, AttributeError, RecursionError, IndexError):
        record.update(status="failed")
    record["elapsedMS"] = round(1000 * (time.monotonic() - start), 3)
    return record


def compare(baseline, candidate):
    for key in ("schemaVersion", "catalogSHA256", "device", "evidenceScope"):
        if baseline[key] != candidate[key]:
            raise ValueError("incompatible reports")
    if baseline["status"] != "passed" or candidate["status"] != "passed":
        raise ValueError("incomplete report")
    rows = baseline["scenarios"]
    if [row["id"] for row in rows] != [row["id"] for row in candidate["scenarios"]]:
        raise ValueError("different selection")
    for before, after in zip(rows, candidate["scenarios"]):
        if (before["status"] != "passed" or before["workloadSHA256"] != after["workloadSHA256"]
                or before["id"] not in ("temporal", "recovery", "weather")):
            raise ValueError("unsupported comparison")
        if digest(encode(before["result"])) != before["resultSHA256"]:
            raise ValueError("invalid baseline digest")
        if before["id"] == "weather":
            validate_weather(before["result"])
            validate_weather(after["result"])
        after["matchesBaseline"] = before["resultSHA256"] == after["resultSHA256"]
        after["baselineBinarySHA256"] = before["binarySHA256"]
        if not after["matchesBaseline"]:
            candidate["status"] = "different"


def consumer_gate(name):
    return dict(id=f"aegis.issue-{CATALOG[name]['issue']}.{name}", version="1", kind="runtime")


def matches_gate(name, workload):
    return all(workload.get(k) == v for k, v in consumer_gate(name).items())


def attach_consumer(row, name, revision, qualification):
    # A capability can be qualified for a different workload than this lab row.
    if not matches_gate(name, qualification["workload"]):
        return
    if qualification["engineRevision"] != revision:
        raise ValueError("mixed revisions")
    row.update(consumer="pass", consumerPin=qualification["consumer"],
               workload=qualification["workload"], evidence=qualification["evidence"])


def matrix(data, revision):
    import runpy
    if len(data) > LIMIT:
        raise ValueError("oversized receipt")
    receipt = json.loads(data, object_pairs_hook=unique)
    if (type(receipt) is not dict or type(receipt.get("schemaVersion")) is not int
            or receipt["schemaVersion"] != VERSION or receipt["evidenceScope"] != "synthetic"
            or receipt["catalogSHA256"] != digest(encode(CATALOG))
            or receipt["checkoutRevision"] != revision or not re.fullmatch("[a-f0-9]{40}", revision)
            or not isinstance(receipt["device"], dict)
            or not all(isinstance(receipt["device"].get(k), str) and receipt["device"][k]
                       for k in ("os", "architecture", "chip"))):
        raise ValueError("wrong lab provenance")
    records = receipt["scenarios"]
    if type(records) is not list or not 1 <= len(records) <= len(CATALOG):
        raise ValueError("invalid scenarios")
    selected = dict(zip(select([r["id"] for r in records]), records))
    validator = runpy.run_path(str(ROOT / "Scripts/validate-capabilities.py"))
    registry, error = validator["load_registry"]()
    if error or validator["validate_document"](registry):
        raise ValueError("invalid registry, run validate-capabilities.py for details")
    caps = {c["id"]: c for c in registry["capabilities"]}
    rows = []
    for name, item in CATALOG.items():
        record = selected.get(name)
        state = "missing"
        if record is not None:
            status = record["status"]
            if "timeoutPhase" in record and (status != "timed_out" or record["timeoutPhase"] not in CaptureTimeout.phases):
                raise ValueError("invalid timeout phase")
            state = {"passed": "diagnostic-only", "failed": "fail", "timed_out": "fail",
                     "unsupported": "unsupported", "blocked": "skipped",
                     "unavailable": "skipped"}[status]
            if status != "unsupported" and record["workloadSHA256"] != digest(encode(item)):
                raise ValueError("changed workload")
            if status == "passed":
                if (not item["command"] or record["command"] != item["command"]
                        or any(not re.fullmatch("[a-f0-9]{64}", record[k])
                               for k in ("binarySHA256", "resultSHA256"))
                        or ("result" in record and digest(encode(record["result"])) != record["resultSHA256"])
                        or (name in ("temporal", "recovery") and record["repeatExact"] is not True)):
                    raise ValueError("invalid diagnostic receipt")
                if name == "weather":
                    validate_weather(record.get("result"))
        cap = caps[item["capability"]]
        row = dict(id=name, capability=cap["id"], issue=item["issue"], lab=state,
                   consumer="missing", requiredWorkload=consumer_gate(name), diagnostic=record)
        if cap["maturityLevel"] == 3:
            attach_consumer(row, name, revision, cap["qualification"])
        rows.append(row)
    return dict(schemaVersion=1, revision=revision, receiptSHA256=digest(data),
                catalogSHA256=receipt["catalogSHA256"], device=receipt["device"], rows=rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("action", choices=("list", "inspect", "run", "manifest", "compare", "matrix", "table"))
    parser.add_argument("ids", nargs="*")
    args = parser.parse_args()
    report = dict(schemaVersion=VERSION, evidenceScope="synthetic")
    try:
        if args.action in ("matrix", "table"):
            if args.ids:
                raise ValueError("read a receipt from stdin")
            report = matrix(sys.stdin.buffer.read(LIMIT + 1),
                            checkout_revision())
            if args.action == "matrix":
                print(encode(report).decode())
            else:
                print("Workload | Capability | Issue | Lab | Qualified consumer")
                for row in report["rows"]:
                    print("{id} | {capability} | #{issue} | {lab} | {consumer}".format(**row))
            return 0
        baseline = None
        if args.action == "compare":
            if args.ids:
                raise ValueError("read one baseline from stdin")
            data = sys.stdin.buffer.read(LIMIT + 1)
            if len(data) > LIMIT:
                raise ValueError("baseline too large")
            baseline = json.loads(data, object_pairs_hook=unique)
            ids = select([r["id"] for r in baseline["scenarios"]])
            if not set(ids) <= {"temporal", "recovery", "weather"}:
                raise ValueError("not deterministic")
        elif args.action == "manifest":
            if args.ids:
                raise ValueError("read manifest from stdin")
            ids = manifest(sys.stdin.buffer.read(4097))
        elif args.action == "list":
            if args.ids:
                raise ValueError("list takes no IDs")
            ids = list(CATALOG)
        else:
            ids = select(args.ids)
        if args.action in ("list", "inspect"):
            report["scenarios"] = [dict(id=i, **CATALOG[i]) for i in ids]
        else:
            report["checkoutRevision"] = checkout_revision()
            report["device"] = dict(architecture=platform.machine(), os=platform.mac_ver()[0],
                                    chip=capture(["/usr/sbin/sysctl", "-n", "machdep.cpu.brand_string"], 5).decode().strip())
            demo = BIN / "aegis-demo"
            if demo.is_file():
                hardware = json.loads(capture([demo, "--hardware-report"]))
                report["device"].update(gpu=hardware.get("gpu"), memoryBytes=hardware["physicalMemoryBytes"])
                report["thermalState"] = hardware.get("thermalState")
            report["catalogSHA256"] = digest(encode(CATALOG))
            report["scenarios"] = []
            for i in ids:
                if (demo.is_file() and not report["device"].get("gpu")
                        and i in {"temporal", "weather", "exposure", "crossing", "materials", "residency"}):
                    report["scenarios"].append(dict(id=i, status="unsupported", reason="no Metal device"))
                else:
                    report["scenarios"].append(run(i))
            states = [r["status"] for r in report["scenarios"]]
            report["status"] = "passed" if all(s == "passed" for s in states) else "incomplete"
        if baseline is not None:
            compare(baseline, report)
        print(encode(report).decode())
        return int(report.get("status") in ("incomplete", "different"))
    except (OSError, ValueError, KeyError, TypeError, RecursionError, subprocess.TimeoutExpired):
        print('{"schemaVersion":1,"status":"invalid_request_or_environment"}')
        return 2


if __name__ == "__main__":
    def interrupt(*_):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, interrupt)
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        print('{"schemaVersion":1,"status":"canceled"}')
        sys.exit(130)
