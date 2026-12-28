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
import tempfile

ROOT = Path(__file__).resolve().parents[1]
LAB = runpy.run_path(str(ROOT / "Scripts/validation-lab.py"))
VALIDATOR = runpy.run_path(str(ROOT / "Scripts/validate-capabilities.py"))
PRESENTED = runpy.run_path(str(ROOT / "Scripts/evaluate-presented-session.py"))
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


class AuditMismatch(ValueError):
    """A well-formed candidate does not match the supplied evidence."""


def match(condition, reason):
    if not condition:
        raise AuditMismatch(reason)


def runtime_identity(entry, tier, engine, consumer_revision, package, hardware):
    for value, length in ((engine, 40), (consumer_revision, 40), (package, 64), (hardware, 64)):
        require(isinstance(value, str) and re.fullmatch(f"[0-9a-f]{{{length}}}", value), "digest")
    require(isinstance(tier, str) and 0 < len(tier) <= 128, "tier")
    q = entry["qualification"]
    match(entry["maturityLevel"] >= 3 and q["workload"]["kind"] == "runtime", "runtime-qualification")
    match((q["engineRevision"], q["consumer"]["revision"]) == (engine, consumer_revision), "pins")
    match(tier in q["requiredTiers"], "tier")
    match(any(r["tier"] == tier and r["hardwareReport"]["sha256"] == hardware
              for r in q["tierResults"]), "hardware")
    return q


def prepare_runtime(entry, profile_path, frozen_at, *, tier, engine, consumer_revision, package, hardware):
    """Derive the candidate before any control or presentation trace is collected."""
    q = runtime_identity(entry, tier, engine, consumer_revision, package, hardware)
    require(VALIDATOR["_parse_qualification_utc_timestamp"](frozen_at), "freeze")
    profile, profile_digest = PRESENTED["read_profile"](profile_path)
    limits = dict(frozenAtUTC=frozen_at, **{key: profile[key] for key in
                                           ("p99FrameMS", "peakResidentBytes", "growthBytes")})
    require(type(limits["peakResidentBytes"]) is int and limits["p99FrameMS"] >= 0.000001
            and max(limits["peakResidentBytes"], limits["growthBytes"]) <= VALIDATOR["MAX_QUALIFICATION_INTEGER"],
            "limits")
    candidate = VALIDATOR["runtime_candidate"](
        VALIDATOR["_canonical_sha256"](q), package, tier,
        dict(hardwareSHA256=hardware, profileSHA256=profile_digest, limits=limits))
    return dict(schemaVersion=1, status="prepared", capability=entry["id"], candidate=candidate,
                candidateSHA256=VALIDATOR["_canonical_sha256"](candidate), promotion=False)


