# Architecture

Dependency direction today:

    Samples/NativeWindow ── Sources/Platform ── Sources/Render ── Sources/Core
                         └─ Sources/Assets ────────────────────── Sources/Core
    Benchmarks/GPU ───────── Sources/Render, Sources/Assets, Sources/Core

The platform host also imports Core directly. SwiftPM products and module names stay stable as paths evolve. Core owns fixed-step simulation, camera footprint tests, and frame statistics. Assets validates the bundled data-only scene description. Render owns Metal resources and uses the canonical street shader from Shaders/Geometry. Platform owns the AppKit window, keyboard handling, and engine presentation loop shared by the sample and its first external game consumer. It accepts an existing layout, sends snapshots and reset events to an optional game-owned presentation callback, and does not own game content or objectives.

The other folders reserve clear ownership for future capabilities. They do not imply implementation. See [the source of truth for the current build](Package.swift) and [the first-game gate](Documentation/development/first-game-gate.md).
