import AegisCore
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
            guard let url = Bundle.module.url(forResource: "sector-\(index)", withExtension: "mesh.json",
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
            guard (2...4).contains(arguments.count), !arguments[1].isEmpty, !arguments[1].hasPrefix("-")
            else { throw Failure.arguments }
            let record = arguments[0] == "--replay-record"
            let url = URL(fileURLWithPath: arguments[1])
            let options = Set(arguments.dropFirst(2))
            let preview = options.contains("--preview")
            let visual = preview || options.contains("--offscreen")
            let changeImage = options.contains("--change-image")
            let changeState = options.contains("--change-state")
            guard options.count == arguments.count - 2,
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
            if visual {
                let positions = observations
                var images: [ReplayStateCheckpoint] = []
                let render: @MainActor () async throws -> Void = {
                    images = try await capture(ticks: ticks, positions: positions, preview: preview, change: changeImage)
                }
                if preview { try ContinuityRoute.withApplication(preview: true, operation: render) }
                else { try await render() }
                observations += images
                observations.sort { ($0.tick, $0.subsystem) < ($1.tick, $1.subsystem) }
            }
            let comparison = try expected?.compare(actual: observations)
            if record {
                let session = try ReplaySession(timeline: timeline, checkpoints: observations)
                try session.encoded().write(to: url, options: .withoutOverwriting)
            }
            let result = Output(status: comparison?.status ?? "recorded",
                mode: preview ? "preview" : visual ? "offscreen" : "headless",
                presentedFrames: preview ? ticks.count : 0, comparison: comparison)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            print(String(decoding: try encoder.encode(result), as: UTF8.self))
            return comparison?.first == nil ? 0 : 2
        } catch {
            let reason: String
            switch error {
            case Failure.arguments: reason = "arguments"
            case Failure.drain: reason = "drain"
            case Failure.capture: reason = "capture"
            case let failure as RoutePresentation.Failure: reason = failure.rawValue
            case ReplayInputBundle.Failure.incompatible: reason = "incompatible"
            default: reason = "invalidRecordingOrIO"
            }
            print(#"{"schemaVersion":1,"status":"error","reason":"\#(reason)"}"#)
            return 1
        }
    }

    private static func capture(ticks: [UInt32], positions: [ReplayStateCheckpoint], preview: Bool,
                                change: Bool) async throws -> [ReplayStateCheckpoint] {
        let runtime = EngineRuntime(configuration: .nativeLab, jobSystemConfiguration:
            EngineJobSystemConfiguration(maximumConcurrentJobs: 1, maximumQueuedJobs: 2))
        try runtime.start()
        var images: [ReplayStateCheckpoint] = []
        var failure: (any Error)?
        var ledger: ResourceResidencyBudget?
        do {
            let residency = RouteResidency()
            ledger = residency.ledger
            try await residency.load(runtime: runtime)
            let route = try ContinuityRoute(visible: preview, preview: true, runtime: runtime,
                lane: ContinuityRoute.lane(ContinuityRoute.base), meshes: SnapshotLabScene.makeMeshes(), assets: residency)
            defer {
                failure = route.presentationFailure
                route.window?.close()
            }
            // Let AppKit commit the newly ordered nonactivating panel before the first measured frame.
            if preview { try await Task.sleep(for: .milliseconds(100)) }
            for tick in ticks {
                let x = Double(positions[Int(tick) - 1].value) / 8
                guard let point = ContinuityRoute.base.offset(by: [x, -0.375, -5.75]) else { throw Failure.capture }
                let scene = try route.scene(Int(tick), position: point, origin: ContinuityRoute.base,
                                            cut: change && tick == 4)
                let pixels = try await route.draw(scene, display: preview)
                guard pixels.count == 640 * 360 * 4 else { throw Failure.capture }
                let digest = Array(SHA256.hash(data: pixels))
                for lane in 0..<4 {
                    let value = digest[(lane * 8)..<(lane * 8 + 8)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                    images.append(.init(tick: tick, subsystem: "visual.\(lane)", value: Int64(bitPattern: value)))
                }
            }
        } catch { failure = failure ?? Failure.capture }
        runtime.stopAdmission()
        guard await runtime.shutdownAndDrain(timeout: 5) == .drained, runtime.shutdown().completed else {
            throw Failure.drain
        }
        guard let ledger else { throw Failure.drain }
        for _ in 0..<100 where ledger.snapshot.liveLeaseCount > 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard ledger.snapshot.liveLeaseCount == 0, ledger.snapshot.currentEstimatedByteCount == 0
        else { throw Failure.drain }
        if let failure { throw failure }
        return images
    }
}
