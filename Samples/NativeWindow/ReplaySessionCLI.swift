import AegisCore
import AegisPlatform
import CryptoKit
import Foundation

/// A fixed diagnostic route. Neither bindings nor state semantics belong to the engine.
@MainActor
enum ReplaySessionCLI {
    private enum Action: Sendable { case right, axis }
    private enum Failure: Error { case arguments, invalidRecording, capture, drain }
    private struct Output: Encodable {
        let schemaVersion = 1
        let status: String
        let mode: String
        let presentedFrames: Int
        let comparison: ReplaySession.Report?
        var pilot: NativePresentedSession.Summary?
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

    private static func fixture() throws -> ReplayTimeline {
        guard let executable = Bundle.main.executableURL else { throw Failure.invalidRecording }
        let build = SHA256.hash(data: try read(executable, limit: 128 << 20))
        var assets = SHA256()
        for index in 0...1 {
            guard let url = try demoResources.require().url(forResource: "sector-\(index)", withExtension: "mesh.json",
                                               subdirectory: "SectorFixtures") else { throw Failure.invalidRecording }
            assets.update(data: SHA256.hash(data: try read(url, limit: 4096)).withUnsafeBytes { Data($0) })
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
            guard (pilot || (2...4).contains(arguments.count)), !arguments[1].isEmpty, !arguments[1].hasPrefix("-")
            else { throw Failure.arguments }
            let record = arguments[0] == "--replay-record"
            let url = URL(fileURLWithPath: arguments[1])
            let options = Set(arguments.dropFirst(2).prefix(pilot ? 1 : 2))
            let preview = options.contains("--preview")
            let visual = preview || options.contains("--offscreen")
            let changeImage = options.contains("--change-image")
            let changeState = options.contains("--change-state")
            guard pilot || options.count == arguments.count - 2,
                  options.isSubset(of: ["--preview", "--offscreen", "--change-image", "--change-state"]),
                  !(preview && options.contains("--offscreen")), !(changeState && changeImage),
                  !changeImage || visual, !record || (!preview && !changeState && !changeImage)
            else { throw Failure.arguments }

            let reference = try fixture()
            let expected = record ? nil : try ReplaySession(data: read(url, limit: ReplaySession.maximumEncodedBytes),
                expectedEngineID: reference.input.engineID, expectedAssetID: reference.input.assetID)
            let timeline = expected?.timeline ?? reference
            guard timeline.input.encoded() == reference.input.encoded(), timeline.frames == reference.frames,
                  timeline.maximumSteps == reference.maximumSteps,
                  timeline.maximumElapsedMicroseconds == reference.maximumElapsedMicroseconds
            else { throw Failure.invalidRecording }
            let bindings = try ActionInput<Action>.Bindings([
                .init(.key(7), to: .right), .init(.controllerAxis(device: 1, code: 0), to: .axis)
            ])
            var position = Int64(timeline.input.seed)
            var observations: [ReplayStateCheckpoint] = []
            try timeline.play(bindings: bindings) { tick, _, input in
                position += Int64(((input.values[.right] ?? 0) + (input.values[.axis] ?? 0)) * 2)
                if changeState && tick == 3 { position += 1 }
                observations.append(.init(tick: tick, subsystem: "movement", value: position))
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
            var presented = 0
            if visual {
                let positions = observations
                var captureResult = Capture()
                let render: @MainActor () async throws -> Void = {
                    captureResult = try await capture(ticks: ticks, positions: positions, preview: preview,
                                                      change: changeImage, trace: trace, expected: expected)
                }
                if preview { try ContinuityRoute.withApplication(preview: true, operation: render) }
                else { try await render() }
                presented = captureResult.presented
                observations += captureResult.images
                observations.sort { ($0.tick, $0.subsystem) < ($1.tick, $1.subsystem) }
            }
            let comparison = try expected?.compare(actual: observations)
            if record {
                let session = try ReplaySession(timeline: timeline, checkpoints: observations)
                try session.encoded().write(to: url, options: .withoutOverwriting)
            }
            let summary = comparison?.first == nil ? try trace?.finish() : nil
            let result = Output(status: comparison?.status ?? "recorded",
                mode: pilot ? "pilot" : preview ? "preview" : visual ? "offscreen" : "headless",
                presentedFrames: presented, comparison: comparison, pilot: summary)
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
            case Failure.capture: reason = "capture"
            case NativePresentedSession.Failure.interrupted: reason = "interrupted"
            case is NativePresentedSession.Failure: reason = "sessionTrace"
            case let failure as RoutePresentation.Failure: reason = failure.rawValue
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
    }

    private static func capture(ticks: [UInt32], positions: [ReplayStateCheckpoint], preview: Bool,
                                change: Bool, trace: NativePresentedSession?,
                                expected: ReplaySession?) async throws -> Capture {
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
            let route = try ContinuityRoute(visible: preview, preview: true, runtime: runtime,
                lane: ContinuityRoute.lane(ContinuityRoute.base), meshes: SnapshotLabScene.makeMeshes(), assets: residency)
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
            while true {
                var stamps: [Double] = []
                result.images.removeAll(keepingCapacity: true)
                for tick in ticks {
                    try Task.checkCancellation()
                    if trace != nil && ContinuousClock.now >= deadline { throw Failure.capture }
                    let x = Double(positions[Int(tick) - 1].value) / 8
                    guard let point = ContinuityRoute.base.offset(by: [x, -0.375, -5.75]) else { throw Failure.capture }
                    let scene = try route.scene(Int(tick), position: point, origin: ContinuityRoute.base,
                                                cut: change && tick == 4)
                    let pixels = try await route.draw(scene, display: preview)
                    guard pixels.count == 640 * 360 * 4 else { throw Failure.capture }
                    if preview {
                        guard let time = route.lastPresentedTime, time > 0 else { throw Failure.capture }
                        stamps.append(time)
                        result.presented += 1
                    }
                    let digest = Array(SHA256.hash(data: pixels))
                    for lane in 0..<4 {
                        let value = digest[(lane * 8)..<(lane * 8 + 8)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                        result.images.append(.init(tick: tick, subsystem: "visual.\(lane)", value: Int64(bitPattern: value)))
                    }
                }
                guard let trace else { break }
                guard let expected else { throw Failure.invalidRecording }
                let checkpoints = (positions + result.images).sorted { ($0.tick, $0.subsystem) < ($1.tick, $1.subsystem) }
                // Return the first failing lap through the normal divergence reporter.
                if try expected.compare(actual: checkpoints).first != nil { break }
                if try trace.appendDrainedLap(timestamps: stamps, device: route.renderer.device) { break }
            }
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
