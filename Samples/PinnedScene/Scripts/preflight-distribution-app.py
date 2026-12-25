#!/usr/bin/env python3
"""Read-only evidence for a flat native AEGIS app; never signs, launches or notarizes."""

import argparse
import hashlib
import io
import json
import pathlib
import plistlib
import re
import subprocess
import sys
from xml.parsers.expat import ExpatError

from package_inputs import check_deployment_floor, copy_regular, directory, resource_manifest
from phase_runner import PhaseError, run_phase

MAX_INFO_BYTES = 1024 * 1024
MAX_TOOL_OUTPUT = 64 * 1024
METADATA_TIMEOUT = 20
REVIEW_ENTITLEMENTS = (
    "com.apple.security.get-task-allow",
    "com.apple.security.cs.disable-library-validation",
    "com.apple.security.cs.allow-jit",
    "com.apple.security.cs.allow-unsigned-executable-memory",
    "com.apple.security.cs.allow-dyld-environment-variables",
    "com.apple.security.cs.disable-executable-page-protection",
)


def manifest_digest(manifest):
    raw = json.dumps(manifest, sort_keys=True, separators=(",", ":"), ensure_ascii=True).encode("utf-8")
    return hashlib.sha256(raw).hexdigest()


def signature_metadata(raw):
    lines = raw.splitlines()
    adhoc = any(line.strip() == "Signature=adhoc" for line in lines)
    developer = any(line.startswith("Authority=Developer ID Application:") for line in lines)
    flags = [int(value, 16) for line in lines
             if line.startswith("CodeDirectory ") for value in re.findall(r"flags=0x([0-9a-fA-F]+)", line)]
    # More than one contradictory classification is not a credential verdict.
    kind = "ad-hoc" if adhoc and not developer else "developer-id-application" if developer and not adhoc else "unknown"
    return {"kind": kind, "hardenedRuntime": bool(flags) and all(value & 0x10000 for value in flags)}


def entitlement_metadata(raw):
    if not raw.strip():
        values = {}
    else:
        try:
            values = plistlib.loads(raw.encode("utf-8"))
        except (ValueError, plistlib.InvalidFileException, OverflowError, ExpatError):
            return {"available": False, "count": None, "reviewFlags": []}
    if type(values) is not dict or len(values) > 128:
        return {"available": False, "count": None, "reviewFlags": []}
    return {"available": True, "count": len(values),
            "reviewFlags": [key for key in REVIEW_ENTITLEMENTS if values.get(key) is True]}


def preflight(app, expected=None, *, phase=run_phase):
    app = pathlib.Path(app).absolute()
    if app.suffix != ".app" or app.is_symlink():
        raise PhaseError("Expected a non-link .app directory")
    if expected is not None and not re.fullmatch(r"[0-9a-f]{64}", expected):
        raise PhaseError("Expected a lowercase SHA-256 app manifest anchor")
    manifest = resource_manifest(app)
    original = manifest_digest(manifest)
    if expected is not None and original != expected:
        raise PhaseError("App manifest differs from retained anchor")

    with directory(app, components=("Contents",)) as contents:
        info_bytes = io.BytesIO()
        _, info_hash = copy_regular(contents, "Info.plist", info_bytes, MAX_INFO_BYTES)
    if manifest.get("Contents/Info.plist") != info_hash:
        raise PhaseError("App metadata changed after inventory")
    try:
        info = plistlib.loads(info_bytes.getvalue())
    except (ValueError, plistlib.InvalidFileException, OverflowError, ExpatError) as exc:
        raise PhaseError("Malformed app metadata") from exc
    if type(info) is not dict or info.get("CFBundlePackageType") != "APPL":
        raise PhaseError("Expected application bundle metadata")
    leaf = info.get("CFBundleExecutable")
    identifier = info.get("CFBundleIdentifier")
    if (not isinstance(leaf, str) or not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}", leaf)
            or not isinstance(identifier, str) or not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9.-]{0,199}", identifier)
            or "." not in identifier):
        raise PhaseError("Invalid executable or bundle identifier")
    executable_key = "Contents/MacOS/" + leaf
    if executable_key not in manifest:
        raise PhaseError("Expected executable in app inventory")
    executable = app / executable_key

    def inspect(label, command, *, merge=True):
        return phase(label, command, timeout=METADATA_TIMEOUT, capture_stdout=True,
                     max_stdout_bytes=MAX_TOOL_OUTPUT, quiet=True, stdin_target=subprocess.DEVNULL,
                     stderr_target=subprocess.STDOUT if merge else subprocess.DEVNULL)

    archs = inspect("app architecture", ["/usr/bin/lipo", "-archs", executable]).split()
    if archs != ["arm64"]:
        raise PhaseError("Expected one native arm64 architecture")
    build = inspect("app deployment metadata", ["/usr/bin/xcrun", "vtool", "-show-build", executable])
    check_deployment_floor(info.get("LSMinimumSystemVersion"), build)

    verified = True
    try:
        inspect("local signature verification", ["/usr/bin/codesign", "--verify", "--strict", app])
    except PhaseError:
        verified = False
    # No authority/team identifier strings or entitlement values leave this report.
    metadata = {"kind": "unknown", "hardenedRuntime": False}
    entitlements = {"available": False, "count": None, "reviewFlags": []}
    try:
        metadata = signature_metadata(inspect("local signature metadata",
                                              ["/usr/bin/codesign", "--display", "--verbose=4", app]))
        entitlements = entitlement_metadata(inspect("local entitlement metadata",
                                                    ["/usr/bin/codesign", "--display", "--entitlements", ":-", app],
                                                    merge=False))
    except (PhaseError, ValueError, UnicodeDecodeError):
        pass

    if resource_manifest(app) != manifest:
        raise PhaseError("App changed during preflight inspection")
    notices = sum(1 for key in manifest if key.startswith("Contents/Resources/")
                  and re.fullmatch(r"(?:LICENSE|NOTICE)(?:[._-][^/]*)?", pathlib.PurePosixPath(key).name,
                                   flags=re.IGNORECASE))
    return {
        "schemaVersion": 1,
        "scope": "read_only_flat_native_bundle_preflight",
        "appManifestSHA256": original,
        "anchorMatched": expected is not None,
        "fileCount": len(manifest),
        "executableSHA256": manifest[executable_key],
        "architectures": archs,
        "declaredMinimumOS": "14.0",
        "localSignatureVerified": verified,
        "signature": metadata,
        "entitlements": entitlements,
        "noticeFileCount": notices,
        "noticeCoverageVerified": False,
        "physicalLaunchVerified": False,
        "minimumOSRuntimeVerified": False,
        "notarizationVerified": False,
        "gatekeeperVerified": False,
        "distributionAuthorized": False,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=pathlib.Path, help="Existing flat application bundle")
    parser.add_argument("--expected-manifest-sha256", help="Independently retained preflight manifest digest")
    args = parser.parse_args()
    if sys.platform != "darwin":
        parser.exit(2, "Native metadata preflight requires macOS.\n")
    try:
        result = preflight(args.app, args.expected_manifest_sha256)
    except (OSError, PhaseError, ValueError, UnicodeDecodeError) as error:
        parser.exit(2, f"App preflight failed: {error}\n")
    # Exit zero means the structural inspection completed, not release eligibility.
    print(json.dumps(result, sort_keys=True, separators=(",", ":")))


if __name__ == "__main__":
    main()
