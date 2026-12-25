#!/usr/bin/env python3
"""Evaluate bounded, caller-supplied A/V event ledgers; never qualify hardware."""
import argparse
from collections import defaultdict
from fractions import Fraction
import hashlib
import json
import math
from pathlib import Path
import re
import runpy
import sys

# Use the existing native-session evaluator's bounded regular-file reader and
# duplicate-key rejection instead of accepting arbitrary capture paths/objects.
COMMON = runpy.run_path(str(Path(__file__).with_name("evaluate-presented-session.py")))
open_regular, unique = COMMON["open_regular"], COMMON["unique"]
SCENARIOS = {"calibration", "animated-contact", "hitch", "pause", "reconnect", "restart"}
MAX_EPOCHS = 64
MAX_EVENTS = 4096
MAX_NS = 10**16


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def exact(value, fields):
    require(type(value) is dict and set(value) == set(fields.split()), "record fields")
    return value


def integer(value, minimum=0, maximum=MAX_NS):
    require(type(value) is int and minimum <= value <= maximum, "integer bounds")
    return value


def digest(value, length=64):
    require(type(value) is str and re.fullmatch(rf"[0-9a-f]{{{length}}}", value) is not None, "digest")
    return value


def identifier(value):
    require(type(value) is str and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,63}", value) is not None,
            "identifier")
    return value


def read(path, limit):
    stream, size = open_regular(path, limit)
    with stream:
        data = stream.read(limit + 1)
    require(len(data) == size, "file changed")
    return json.loads(data, object_pairs_hook=unique), hashlib.sha256(data).hexdigest()


def profile_epochs(profile):
    exact(profile, "schemaVersion engineRevision consumerRevision workloadSHA256 device epochs limits")
    require(integer(profile["schemaVersion"], 1, 1) == 1, "profile version")
    digest(profile["engineRevision"], 40)
    digest(profile["consumerRevision"], 40)
    digest(profile["workloadSHA256"])
    validate_device(profile["device"])
    limits = exact(profile["limits"], "maxAbsOffsetNS p95AbsOffsetNS maxDriftNS maxUncertaintyNS")
    for value in limits.values():
        integer(value, 0, 10**9)
    require(limits["p95AbsOffsetNS"] <= limits["maxAbsOffsetNS"], "inconsistent limits")
    rows = profile["epochs"]
    require(type(rows) is list and 1 <= len(rows) <= MAX_EPOCHS, "epoch count")
    result = {}
    for row in rows:
        exact(row, "id scenario frameRate bufferFrames sampleRate eventIDs")
        key = identifier(row["id"])
        require(key not in result and type(row["scenario"]) is str and row["scenario"] in SCENARIOS, "epoch identity")
        integer(row["frameRate"], 1, 240)
        integer(row["bufferFrames"], 1, 8192)
        integer(row["sampleRate"], 8000, 192000)
        ids = row["eventIDs"]
        require(type(ids) is list and 2 <= len(ids) <= MAX_EVENTS, "event count")
        ids = [integer(x, 1, 2**53 - 1) for x in ids]
        require(len(ids) == len(set(ids)), "repeated expected event")
        result[key] = row
    profiles = defaultdict(set)
    for row in rows:
        profiles[(row["frameRate"], row["bufferFrames"], row["sampleRate"])].add(row["scenario"])
    require(all(cases == SCENARIOS for cases in profiles.values()), "missing recovery scenarios")
    return result


def clock_mapping(clock):
    exact(clock, "sampleRate startSample startHostNS endSample endHostNS uncertaintyNS calibrationSHA256")
    rate = integer(clock["sampleRate"], 8000, 192000)
    first = integer(clock["startSample"], 0, 2**53 - 1)
    last = integer(clock["endSample"], first + 1, 2**53 - 1)
    start = integer(clock["startHostNS"])
    end = integer(clock["endHostNS"], start + 1)
    uncertainty = integer(clock["uncertaintyNS"], 0, 10**9)
    digest(clock["calibrationSHA256"])
    slope = Fraction(end - start, last - first)
    # Reject unit mistakes or obviously mismatched clocks; no extrapolation.
    require(Fraction(9 * 10**8, rate) <= slope <= Fraction(11 * 10**8, rate), "clock rate mismatch")
    return first, last, start, slope, uncertainty


def collect(rows, expected, fields, value_key, lower, upper):
    require(type(rows) is list and len(rows) <= 2 * MAX_EVENTS, "ledger count")
    by_id = defaultdict(list)
    expected = set(expected)
    frame_times = {}
    for row in rows:
        exact(row, fields)
        event = integer(row["eventID"], 1, 2**53 - 1)
        require(event in expected, "unknown event")
        value = integer(row[value_key], lower, upper)
        if "frameID" in row:
            frame = integer(row["frameID"], 1, 2**53 - 1)
            require(frame_times.setdefault(frame, value) == value, "inconsistent displayed frame")
            value = (value, frame)
        by_id[event].append(value)
    return by_id


