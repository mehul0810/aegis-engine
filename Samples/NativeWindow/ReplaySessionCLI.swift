import AegisCore
import Metal
import AegisPlatform
import CryptoKit
import Foundation

/// A fixed diagnostic route. Neither bindings nor state semantics belong to the engine.
@MainActor
enum ReplaySessionCLI {
    private enum Failure: Error { case arguments, invalidRecording, capture, drain }
    private struct Output: Encodable {
        let schemaVersion = 1
        let status: String
        let mode: String
        let presentedFrames: Int
        let comparison: ReplaySession.Report?
        var pilot: NativePresentedSession.Summary?
        var soak: ReplaySoak.Report?
        var differences: ReplayDifferences?
        var state: ReplaySession.Report?
        var image: ReplaySession.Report?
        var profile: ReplayCaptureProfile.Report?
        var changedPixels: [String: Int]?
    }

    private static func read(_ url: URL, limit: Int) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { throw Failure.invalidRecording }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0, info.st_size <= limit,
              let bytes = try handle.read(upToCount: limit + 1), bytes.count == info.st_size else {
            throw Failure.invalidRecording
        }
        return bytes
    }

    private static func fixture(gameplay: Bool) throws -> ReplayTimeline {
        guard let executable = Bundle.main.executableURL else { throw Failure.invalidRecording }
        let build = SHA256.hash(data: try read(executable, limit: 128 << 20))
        var assets = SHA256()
        for index in 0...1 {
            guard let url = try demoResources.require().url(forResource: "sector-\(index)", withExtension: "mesh.json",
                                               subdirectory: "SectorFixtures") else { throw Failure.invalidRecording }
            assets.update(data: SHA256.hash(data: try read(url, limit: 4096)).withUnsafeBytes { Data($0) })
        }
        if gameplay {
            return try ReplayRouteState.gameplayTimeline(engineID: Array(build.prefix(20)), assetID: Array(assets.finalize()))
        }
        let input = try ReplayInputBundle(engineID: Array(build.prefix(20)), assetID: Array(assets.finalize()),
            tickRate: 50, tickCount: 6, seed: 8, inputEvents: [
                .key(tick: 1, key: 7, down: true),
                .key(tick: 3, key: 7, down: false),
                .controllerConnection(tick: 3, device: 1, connected: true),
                .controllerAxis(tick: 3, device: 1, code: 0, value: -0.5),
                .controllerConnection(tick: 6, device: 1, connected: false)
            ])
        return try ReplayTimeline(input: input, maximumElapsedMicroseconds: 90_000, maximumSteps: 2,
                                  elapsedMicroseconds: [20_000, 200_000, 20_000, 20_000, 20_000])
    }

    static func run(_ arguments: [String]) async -> Int32 {
        do {
            let pilot = arguments.count == 6 && arguments[0] == "--replay-check"
                && arguments[2] == "--preview" && arguments[3] == "--pilot"
                && !arguments[5].isEmpty && !arguments[5].hasPrefix("-")
            guard (pilot || (2...5).contains(arguments.count)), !arguments[1].isEmpty, !arguments[1].hasPrefix("-")
            else { throw Failure.arguments }
            let record = arguments[0] == "--replay-record"
            let url = URL(fileURLWithPath: arguments[1])
            let options = Set(arguments.dropFirst(2).prefix(pilot ? 1 : 3))
            let gameplay = options.contains("--gameplay")
            let preview = options.contains("--preview")
            let visual = preview || options.contains("--offscreen")
            let short = options.contains("--soak-short")
            let soak = short || options.contains("--soak")
            let verify = options.contains("--verify-visuals")
            let profile = options.contains("--profile")
            let limited = options.contains("--limit-capture")
            let changeImage = options.contains("--change-image")
            let changeState = options.contains("--change-state")
            guard pilot || options.count == arguments.count - 2,
                  options.isSubset(of: ["--preview", "--offscreen", "--change-image", "--change-state",
                                        "--gameplay", "--profile", "--limit-capture", "--verify-visuals",
                                        "--soak", "--soak-short"]),
                  !soak || (!record && gameplay && options.contains("--offscreen")),
                  !verify || (!record && gameplay && options.contains("--offscreen")),
                  !profile || (!record && !changeImage && !changeState && options.contains("--offscreen")),
                  !limited || (record && options.contains("--offscreen")),
                  !(preview && (gameplay || options.contains("--offscreen"))), !(changeState && changeImage),
                  !changeImage || visual, !record || (!preview && !changeState && !changeImage)
            else { throw Failure.arguments }

            let reference = try fixture(gameplay: gameplay)
            let expected = record ? nil : try ReplaySession(data: read(url, limit: ReplaySession.maximumEncodedBytes),
                expectedEngineID: reference.input.engineID, expectedAssetID: reference.input.assetID)
            let timeline = expected?.timeline ?? reference
            guard timeline.input.encoded() == reference.input.encoded(), timeline.frames == reference.frames,
                  timeline.maximumSteps == reference.maximumSteps,
                  timeline.maximumElapsedMicroseconds == reference.maximumElapsedMicroseconds
            else { throw Failure.invalidRecording }
            let state = try ReplayRouteState.play(timeline, gameplay: gameplay, changeState: changeState)
            var observations = state.checkpoints
            if record && gameplay {
                guard observations.last(where: { $0.subsystem == "objective" })?.value == 1 else {
                    throw Failure.invalidRecording
                }
            }
            let ticks = timeline.frames.map(\.lastTick)
            if let expected {
                var keys = observations.map { ($0.tick, $0.subsystem) }
                if visual {
                    for tick in ticks { for i in 0..<4 { keys.append((tick, "visual.\(i)")) } }
                    keys.sort { $0 < $1 }
                }
                guard expected.checkpoints.elementsEqual(keys, by: { ($0.tick, $0.subsystem) == $1 })
                else { throw Failure.invalidRecording }
            }
            let trace = pilot ? try NativePresentedSession(directory: URL(fileURLWithPath: arguments[5]),
                candidateSHA256: arguments[4], session: 1, framesPerLap: ticks.count, pilot: true) : nil
            defer { trace?.cancel() }
            var soakReport: ReplaySoak.Report?
            var latest = state
            var captureResult = Capture()
            if visual {
                let render: @MainActor () async throws -> Void = {
                    captureResult = try await capture(ticks: ticks, state: state, preview: preview,
                                                      change: changeImage, trace: trace, expected: expected,
                                                      profile: profile, limited: limited, verify: verify)
                }
                if soak, let expected {
                    let referenceImages = expected.checkpoints.filter { $0.subsystem.hasPrefix("visual.") }
                    let referenceState = expected.checkpoints.filter { !$0.subsystem.hasPrefix("visual.") }
                    soakReport = try await ReplaySoak.run(short: short, frames: ticks.count) { queue, refuse in
                        latest = try ReplayRouteState.play(timeline, gameplay: true, changeState: false)
                        captureResult = try await capture(ticks: ticks, state: latest, preview: false,
                            change: false, trace: nil, expected: expected, profile: false, limited: refuse, verify: false, sessionQueue: queue)
                        return latest.checkpoints == referenceState && captureResult.images == referenceImages
                    }
                    observations = latest.checkpoints
                } else if preview { try ContinuityRoute.withApplication(preview: true, operation: render) }
                else { try await render() }
                observations += captureResult.images
                observations.sort { ($0.tick, $0.subsystem) < ($1.tick, $1.subsystem) }
            }
            let comparison = try expected?.compare(actual: observations)
            if record {
                let session = try ReplaySession(timeline: timeline, checkpoints: observations)
                try session.encoded().write(to: url, options: .withoutOverwriting)
            }
            let summary = comparison?.first == nil ? try trace?.finish() : nil
            var result = Output(status: comparison?.status ?? "recorded",
                mode: pilot ? "pilot" : preview ? "preview" : visual ? "offscreen" : "headless",
                presentedFrames: captureResult.presented, comparison: comparison, pilot: summary)
            if let expected, comparison?.first != nil {
                result.differences = try ReplayDifferences(session: expected, observations: observations,
                                                          gameplay: gameplay, visual: visual)
            }
            if visual, let expected {
                // Both fixture streams include the terminal tick. An earlier simulation
                // mismatch need not have a pixel difference in the corresponding frame.
                let reference = expected.checkpoints
                result.state = try ReplaySession(timeline: timeline, checkpoints:
                    reference.filter { !$0.subsystem.hasPrefix("visual.") }).compare(actual: latest.checkpoints)
                result.image = try ReplaySession(timeline: timeline, checkpoints:
                    reference.filter { $0.subsystem.hasPrefix("visual.") }).compare(actual: captureResult.images)
                result.profile = captureResult.profile
                result.soak = soakReport
                if comparison?.first == nil { result.changedPixels = captureResult.changedPixels }
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            print(String(decoding: try encoder.encode(result), as: UTF8.self))
            return comparison?.first == nil ? 0 : 2
        } catch {
            let reason: String
            switch error {
            case is PackageResourceBundle.Unavailable: reason = "missingResources"
            case Failure.arguments: reason = "arguments"
            case Failure.drain: reason = "drain"
            case Failure.capture, is ReplaySoak.CaptureLimit: reason = "capture"
            case ReplaySoak.Failure.memory: reason = "soakMemory"
            case ReplaySoak.Failure.deadline: reason = "soakDeadline"
            case ReplaySoak.Failure.expectedRefusal: reason = "soakRecovery"
            case NativePresentedSession.Failure.interrupted: reason = "interrupted"
            case is NativePresentedSession.Failure: reason = "sessionTrace"
            case let failure as RoutePresentation.Failure: reason = failure.rawValue
            case ReplayInputBundle.Failure.bounds: reason = "bounds"
            case ReplayInputBundle.Failure.incompatible: reason = "incompatible"
            default: reason = "invalidRecordingOrIO"
            }
            print(#"{"schemaVersion":1,"status":"error","reason":"\#(reason)"}"#)
            return 1
        }
    }

    private struct Capture {
        var images: [ReplayStateCheckpoint] = []
        var presented = 0
        var profile: ReplayCaptureProfile.Report?
        var changedPixels: [String: Int]?
    }

    private static func capture(ticks: [UInt32], state: ReplayRouteState, preview: Bool,
                                change: Bool, trace: NativePresentedSession?,
                                expected: ReplaySession?, profile: Bool, limited: Bool, verify: Bool,
                                sessionQueue: (any MTLCommandQueue)? = nil) async throws -> Capture {
        let runtime = EngineRuntime(configuration: .nativeLab, jobSystemConfiguration:
            EngineJobSystemConfiguration(maximumConcurrentJobs: 1, maximumQueuedJobs: 2))
        try runtime.start()
        var result = Capture()
        var failure: (any Error)?
        var ledger: ResourceResidencyBudget?
        do {
            let residency = RouteResidency()
            ledger = residency.ledger
            try await residency.load(runtime: runtime, observeSystem: preview)
            var meshes = try SnapshotLabScene.makeMeshes()
            if !state.scenes.isEmpty { try await ReplayScene.prepare(&meshes, assets: residency, runtime: runtime) }
            let route = try ContinuityRoute(visible: preview, preview: true, runtime: runtime,
                lane: ContinuityRoute.lane(ContinuityRoute.base), meshes: meshes, assets: residency, sessionQueue: sessionQueue)
            defer {
                failure = route.presentationFailure
                route.window?.close()
            }
            // Let AppKit commit the newly ordered nonactivating panel before the first measured frame.
            if preview { try await Task.sleep(for: .milliseconds(100)) }
            if let trace {
                guard let window = route.window else { throw Failure.capture }
                try trace.monitorInterruptions(in: window)
            }
            let deadline = ContinuousClock.now + .seconds(40)
            let scratch = preview ? nil : try ReplayReadback(route: route)
            if verify, let scratch { result.changedPixels = try await ReplayScene.verify(state.scenes, route: route, scratch: scratch) }
            var stamps: [Double] = []
            func render(_ probe: ReplayCaptureProfile? = nil) async throws -> [ReplayStateCheckpoint] {
                var images = [ReplayStateCheckpoint]()
                for tick in ticks {
                    try Task.checkCancellation()
                    guard ContinuousClock.now < deadline else { throw Failure.capture }
                    if limited && !images.isEmpty { throw ReplaySoak.CaptureLimit() }
                    let index = Int(tick) - 1
                    let scene: RenderSceneSnapshot
                    if let initial = state.scenes.first {
                        scene = try state.scenes[index].snapshot(tick: Int(tick), cut: change && tick == 4, initial: initial)
                    } else {
                        guard let point = ContinuityRoute.base.offset(by: state.positions[index]) else { throw Failure.capture }
                        scene = try route.scene(Int(tick), position: point, origin: ContinuityRoute.base, cut: change && tick == 4)
                    }
                    let pixels = try await route.draw(scene, display: preview, replay: scratch, probe: probe)
                    if probe?.capture == false {
                        guard pixels.isEmpty else { throw Failure.capture }
                        continue
                    }
                    guard pixels.count == 640 * 360 * 4 else { throw Failure.capture }
                    if preview {
                        guard let time = route.lastPresentedTime, time > 0 else { throw Failure.capture }
                        stamps.append(time)
                        result.presented += 1
                    }
                    let digest = Array(SHA256.hash(data: pixels))
                    for lane in 0..<4 {
                        let value = digest[(lane * 8)..<(lane * 8 + 8)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                        images.append(.init(tick: tick, subsystem: "visual.\(lane)", value: Int64(bitPattern: value)))
                    }
                }
                guard ContinuousClock.now < deadline else { throw Failure.capture }
                return images
            }
            if profile, let expected, let scratch {
                let off = ReplayCaptureProfile(capture: false)
                let on = ReplayCaptureProfile(capture: true)
                let reference = expected.checkpoints.filter { $0.subsystem.hasPrefix("visual.") }
                for (index, enabled) in ReplayCaptureProfile.sequence.enumerated() {
                    let probe = index < 2 ? ReplayCaptureProfile(capture: enabled) : (enabled ? on : off)
                    let images = try await probe.measure(frames: ticks.count) { try await render(probe) }
                    if enabled {
                        result.images = images
                        if images != reference { break }
                    }
                }
                if result.images == reference &&
                    state.checkpoints == expected.checkpoints.filter({ !$0.subsystem.hasPrefix("visual.") }) {
                    result.profile = try .init(off: off.report(frames: 4 * ticks.count),
                                               on: on.report(frames: 4 * ticks.count),
                                               sharedReadbackBytes: scratch.buffer.allocatedSize)
                }
            } else {
                while true {
                    stamps.removeAll(keepingCapacity: true)
                    result.images = try await render()
                    guard let trace else { break }
                    guard let expected else { throw Failure.invalidRecording }
                    let checkpoints = (state.checkpoints + result.images).sorted {
                        ($0.tick, $0.subsystem) < ($1.tick, $1.subsystem)
                    }
                    if try expected.compare(actual: checkpoints).first != nil { break }
                    if try trace.appendDrainedLap(timestamps: stamps, device: route.renderer.device) { break }
                }
            }
        } catch let limit as ReplaySoak.CaptureLimit {
            failure = failure ?? limit
        } catch { failure = failure ?? (error as? NativePresentedSession.Failure) ?? Failure.capture }
        runtime.stopAdmission()
        guard await runtime.shutdownAndDrain(timeout: 5) == .drained, runtime.shutdown().completed else {
            throw Failure.drain
        }
        guard let ledger, try await ledger.waitForDrain(timeout: .milliseconds(500)) != nil else {
            throw Failure.drain
        }
        if let failure { throw failure }
        return result
    }
}
