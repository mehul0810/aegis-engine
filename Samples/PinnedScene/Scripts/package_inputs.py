"""Bounded staging and verification for locked SwiftPM samples."""

from contextlib import contextmanager, ExitStack
import hashlib
import io
import os
from pathlib import Path
import plistlib
import stat

from phase_runner import PhaseError


GAME = "PinnedScene_PinnedScene.bundle"
ASSETS = "AegisEngine_AegisAssets.bundle"
METAL = "AegisEngine_AegisMetal.bundle"
RESOURCE_BUNDLES = (GAME, ASSETS, METAL)
LOCK_SHA256 = "e92bb8ab06552492e5787f697989dd3954c52e6d0be0fd5f96461e93f447907a"
# SHA-256 of .copy inputs at 20936ba96da5ccc5ba1ea88fd12b5bd8b42d1194.
ENGINE_FILES = {
    f"{ASSETS}/Scenes/street-v1.json": "612343ebe0e8512b2ed242de384c61799e1f9b5c928b25fc2f2c943ae3ea8a46",
    f"{METAL}/Geometry/Street.metal": "4852a5396c996fdee996c48838d643841efc1336026e1e4dfbafcd9feac6a69b",
    f"{METAL}/Geometry/StreetMotion.metal": "178558aa190b9088139888ca4a76597c0cba0263d5177ede7f362527eac374f1",
    f"{METAL}/PostProcessing/ToneMap.metal": "6dff402cdef53bf61e276ba3ebd86d5da1a38ca51ace1f82aa836a061d6a31e0",
}
MAX_BYTES = 512 * 1024 * 1024
MAX_ENTRIES = 4096


@contextmanager
def directory(name, parent=None, components=()):
    with ExitStack() as stack:
        fd = parent
        for part in (name, *components):
            fd = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
            stack.callback(os.close, fd)
        yield fd


def copy_regular(parent, name, output, remaining):
    """Stream at most the admitted size from one non-link leaf, even if it changes."""
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    with os.fdopen(os.open(name, flags, dir_fd=parent), "rb") as source:
        info = os.fstat(source.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_size > remaining:
            raise PhaseError("Unexpected file type or byte budget exceeded")
        digest = hashlib.sha256()
        left = info.st_size
        while left:
            chunk = source.read(min(left, 1024 * 1024))
            if not chunk:
                raise PhaseError("Truncated package input")
            digest.update(chunk)
            if output is not None:
                output.write(chunk)
            left -= len(chunk)
        if source.read(1):
            raise PhaseError("Package input grew while staging")
        return info.st_size, digest.hexdigest()


def control_input(package, name, *, scripts=False):
    with directory(package, components=("Scripts",) if scripts else ()) as parent:
        data = io.BytesIO()
        _, digest = copy_regular(parent, name, data, 1024 * 1024)
        if name == "Package.resolved" and digest != LOCK_SHA256:
            raise PhaseError("Expected the reviewed PinnedScene dependency lock")
        return data.getvalue()


def stage_executable(products, destination):
    with directory(products) as parent, destination.open("xb") as output:
        size, _ = copy_regular(parent, destination.name, output, MAX_BYTES)
        if not size:
            raise PhaseError("Empty executable")
    destination.chmod(0o755)


def resource_manifest(root, *, destination=None, names=None, components=()):
    """Copy and hash the same bytes. Scope traversal to the selected products when staging."""
    remaining = MAX_BYTES
    count = 0
    entries = {}

    def visit(parent, name, relative):
        nonlocal count, remaining
        count += 1
        if count > MAX_ENTRIES or len(relative.parts) > 16:
            raise PhaseError("Unexpected resource count or depth")
        mode = os.stat(name, dir_fd=parent, follow_symlinks=False).st_mode
        if stat.S_ISDIR(mode):
            if destination is not None:
                (destination / relative).mkdir()
            with directory(name, parent) as child, os.scandir(child) as files:
                for item in files:
                    visit(child, item.name, relative / item.name)
        elif stat.S_ISREG(mode):
            if destination is None:
                size, digest = copy_regular(parent, name, None, remaining)
            else:
                with (destination / relative).open("xb") as output:
                    size, digest = copy_regular(parent, name, output, remaining)
            remaining -= size
            entries[relative.as_posix()] = digest
        else:
            raise PhaseError("Unexpected resource type or link")

    with directory(root, components=components) as parent:
        if names is not None:
            for name in names:
                visit(parent, name, Path(name))
        else:
            with os.scandir(parent) as files:
                for item in files:
                    visit(parent, item.name, Path(item.name))
    if not entries:
        raise PhaseError("No bundled resources")
    return entries


def expected_resources(package):
    game = resource_manifest(package, components=("Sources", "PinnedScene", "Fixtures"))
    if set(game) != {"scene.json", "left.mesh.json", "right.mesh.json"}:
        raise PhaseError("Expected exactly the three PinnedScene fixtures")
    return {**ENGINE_FILES, **{f"{GAME}/Fixtures/{name}": digest for name, digest in game.items()}}


def verify_resources(manifest, expected, *, bundles=RESOURCE_BUNDLES):
    # SwiftPM can emit flat bundles or macOS bundles with generated metadata.
    remaining = dict(manifest)
    for bundle in bundles:
        nested = any(path.startswith(f"{bundle}/Contents/Resources/") for path in manifest)
        prefix = "Contents/Resources/" if nested else ""
        metadata = "Contents/Info.plist" if nested else "Info.plist"
        remaining.pop(f"{bundle}/{metadata}", None)
        for key, digest in expected.items():
            if key.startswith(f"{bundle}/"):
                leaf = key.split("/", 1)[1]
                if remaining.pop(f"{bundle}/{prefix}{leaf}", None) != digest:
                    raise PhaseError(f"Missing or changed bundled resource: {key}")
    if remaining:
        raise PhaseError("Unexpected bundled resource")


def check_deployment_floor(declared, build_info):
    # Check every architecture in the signed executable independently of the plist.
    versions = [line.split()[1:] for line in build_info.splitlines()
                if line.split()[:1] == ["minos"]]
    if declared != "14.0" or not versions or any(version != [declared] for version in versions):
        raise PhaseError(f"Expected macOS 14.0 in plist and Mach-O, got {declared!r} and {versions!r}")


def stage_application(products, app, expected, *, bundles, executable, identifier, display_name,
                      run_phase, sign_timeout):
    """Stage trusted product names in a fresh private directory before publication."""
    contents = app / "Contents"
    macos = contents / "MacOS"
    resources = contents / "Resources"
    macos.mkdir(parents=True)
    resources.mkdir()
    stage_executable(products, macos / executable)
    staged = resource_manifest(products, destination=resources, names=bundles)
    verify_resources(staged, expected, bundles=bundles)
    with (contents / "Info.plist").open("wb") as stream:
        plistlib.dump({
            "CFBundleDevelopmentRegion": "en",
            "CFBundleExecutable": executable,
            "CFBundleIdentifier": identifier,
            "CFBundleName": display_name,
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
            "LSApplicationCategoryType": "public.app-category.games",
            "LSMinimumSystemVersion": "14.0",
            "LSSupportsGameMode": True,
            "NSHighResolutionCapable": True,
        }, stream)
    run_phase(
        "app signing",
        ("/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", app),
        timeout=sign_timeout,
    )
    run_phase(
        "app signature verification",
        ("/usr/bin/codesign", "--verify", "--strict", app),
        timeout=sign_timeout,
    )