def audit_runtime(entry, dossier_bytes, profile_path, sessions, *, tier, engine, consumer_revision,
                  package, hardware, reviewed, profile_digest, require_bound=False):
    """Re-evaluate one tier's traces; supplied identities are not authenticated."""
    q = runtime_identity(entry, tier, engine, consumer_revision, package, hardware)
    for value in (reviewed, profile_digest):
        require(isinstance(value, str) and re.fullmatch("[0-9a-f]{64}", value), "digest")
    require(len(sessions) == 3, "sessions")
    require(all(type(rss) is int and 0 < rss <= 2**63 - 1 for _, rss in sessions), "rss")

    dossier = VALIDATOR["_decode_document"](dossier_bytes)
    require(type(dossier) is dict, "dossier")
    dossier_digest = VALIDATOR["_canonical_sha256"](dossier)
    match(dossier_digest == reviewed, "reviewed-dossier")
    if entry["maturityLevel"] == 4:
        match(entry["releaseSHA256"] == reviewed, "registered-dossier")
    match(dossier.get("packageSHA256") == package, "package")
    # Reuse the authoritative validator on a private temporary copy. It
    # validates the draft without changing the registry or publishing it.
    with tempfile.TemporaryDirectory(prefix="aegis-release-audit-") as directory:
        folder = Path(directory) / "Documentation/development/release-evidence"
        folder.mkdir(parents=True)
        (folder / (dossier_digest + ".json")).write_bytes(dossier_bytes)
        errors = []
        VALIDATOR["_validate_release"](dict(entry, releaseSHA256=dossier_digest),
                                       Path(directory), "candidate", errors)
        match(not errors, "dossier-contract")
    selected = dossier["tiers"][tier]
    bound = dossier["schemaVersion"] == VALIDATOR["RUNTIME_BOUND_VERSION"]
    match(bound or not require_bound, "unbound-runtime-receipts")
    if bound:
        match(selected["profileSHA256"] == profile_digest, "bound-profile")
    limits = selected["limits"]
    if bound:
        frozen = prepare_runtime(entry, profile_path, limits["frozenAtUTC"], tier=tier, engine=engine,
                                 consumer_revision=consumer_revision, package=package, hardware=hardware)
        match(frozen["candidateSHA256"] == selected["sessions"][0]["candidateSHA256"], "frozen-candidate")
    else:
        profile, actual_digest = PRESENTED["read_profile"](profile_path)
        match(actual_digest == profile_digest, "profile")
        match(all(profile[k] == limits[k] for k in ("p99FrameMS", "peakResidentBytes", "growthBytes")), "limits")
    qualified = VALIDATOR["_parse_qualification_utc_timestamp"](q["review"]["reviewedAtUTC"])
    outputs = []
    for index, ((trace, rss), recorded, duration) in enumerate(zip(
            sessions, selected["sessions"], VALIDATOR["RELEASE_MIN_SECONDS"])):
        start = VALIDATOR["_parse_qualification_utc_timestamp"](recorded["startUTC"])
        end = VALIDATOR["_parse_qualification_utc_timestamp"](recorded["endUTC"])
        match(start >= qualified, "session-before-qualification")
        binding = dict(candidate=recorded["candidateSHA256"], session=index + 1) if bound else {}
        result = PRESENTED["evaluate"](profile_path, Path(trace), duration, rss, **binding)
        match(result["profileSHA256"] == profile_digest, "profile")
        match(result["captureSHA256"] == recorded["captureSHA256"], "capture")
        if bound:
            match(result["frameTimesSHA256"] == recorded["frameTimesSHA256"], "frame-times")
        match(not result["failed"], "budget")
        match((end - start).total_seconds() >= result["seconds"], "duration")
        match(all(result[key] == recorded[key] for key in
                  ("p99FrameMS", "peakResidentBytes", "growthBytes")), "measurements")
        outputs.append(dict(session=index + 1, captureSHA256=result["captureSHA256"],
                            seconds=result["seconds"], fps=result["fps"]))
    return dict(schemaVersion=1, status="consistent", capability=entry["id"], tier=tier,
                dossierVersion=dossier["schemaVersion"],
                candidateSHA256=selected["sessions"][0]["candidateSHA256"] if bound else None,
                dossierSHA256=dossier_digest, profileSHA256=profile_digest, sessions=outputs,
                unverified=["package-identity", "hardware-identity", "utc-provenance",
                            "workload-identity", "profile-freeze", "presented-frame-origin",
                            "trace-completeness", "process-completion",
                            "maximum-rss-source", "independent-review", "control-artifacts"]
                           + ([] if bound else ["candidate-binding"]),
                promotion=False)


def consumer(entry_bytes, capture_bytes, engine, revision, budget, reviewed, *, scenario=None):
    # Scope selection comes from the fixed catalog, never from candidate data.
    if scenario is None:
        capability, issue, workload, row_id = CAPABILITY, 6, WORKLOAD, WORKLOAD["id"]
    else:
        require(scenario in LAB["CATALOG"], "unknown mapped scenario")
        item = LAB["CATALOG"][scenario]
        capability, issue = item["capability"], item["issue"]
        workload, row_id = LAB["consumer_gate"](scenario), scenario
    for value, length in ((engine, 40), (revision, 40), (budget, 64), (reviewed, 64)):
        require(isinstance(value, str) and re.fullmatch(f"[0-9a-f]{{{length}}}", value), "digest")
    require(digest(entry_bytes) == reviewed, "untrusted candidate")
    entry, capture = parse(entry_bytes), parse(capture_bytes)
    registry, error = VALIDATOR["load_registry"]()
    require(not error, "registry")
    current = next((c for c in registry["capabilities"] if c["id"] == capability), None)
    require(current is not None, "unknown mapped capability")
    q = entry["qualification"]
    require(entry["id"] == capability and type(entry["maturityLevel"]) is int
            and entry["maturityLevel"] == 3, "wrong capability")
    current.update(maturityLevel=3, maturity="production_validated", qualification=q)
    require(not VALIDATOR["validate_document"](registry), "qualification contract")
    require(q["engineRevision"] == engine == capture["engine"] and
            q["consumer"]["revision"] == revision == capture["consumer"] and
            q["workload"] == dict(workload, revision=revision), "mixed revisions or workload")
    require(q["acceptanceBudgets"]["sha256"] == budget and
            capture["budget"] == q["acceptanceBudgets"], "stale budget")
    require(len(q["tierResults"]) == 1, "one functional tier required")
    tier = q["tierResults"][0]
    require(tier["runEvidenceSha256"] == digest(capture_bytes) and
            capture["hardware"] == tier["hardwareReport"]["report"] and
            capture["capturedAtUTC"] == tier["capturedAtUTC"] and
            capture["scope"] == q["supportedScope"], "capture mismatch")
    if scenario is not None:
        require(capture["workload"] == q["workload"] and capture["tier"] == tier["tier"]
                and capture["outputMode"] == tier["outputMode"], "capture workload or tier mismatch")
    require(tier["result"] == "passed" and all(g["status"] == "passed" for g in tier["gateResults"])
            and all(r["result"] == "passed" for r in q["failureRecoveryChecks"]), "incomplete gates")
    return dict(id=row_id, capability=capability, issue=issue, consumer="pass", lab="missing",
                scope="functional-only", consumerRevision=revision, budgetSHA256=budget,
                entrySHA256=reviewed, captureSHA256=digest(capture_bytes),
                hardwareSHA256=tier["hardwareReport"]["sha256"], resultSHA256=tier["resultSha256"],
                workloadId=workload["id"], workloadVersion=workload["version"],
                reviewedAtUTC=q["review"]["reviewedAtUTC"])


