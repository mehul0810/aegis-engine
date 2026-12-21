#!/usr/bin/env python3
"""Inspect registry coverage or join validation lab and static game evidence."""
import argparse
import json
import math
import os
from pathlib import Path
import re
import runpy
import stat
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
LAB = runpy.run_path(str(ROOT / "Scripts/validation-lab.py"))
VALIDATOR = runpy.run_path(str(ROOT / "Scripts/validate-capabilities.py"))
CAPABILITY = "static_mesh_and_material_pack"
WORKLOAD = dict(id="static_scene_v5", version="1.0", kind="runtime")
LIMIT = 256 * 1024
digest = LAB["digest"]


def require(test, reason):
    if not test:
        raise ValueError(reason)


def read(path, limit=LIMIT):
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode) and 0 < info.st_size <= limit, "file bounds")
        data = stream.read(limit + 1)
        require(len(data) == info.st_size, "file changed")
        return data


def parse(data):
    obj = json.loads(data, object_pairs_hook=LAB["unique"])
    require(type(obj) is dict, "object required")
    LAB["encode"](obj)  # Reject non-finite values, even in unused fields.
    return obj


def consumer(entry_bytes, capture_bytes, engine, revision, budget, reviewed):
    entry, capture = parse(entry_bytes), parse(capture_bytes)
    registry, error = VALIDATOR["load_registry"]()
    require(not error, "registry")
    current = next(c for c in registry["capabilities"] if c["id"] == CAPABILITY)
    q = entry["qualification"]
    require(entry["id"] == CAPABILITY and entry["maturityLevel"] == 3, "wrong capability")
    current.update(maturityLevel=3, maturity="production_validated", qualification=q)
    require(not VALIDATOR["validate_document"](registry), "qualification contract")
    require(q["engineRevision"] == engine == capture["engine"] and
            q["consumer"]["revision"] == revision == capture["consumer"] and
            q["workload"] == dict(WORKLOAD, revision=revision), "mixed revisions or workload")
    require(q["acceptanceBudgets"]["sha256"] == budget and
            capture["budget"] == q["acceptanceBudgets"], "stale budget")
    require(len(q["tierResults"]) == 1, "one functional tier required")
    tier = q["tierResults"][0]
    require(tier["runEvidenceSha256"] == digest(capture_bytes) and
            capture["hardware"] == tier["hardwareReport"]["report"] and
            capture["capturedAtUTC"] == tier["capturedAtUTC"] and
            capture["scope"] == q["supportedScope"], "capture mismatch")
    require(tier["result"] == "passed" and all(g["status"] == "passed" for g in tier["gateResults"])
            and all(r["result"] == "passed" for r in q["failureRecoveryChecks"]), "incomplete gates")
    require(digest(entry_bytes) == reviewed, "untrusted candidate")
    return dict(id=WORKLOAD["id"], capability=CAPABILITY, issue=6, consumer="pass", lab="missing",
                scope="functional-only", consumerRevision=revision, budgetSHA256=budget,
                entrySHA256=reviewed, captureSHA256=digest(capture_bytes),
                hardwareSHA256=tier["hardwareReport"]["sha256"], resultSHA256=tier["resultSha256"],
                workloadVersion=WORKLOAD["version"], reviewedAtUTC=q["review"]["reviewedAtUTC"])


def report(data, engine, binary, game=None, benchmark=None):
    receipt = parse(data)
    require(set(receipt) <= {"schemaVersion", "catalogSHA256", "checkoutRevision", "device",
                             "evidenceScope", "scenarios", "status", "thermalState"}, "lab fields")
    matrix = LAB["matrix"](data, engine)
    rows = []
    for item in matrix["rows"]:
        # Do not emit raw lab results, caller paths or unreviewed registry content.
        row = {key: item[key] for key in ("id", "capability", "issue", "lab")}
        row["consumer"] = "missing"
        record = item["diagnostic"]
        if record and record["status"] == "timed_out":
            row["reason"] = "timeout"
            if "timeoutPhase" in record:
                row["timeoutPhase"] = record["timeoutPhase"]
        if record and row["lab"] == "diagnostic-only":
            product = record["command"][0]
            expected_binary = {"aegis-demo": binary, "aegis-benchmark": benchmark}[product]
            if expected_binary is None:
                row.update(lab="unsupported", reason="missing trusted binary digest")
                rows.append(row)
                continue
            require(record["binarySHA256"] == expected_binary, "wrong lab product")
            elapsed = record["elapsedMS"]
            require(type(elapsed) in (int, float) and math.isfinite(elapsed) and elapsed >= 0, "elapsed")
            if row["id"] in ("temporal", "recovery"):
                LAB["check"](row["id"], LAB["encode"](record["result"]))
            row.update(binarySHA256=expected_binary, resultSHA256=record["resultSHA256"],
                       workloadSHA256=record["workloadSHA256"], elapsedMS=elapsed)
        rows.append(row)
    expected = "passed" if all(r["status"] == "passed" for r in receipt["scenarios"]) else "incomplete"
    require(receipt["status"] == expected, "lab status")
    rows.append(game or dict(id=WORKLOAD["id"], capability=CAPABILITY, issue=6,
                             consumer="missing", lab="missing"))
    for row in rows:
        row["owner"] = "https://github.com/mehul0810/aegis-engine/issues/" + str(row["issue"])
    return dict(schemaVersion=1, mappingVersion=1, engineRevision=engine, rows=rows,
                labReceiptSHA256=matrix["receiptSHA256"], catalogSHA256=matrix["catalogSHA256"],
                labDeviceSHA256=digest(LAB["encode"](receipt["device"])),
                performance="unsupported", promotion=False)


