#!/bin/bash
# Run after swift build -c release. Use the products of that exact build.
set -euo pipefail
products=${1:?pass the SwiftPM release products path}
# Scratch bounds and character query callback order depend on this exact pin.
if [[ "$(git -C .build/checkouts/JoltPhysics rev-parse HEAD)" != "31563d34c249147beadee0eb61994dc3b65b57bf" ]] ||
   ! git -C .build/checkouts/JoltPhysics diff --quiet HEAD --; then
    echo "Jolt pin or tracked source changed. Re-audit scratch and contacts against ADRs 0233 through 0235." >&2
    exit 1
fi
work=$(mktemp -d)
trap 'rm -f "$work/character" "$work/clone" "$work/files"; rmdir "$work"' EXIT

# SwiftPM can emit a single linked object per target or individual objects.
objects_for() {
    local target=$1 file
    objects=()
    layout=individual
    if [[ -d "$products/$target.build" ]]; then
        find "$products/$target.build" -type f -name '*.o' -print0 > "$work/files"
        while IFS= read -r -d '' file; do
            objects+=("$file")
        done < "$work/files"
    fi
    if [[ -f "$products/$target.o" ]]; then
        if (( ${#objects[@]} )); then
            echo "Ambiguous $target build products. Use a clean release build." >&2
            exit 1
        fi
        objects=("$products/$target.o")
        layout=linked
    fi
    if (( ! ${#objects[@]} )); then
        echo "Missing release objects for $target" >&2
        exit 1
    fi
}

objects_for JoltPhysics
solver=("${objects[@]}")
solver_layout=$layout
objects_for AegisPhysicsBridge
if [[ "$layout" != "$solver_layout" ]]; then
    echo "Mixed SwiftPM object layouts. Use a clean release build." >&2
    exit 1
fi
compiler=(xcrun --sdk macosx clang++ -std=c++17 -DNDEBUG
          -I .build/checkouts/JoltPhysics -I Sources/Physics/CBridge/include)
"${compiler[@]}" Scripts/test-jolt-character-admission.cpp "${objects[@]}" "${solver[@]}" -o "$work/character"
"$work/character"
# This process compiles the bridge directly for isolated token exhaustion.
"${compiler[@]}" Scripts/test-jolt-clone.cpp "${solver[@]}" -o "$work/clone"
"$work/clone"