def report(data, engine, binary, game=None, benchmark=None, *, mapped_games=(), rejected_mapped=None):
    receipt = parse(data)
    require(set(receipt) <= {"schemaVersion", "catalogSHA256", "checkoutRevision", "device",
                             "evidenceScope", "scenarios", "status", "thermalState"}, "lab fields")
    matrix = LAB["matrix"](data, engine)
    rows = []
    require(len(mapped_games) <= len(LAB["CATALOG"]), "mapped candidate limit")
    cases = {candidate["id"]: candidate for candidate in mapped_games}
    require(len(cases) == len(mapped_games) and set(cases) <= set(LAB["CATALOG"]), "duplicate or unknown mapped candidate")
    rejected = {} if rejected_mapped is None else rejected_mapped
    require(type(rejected) is dict and len(rejected) <= len(LAB["CATALOG"])
            and set(rejected) <= set(LAB["CATALOG"]) and not (set(rejected) & set(cases))
            and all(reason in ("receipt-unavailable", "contract-rejected") for reason in rejected.values()),
            "invalid rejected mapped candidate")
    for item in matrix["rows"]:
        # Do not emit raw lab results, caller paths or unreviewed registry content.
        row = {key: item[key] for key in ("id", "capability", "issue", "lab")}
        row["consumer"] = "missing"
        if row["id"] in rejected:
            row.update(consumer="rejected", consumerReason=rejected[row["id"]])
        candidate = cases.get(row["id"])
        if candidate is not None:
            require(candidate["capability"] == row["capability"] and candidate["issue"] == row["issue"]
                    and candidate["consumer"] == "pass", "mapped candidate mismatch")
            # Only validated consumer provenance. Never replace the lab verdict.
            for key in ("consumer", "scope", "consumerRevision", "budgetSHA256", "entrySHA256",
                        "captureSHA256", "hardwareSHA256", "resultSHA256", "workloadId",
                        "workloadVersion", "reviewedAtUTC"):
                row[key] = candidate[key]
            row["consumerResultSHA256"] = candidate["resultSHA256"]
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
            # Keep v1 precedence for legacy readers. Named digests never change owners.
            row.update(binarySHA256=expected_binary, resultSHA256=record["resultSHA256"],
                       labResultSHA256=record["resultSHA256"],
                       workloadSHA256=record["workloadSHA256"], elapsedMS=elapsed)
        rows.append(row)
    expected = "passed" if all(r["status"] == "passed" for r in receipt["scenarios"]) else "incomplete"
    require(receipt["status"] == expected, "lab status")
    if game is not None:
        rows.append(dict(game, consumerResultSHA256=game["resultSHA256"]))
    else:
        rows.append(dict(id=WORKLOAD["id"], capability=CAPABILITY, issue=6, consumer="missing", lab="missing"))
    for row in rows:
        row["owner"] = "https://github.com/mehul0810/aegis-engine/issues/" + str(row["issue"])
    return dict(schemaVersion=1, mappingVersion=1, engineRevision=engine, rows=rows,
                labReceiptSHA256=matrix["receiptSHA256"], catalogSHA256=matrix["catalogSHA256"],
                labDeviceSHA256=digest(LAB["encode"](receipt["device"])),
                performance="unsupported", promotion=False)