def inventory(document, engine=None, consumer_revision=None, *, expanded_evidence=None):
    """A matching receipt identifies a tested scope. Never infer dependency or HEAD coverage."""
    packages = {}
    require(not VALIDATOR["validate_document"](document, release_packages=packages,
                                               expanded_evidence=expanded_evidence), "registry contract")
    pins = (engine, consumer_revision)
    if pins != (None, None):
        require(all(isinstance(p, str) and re.fullmatch("[0-9a-f]{40}", p) for p in pins), "pin pair")
    levels = {c["id"]: c["maturityLevel"] for c in document["capabilities"]}
    rows = []
    for entry in document["capabilities"]:
        level = entry["maturityLevel"]
        row = dict(id=entry["id"], level=level, receipt="absent",
                   lowerLevelDependencies=[d for d in entry["dependencies"] if levels[d] < 3])
        if level == 4:
            row.update(releaseSHA256=entry["releaseSHA256"], packageSHA256=packages[entry["id"]])
            qualification = entry["qualification"]
            if qualification["workload"]["kind"] == "offline_tool":
                row["offlineHostSHA256"] = VALIDATOR["_canonical_sha256"](
                    qualification["offlineRun"]["physicalHost"])
            else:
                row["hardwareByTier"] = {r["tier"]: r["hardwareReport"]["sha256"]
                                         for r in qualification["tierResults"]}
        if level >= 3:
            q = entry["qualification"]
            recorded = (q["engineRevision"], q["consumer"]["revision"])
            state = "recorded" if engine is None else ("match" if pins == recorded else "different-pins")
            if state == "different-pins":
                row["mismatchedPins"] = [name for name, requested, tested
                                         in zip(("engine", "consumer"), pins, recorded)
                                         if requested != tested]
            runs = q["tierResults"] if q["workload"]["kind"] == "runtime" else [q["offlineRun"]]
            row.update(receipt=state, engineRevision=recorded[0], consumerRevision=recorded[1],
                       workload=q["workload"], scope=q["supportedScope"], exclusions=q["exclusions"],
                       budgetSHA256=q["acceptanceBudgets"]["sha256"],
                       runSHA256=[r["runEvidenceSha256"] for r in runs],
                       reviewedAtUTC=q["review"]["reviewedAtUTC"])
        rows.append(row)
    return dict(schemaVersion=1, engineRevision=engine, consumerRevision=consumer_revision,
                counts={str(n): list(levels.values()).count(n) for n in range(5)},
                rows=rows, promotion=False)