def evaluate_epoch(spec, trace, limits):
    exact(trace, "id scenario frameRate bufferFrames clock simulation video audio")
    require(all(trace[k] == spec[k] and type(trace[k]) is type(spec[k])
                for k in ("id", "scenario", "frameRate", "bufferFrames")), "epoch/profile mismatch")
    expected = spec["eventIDs"]
    require(type(trace["clock"]) is dict and trace["clock"].get("sampleRate") == spec["sampleRate"], "sample-rate mismatch")
    first, last, start, slope, uncertainty = clock_mapping(trace["clock"])
    end = trace["clock"]["endHostNS"]
    lanes = {
        "simulation": collect(trace["simulation"], expected, "eventID hostNS", "hostNS", start, end),
        "video": collect(trace["video"], expected, "eventID frameID hostNS", "hostNS", start, end),
        "audio": collect(trace["audio"], expected, "eventID samplePosition", "samplePosition", first, last),
    }
    missing = {lane: [i for i in expected if not values[i]] for lane, values in lanes.items()}
    duplicate = {lane: [i for i in expected if len(values[i]) > 1] for lane, values in lanes.items()}
    paired, offsets, video_delays, audio_delays = [], [], [], []
    previous_simulation = previous_video = previous_audio = previous_frame = -1
    out_of_order = []
    for event in expected:
        if any(len(lane[event]) != 1 for lane in lanes.values()):
            continue
        sim, displayed, audio = (lanes[k][event][0] for k in ("simulation", "video", "audio"))
        video, frame = displayed
        audible = start + (audio - first) * slope
        if (sim < previous_simulation or video < previous_video or frame < previous_frame
                or audio < previous_audio or video < sim or audible < sim):
            out_of_order.append(event)
        previous_simulation, previous_video, previous_audio, previous_frame = sim, video, audio, frame
        paired.append(event)
        offsets.append(audible - video)
        video_delays.append(video - sim)
        audio_delays.append(audible - sim)
    failures = []
    if any(missing.values()): failures.append("missing-events")
    if any(duplicate.values()): failures.append("duplicate-events")
    if out_of_order: failures.append("causality-or-order")
    if uncertainty > limits["maxUncertaintyNS"]: failures.append("uncertainty")
    metrics = None
    if offsets:
        absolute = sorted(abs(v) for v in offsets)
        p95 = absolute[math.ceil(len(absolute) * .95) - 1]
        drift = max(offsets) - min(offsets)
        # Account conservatively for measurement uncertainty, not just point estimates.
        if absolute[-1] + uncertainty > limits["maxAbsOffsetNS"]: failures.append("max-offset")
        if p95 + uncertainty > limits["p95AbsOffsetNS"]: failures.append("p95-offset")
        if drift + 2 * uncertainty > limits["maxDriftNS"]: failures.append("drift")
        metrics = dict(minSignedOffsetNS=float(min(offsets)), maxSignedOffsetNS=float(max(offsets)),
                       meanSignedOffsetNS=float(sum(offsets) / len(offsets)), p95AbsOffsetNS=float(p95),
                       maxAbsOffsetNS=float(absolute[-1]),
                       maxAbsOffsetEventID=paired[max(range(len(offsets)), key=lambda i: abs(offsets[i]))],
                       maxDriftNS=float(drift),
                       maxSimulationToVideoNS=max(video_delays), maxSimulationToAudioNS=float(max(audio_delays)))
    else:
        failures.append("no-paired-events")
    return dict(id=spec["id"], scenario=spec["scenario"], frameRate=spec["frameRate"],
                bufferFrames=spec["bufferFrames"], sampleRate=spec["sampleRate"], eventCount=len(expected), pairedCount=len(offsets),
                missing=missing, duplicate=duplicate, outOfOrder=out_of_order, metrics=metrics,
                uncertaintyNS=uncertainty, failed=failures)


def validate_device(value):
    device = exact(value, "hostProfile audioDevice display hardwareSHA256")
    for key in ("hostProfile", "audioDevice", "display"):
        identifier(device[key])
    digest(device["hardwareSHA256"])
    return device


def evaluate(profile_path, trace_path):
    profile, profile_hash = read(profile_path, 2 * 1024 * 1024)
    specs = profile_epochs(profile)
    trace, trace_hash = read(trace_path, 32 * 1024 * 1024)
    exact(trace, "schemaVersion engineRevision consumerRevision workloadSHA256 profileSHA256 evidenceScope device epochs")
    require(integer(trace["schemaVersion"], 1, 1) == 1 and trace["profileSHA256"] == profile_hash,
            "profile binding")
    require(all(trace[k] == profile[k] for k in ("engineRevision", "consumerRevision", "workloadSHA256")), "revision binding")
    require(trace["evidenceScope"] in ("synthetic", "software-estimate", "calibrated-physical"), "evidence scope")
    device = validate_device(trace["device"])
    require(device == profile["device"], "device/profile mismatch")
    rows = trace["epochs"]
    require(type(rows) is list and len(rows) <= MAX_EPOCHS, "trace epoch count")
    by_id = {}
    for row in rows:
        require(type(row) is dict and type(row.get("id")) is str, "epoch record")
        key = row["id"]
        require(key in specs and key not in by_id, "unexpected or duplicate epoch")
        by_id[key] = row
    epochs = [evaluate_epoch(spec, by_id[key], profile["limits"]) if key in by_id else
              dict(id=key, scenario=spec["scenario"], failed=["missing-epoch"])
              for key, spec in specs.items()]
    return dict(schemaVersion=1, status="fail" if any(x["failed"] for x in epochs) else "pass",
                evidenceScope=trace["evidenceScope"], device=device, engineRevision=profile["engineRevision"],
                consumerRevision=profile["consumerRevision"], workloadSHA256=profile["workloadSHA256"],
                captureSHA256=trace_hash, profileSHA256=profile_hash, epochs=epochs, promotion=False)


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("profile", type=Path)
    parser.add_argument("trace", type=Path)
    args = parser.parse_args()
    try:
        result = evaluate(args.profile, args.trace)
    except (ValueError, OSError, OverflowError, RecursionError, TypeError):
        print('{"status":"invalid","promotion":false}')
        return 2
    print(json.dumps(result, allow_nan=False, sort_keys=True))
    return int(result["status"] != "pass")


if __name__ == "__main__":
    sys.exit(main())