def inventory(document, engine=None, consumer_revision=None, *, expanded_evidence=None):
    """A matching receipt identifies a tested scope. Never infer dependency or HEAD coverage."""
    packages, versions = {}, {}
    require(not VALIDATOR["validate_document"](document, release_packages=packages, release_versions=versions,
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
            row.update(releaseSHA256=entry["releaseSHA256"], packageSHA256=packages[entry["id"]],
                       dossierVersion=versions[entry["id"]])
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
            if row.get("dossierVersion") == 1:
                gaps.append("unbound-runtime-receipts")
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
                          epilog="Modes: --inventory, --roadmap, --runtime-candidate or --audit-runtime. "
                                 "Use --runtime-candidate ID --help or --audit-runtime ID --help for runtime arguments.")
    if sys.argv[1:2] in (["--runtime-candidate"], ["--audit-runtime"]):
        prepare = sys.argv[1] == "--runtime-candidate"
        parser.add_argument(sys.argv[1], dest="capability", required=True, metavar="CAPABILITY")
        for option in ("tier", "engine", "consumer", "package-sha256", "hardware-sha256", "profile"):
            parser.add_argument("--" + option, required=True)
        if prepare:
            parser.add_argument("--frozen-at", required=True, metavar="UTC")
        else:
            for option in ("reviewed-sha256", "profile-sha256", "dossier"):
                parser.add_argument("--" + option, required=True)
            parser.add_argument("--require-bound", action="store_true", help="Reject legacy runtime v1 receipts")
            parser.add_argument("--session", nargs=2, action="append", required=True, metavar=("TRACE", "MAX_RSS"))
        args = parser.parse_args()
        try:
            document, error = VALIDATOR["load_registry"]()
            require(error is None and not VALIDATOR["validate_document"](document), "registry")
            matches = [item for item in document["capabilities"] if item["id"] == args.capability]
            require(len(matches) == 1, "capability")
            identity = dict(tier=args.tier, engine=args.engine, consumer_revision=args.consumer,
                            package=args.package_sha256, hardware=args.hardware_sha256)
            if prepare:
                result = prepare_runtime(matches[0], Path(args.profile), args.frozen_at, **identity)
            else:
                sessions = [(path, int(rss)) for path, rss in args.session]
                result = audit_runtime(matches[0], read(args.dossier), Path(args.profile), sessions,
                                       reviewed=args.reviewed_sha256, profile_digest=args.profile_sha256,
                                       require_bound=args.require_bound, **identity)
            print(LAB["encode"](result).decode())
            return 0
        except AuditMismatch as error:
            print(json.dumps(dict(schemaVersion=1, status="mismatch", check=str(error), promotion=False)))
            return 1
        except (OSError, ValueError, KeyError, TypeError, AttributeError, RecursionError, OverflowError):
            print('{"schemaVersion":1,"status":"rejected","check":"invalid evidence","promotion":false}')
            return 2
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
    parser.add_argument("--mapped-consumer", nargs=6, action="append", default=[],
                        metavar=("SCENARIO", "ENTRY", "CAPTURE", "CONSUMER", "BUDGET", "REVIEWED"))
    parser.add_argument("--diagnose-mapped-consumers", action="store_true",
                        help="Report rejected mapped receipts per workload; rejection still returns nonzero")
    parser.add_argument("--table", action="store_true")
    args = parser.parse_args()
    stage = "checkout"
    try:
        engine = LAB["checkout_revision"]()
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
        stage = "mapped-consumer"
        require(len(args.mapped_consumer) <= len(LAB["CATALOG"]), "mapped candidate limit")
        names = [request[0] for request in args.mapped_consumer]
        require(len(set(names)) == len(names) and set(names) <= set(LAB["CATALOG"]), "unknown or duplicate scenario")
        mapped, rejected = [], {}
        for name, entry, capture, revision, budget, reviewed in args.mapped_consumer:
            try:
                candidate = consumer(read(entry), read(capture), engine, revision, budget, reviewed, scenario=name)
            except (OSError, ValueError, TypeError, KeyError, IndexError, AttributeError,
                    OverflowError, RecursionError) as error:
                if not args.diagnose_mapped_consumers:
                    raise
                # Keep every rejected receipt non-qualifying. Do not publish
                # caller paths, digests or unvalidated candidate fields.
                rejected[name] = "receipt-unavailable" if isinstance(error, OSError) else "contract-rejected"
            else:
                mapped.append(candidate)
        stage = "lab-file"
        data = read(args.lab, LAB["LIMIT"])
        stage = "lab-validation"
        result = report(data, engine, args.binary_sha256, game, args.benchmark_sha256,
                        mapped_games=mapped, rejected_mapped=rejected)
        if args.table:
            print("Workload | Issue | Lab | Consumer | Owner")
            for row in result["rows"]:
                rendered = "{id} | #{issue} | {lab} | {consumer} | {owner}".format(**row)
                if "consumerReason" in row:
                    rendered += " | " + row["consumerReason"]
                print(rendered)
            print("Functional evidence only. No performance decision or promotion.")
        else:
            print(LAB["encode"](result).decode())
        if rejected:
            return 2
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