def roadmap(changed):
    """Plan a conservative review. Neither a graph edge nor a family is approval."""
    require(len(changed) <= 128 and all(
        0 < len(p) <= 256 and "\\" not in p and all(c.isprintable() for c in p)
        and all(part not in ("", ".", "..") for part in p.split("/")) for p in changed), "paths")
    document, families = VALIDATOR["load_index"]()
    paths = {}
    summary = inventory(document, expanded_evidence=paths)
    entries = {c["id"]: c for c in document["capabilities"]}
    owners = {}
    for key, entry in entries.items():
        evidence = set(entry["evidence"]) | set(paths.get(key, []))
        if entry["maturityLevel"] >= 3:
            sha = VALIDATOR["_canonical_sha256"](entry["qualification"])
            evidence.add(f"Documentation/development/qualifications/{sha}.json")
        for path in evidence:
            owners.setdefault(path, set()).add(key)

    direct = {key for path in changed for key in owners.get(path, ())}
    unknown = sum(path not in owners for path in set(changed))
    # Evidence links describe examples. Shared build inputs can affect products
    # whose individual receipts never name the shader, package or toolchain.
    shared = any(p in ("Package.swift", "Package.resolved", "CMakeLists.txt", "VERSION")
                 or p.startswith(("Shaders/", "Configuration/", "Vendor/", ".github/workflows/"))
                 for p in changed)
    affected = set(entries) if unknown or shared else direct.copy()
    # The validated graph is acyclic. Visit prerequisites before dependants.
    order = []
    visited = set()

    def visit(key):
        if key in visited:
            return
        for parent in entries[key]["dependencies"]:
            visit(parent)
            if parent in affected:
                affected.add(key)
        visited.add(key)
        order.append(key)

    for key in entries:
        visit(key)
    for family in families:
        related = family["relatedCapabilities"]
        family["relatedLevels"] = {key: entries[key]["maturityLevel"] for key in related}
    return dict(schemaVersion=1, counts=summary["counts"], promotion=False,
                refresh=dict(unmappedPathCount=unknown, sharedInput=shared, direct=sorted(direct),
                             reviewOrder=[key for key in order if key in affected]),
                families=families, implementationRoadmap=document["implementationRoadmap"])


def roadmap_table(report):
    yield "Registered scopes by level: " + ", ".join(
        f"L{level} {count}" for level, count in report["counts"].items())
    yield "Related scopes do not qualify a whole family or a different revision."
    refresh = report["refresh"]
    if refresh["unmappedPathCount"] or refresh["sharedInput"]:
        yield "Shared or unmapped input. Review all scopes."
    if refresh["reviewOrder"]:
        yield "Review order: " + ", ".join(refresh["reviewOrder"])
    yield "Family | Issues | Related scopes | Next gate"
    for row in report["families"]:
        owners = " ".join("#" + str(i) for i in row["issues"])
        scopes = ", ".join(f"{k} L{v}" for k, v in row["relatedLevels"].items())
        yield " | ".join((row["id"], owners, scopes or "unmapped", row["nextGate"]))


def inventory_table(report):
    yield "Capability | Level | Receipt | Mismatched revisions | Release gaps if requested"
    gaps = {entry["id"]: entry["gaps"] for entry in report.get("releasePreflight", [])}
    for row in report["rows"]:
        name = row["id"]
        mismatches = ", ".join(row.get("mismatchedPins", [])) or "-"
        release = (", ".join(gaps[name]) or "none") if name in gaps else "unchecked"
        yield f"{name} | {row['level']} | {row['receipt']} | {mismatches} | {release}"
    yield "Inventory only. No approval or promotion."


def release_preflight(report, requested):
    """List evidence gaps without treating matching pins as release authority."""
    rows = {row["id"]: row for row in report["rows"]}
    require(report["engineRevision"] and report["consumerRevision"], "explicit pins")
    require(0 < len(requested) <= len(rows) and len(set(requested)) == len(requested)
            and set(requested) <= set(rows), "distinct known capabilities")
    released = [rows[name] for name in requested if "releaseSHA256" in rows[name]]
    shared_gaps = []
    if released:
        if len({row["packageSHA256"] for row in released}) > 1:
            shared_gaps.append("different-release-packages")
        tools = [row for row in released if row.get("workload", {}).get("kind") == "offline_tool"]
        if tools:
            if len(tools) != len(released):
                shared_gaps.append("mixed-release-workloads")
            if len({row["offlineHostSHA256"] for row in tools}) != 1:
                shared_gaps.append("different-offline-hosts")
        else:
            # Pairwise overlap is insufficient for a combined candidate.
            common = set(released[0]["hardwareByTier"].items())
            for row in released[1:]:
                common.intersection_update(row["hardwareByTier"].items())
            if not common:
                shared_gaps.append("no-common-hardware-report")
    result = []
    for name in requested:
        row = rows[name]
        gaps = []
        if row["receipt"] != "match":
            gaps.append(row["receipt"])
        if "releaseSHA256" not in row:
            offline = row.get("workload", {}).get("kind") == "offline_tool"
            gaps.append("missing-offline-release-dossier" if offline else "missing-release-dossier")
        else:
            gaps.extend(shared_gaps)
        if row["lowerLevelDependencies"]:
            gaps.append("dependency-below-level-three")
        result.append(dict(id=name, gaps=gaps))
    return result


class ReportParser(argparse.ArgumentParser):
    def error(self, message):
        # argparse includes the offending token, which may be a private filename.
        self.exit(2, "Invalid qualification report arguments. Use --help for usage.\n")


def main():
    parser = ReportParser(allow_abbrev=False, description=__doc__,
                          epilog="Use --inventory [--engine SHA --consumer SHA] or --roadmap [--changed PATH] [--table].")
    if sys.argv[1:2] == ["--roadmap"]:
        parser.add_argument("--roadmap", action="store_true")
        parser.add_argument("--changed", action="append", default=[], metavar="PATH")
        parser.add_argument("--table", action="store_true")
        args = parser.parse_args()
        try:
            plan = roadmap(args.changed)
            print("\n".join(roadmap_table(plan)) if args.table else LAB["encode"](plan).decode())
            return 0
        except (OSError, ValueError, KeyError, TypeError, RecursionError, OverflowError):
            print('{"schemaVersion":1,"status":"rejected","check":"registry or changed paths"}')
            return 2
    if sys.argv[1:2] == ["--inventory"]:
        parser.add_argument("--inventory", action="store_true")
        parser.add_argument("--table", action="store_true")
        parser.add_argument("--engine")
        parser.add_argument("--consumer")
        parser.add_argument("--release-scope", action="append", metavar="CAPABILITY")
        args = parser.parse_args()
        try:
            document, error = VALIDATOR["load_registry"]()
            require(error is None, "registry")
            inventory_result = inventory(document, args.engine, args.consumer)
            if args.release_scope:
                inventory_result["releasePreflight"] = release_preflight(inventory_result, args.release_scope)
            if args.table:
                print("\n".join(inventory_table(inventory_result)))
            else:
                print(LAB["encode"](inventory_result).decode())
            if any(item["gaps"] for item in inventory_result.get("releasePreflight", [])):
                return 1
            return 0
        except (ValueError, KeyError, TypeError, AttributeError, RecursionError, OverflowError):
            print('{"schemaVersion":1,"status":"rejected","check":"registry, pin pair and requested scopes"}')
            return 2
    parser.add_argument("lab")
    parser.add_argument("--binary-sha256", required=True)
    parser.add_argument("--benchmark-sha256")
    for option in ("candidate", "capture", "consumer", "budget", "reviewed-sha256"):
        parser.add_argument("--" + option)
    parser.add_argument("--table", action="store_true")
    args = parser.parse_args()
    stage = "checkout"
    try:
        engine = LAB["capture"](["/usr/bin/git", "rev-parse", "HEAD"], 5).decode().strip()
        stage = "pins"
        game = None
        fields = [args.candidate, args.capture, args.consumer, args.budget, args.reviewed_sha256]
        require(re.fullmatch("[0-9a-f]{64}", args.binary_sha256), "binary digest")
        if args.benchmark_sha256 is not None:
            require(re.fullmatch("[0-9a-f]{64}", args.benchmark_sha256), "benchmark digest")
        if any(v is not None for v in fields):
            require(all(fields), "incomplete expectation")
            stage = "consumer"
            game = consumer(read(args.candidate), read(args.capture), engine, args.consumer,
                            args.budget, args.reviewed_sha256)
        stage = "lab-file"
        data = read(args.lab, LAB["LIMIT"])
        stage = "lab-validation"
        result = report(data, engine, args.binary_sha256, game, args.benchmark_sha256)
        if args.table:
            print("Workload | Issue | Lab | Consumer | Owner")
            for row in result["rows"]:
                print("{id} | #{issue} | {lab} | {consumer} | {owner}".format(**row))
            print("Functional evidence only. No performance decision or promotion.")
        else:
            print(LAB["encode"](result).decode())
        return int(any(r["lab"] == "fail" for r in result["rows"]))
    except (OSError, ValueError, TypeError, KeyError, IndexError, AttributeError, OverflowError, RecursionError,
            subprocess.TimeoutExpired) as error:
        # Report only fixed labels. Paths and exception messages may contain private evidence.
        if isinstance(error, (TimeoutError, subprocess.TimeoutExpired)):
            stage += "-timeout"
        rejection = dict(schemaVersion=1, status="rejected", check=stage)
        if (stage == "checkout-timeout" and isinstance(error, LAB["CaptureTimeout"])
                and error.phase in LAB["CaptureTimeout"].phases):
            rejection["phase"] = error.phase
            if (error.phase == "output" and type(error.child_exited) is bool
                    and type(error.received_output) is bool):
                rejection.update(childExited=error.child_exited, receivedOutput=error.received_output)
        print(json.dumps(rejection))
        return 2


if __name__ == "__main__":
    sys.exit(main())
