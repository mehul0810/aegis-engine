import AegisAssets
import AegisCore
import AegisMetal
import AegisPlatform
import CryptoKit
import Foundation
import Metal

/// Fixed landscape output for the same actor and 96-tick take used by the
/// portrait editor. This command never presents a window or sets app defaults.
@MainActor
enum CharacterLabUHD {
    typealias Resolution = SerialSRGBResolution
    typealias Failure = CharacterLabAsset.Failure
    static let size = SIMD2(3840, 2160)
    private static let keys: Set<Int> = [0, 12, 19, 42, 68]
    private static let budget = 0.85 * 1000 / 60

    private struct Shot {
        let file: URL
        let mode: Resolution.Mode
        var light = CharacterLabLight.studio
        var view = "face"
        var project: URL?
        var lashCoverage = false

        init(_ argv: [String]) throws {
            guard (4...11).contains(argv.count), argv[2] == "--uhd",
                  (1...4096).contains(argv[1].utf8.count), let mode = Resolution.Mode(rawValue: argv[3])
            else { throw DemoArgumentsError.usage }
            self.mode = mode
            file = URL(fileURLWithPath: argv[1])
            lashCoverage = argv.count > 4 && argv[4] == "--lash-coverage"
            let first = lashCoverage ? 5 : 4
            guard (argv.count - first).isMultiple(of: 2) else { throw DemoArgumentsError.usage }
            var used = Set<String>()
            for i in stride(from: first, to: argv.count, by: 2) {
                let key = argv[i], value = argv[i + 1]
                guard used.insert(key).inserted, (1...4096).contains(value.utf8.count), !value.hasPrefix("--")
                else { throw DemoArgumentsError.usage }
                switch key {
                case "--project": project = URL(fileURLWithPath: value)
                case "--view" where ["face", "body", "profile", "eye", "hairline"].contains(value):
                    view = value
                case "--light":
                    guard let light = CharacterLabLight(rawValue: value) else { throw DemoArgumentsError.usage }
                    self.light = light
                default: throw DemoArgumentsError.usage
                }
            }
        }
    }

    static func run(_ argv: [String]) throws {
        let shot = try Shot(argv)
        let ledger = CharacterLabSession.budget()
        let output = try ProcessInfo.processInfo.environment["AEGIS_WEATHER_EVIDENCE_DIR"].map { path in
            guard !path.isEmpty else { throw Failure.invalidCapture }
            let base = shot.file.deletingPathExtension().lastPathComponent
            let name = "UHD-\(base)-\(shot.view)-\(shot.light.rawValue)-\(shot.mode.rawValue)"
            return try CharacterOutputDirectory(parent: URL(fileURLWithPath: path), name: name)
        }
        var report = try autoreleasepool { try measure(shot, ledger: ledger, evidence: output) }
        let drained = ledger.snapshot
        guard drained.liveLeaseCount == 0, drained.currentEstimatedByteCount == 0,
              drained.currentLogicalByteCount == 0 else { throw Failure.invalidCapture }
        report["outstandingLeases"] = drained.liveLeaseCount
        report["ledgerPeakEstimatedBytes"] = drained.peakEstimatedByteCount
        report["ledgerPeakLogicalBytes"] = drained.peakLogicalByteCount
        report["sampledProcessPeakBytes"] = drained.peakProcessPhysicalFootprintBytes
        report["sampledMetalPeakBytes"] = drained.peakMetalDeviceAllocationBytes
        let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
        if let output {
            try output.write(data, name: "report.json")
            _ = try output.publish()
        }
        print(String(decoding: data, as: UTF8.self))
    }

    private static func digest(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func distribution(_ values: [Double], expected: Int) -> [String: Double] {
        guard values.count == expected, !values.isEmpty else { return [:] }
        let v = values.sorted()
        func p(_ fraction: Double) -> Double { v[Int(ceil(Double(v.count) * fraction)) - 1] }
        return ["p50": p(0.50), "p95": p(0.95), "p99": p(0.99), "maximum": p(1)]
    }

    private static func monitor(_ device: any MTLDevice, _ ledger: ResourceResidencyBudget) -> NativeResourcePressureMonitor? {
        typealias Policy = ResourcePressurePolicy
        let cap = device.recommendedMaxWorkingSetSize
        guard cap > 0,
              let metal = Policy.ByteThresholds(lowWaterBytes: cap / 2, warningBytes: cap / 4 * 3,
                                                criticalBytes: cap / 8 * 7),
              let estimates = Policy.ByteThresholds(lowWaterBytes: 352 << 20, warningBytes: 432 << 20,
                                                    criticalBytes: 480 << 20),
              let config = Policy.Configuration(budgetLimits: ledger.limits, engineEstimateThresholds: estimates,
                  maximumOptionalAdmissionEstimatedBytes: 96 << 20, maximumResidencyReductionEstimatedBytes: 96 << 20,
                  minimumRecoverySamples: 4, recoveryCooldownNanoseconds: 500_000_000,
                  metalAllocationThresholds: metal, observesSystemPressure: false) else { return nil }
        return NativeResourcePressureMonitor(budget: ledger, configuration: config, device: device)
    }


    /// One native sample per pixel at the same vertical angle as the editor.
    /// Copy just the fitted actor. No extra draw or camera change in the live session.
    static func still(_ state: CharacterLabInspectorState) throws -> Data {
        guard state.canSaveUHD else { throw Failure.invalidCapture }
        let session = try CharacterLabSession(portraitsOf: state.session)
        try session.hero.apply(state.hero.design)
        let device = session.hero.renderer.device
        let output = try Resolution(device: device, ledger: session.ledger, output: size,
                                    budgetMilliseconds: budget, metal4Supported: false)
        let charge = try reserveReadback(session.ledger)
        defer { withExtendedLifetime(charge) {} }
        let reader = try WeatherReadback(device: device, width: size.x, height: size.y)
        func render() throws -> Resolution.Frame {
            try output.draw(mode: .native, admission: nil) { target in
                try session.draw(tick: state.tick, yaw: state.yaw, light: state.light, portrait: state.camera == 1,
                                 hand: state.camera == 2, detail: state.detail, smoothMotion: state.smoothMotion,
                                 pass: target) { _ in }
                guard session.hero.samples == 1, session.lastDraws > 0 else { throw Failure.invalidCapture }
                return session.lastGPU
            }
        }
        if session.hero.design.extended { _ = try render() }
        let frame = try render()
        let pixels = try withExtendedLifetime(frame) {
            try reader.finish(try session.hero.renderer.beginFrame(), texture: frame.texture)
        }
        return try CharacterLabSession.picturePNG(pixels, width: size.x, height: size.y)
    }

    private static func reserveReadback(_ ledger: ResourceResidencyBudget) throws -> ResourceResidencyLease {
        // Shared readback plus two raw BGRA frame equivalents for comparison
        // or PNG conversion. Framework-private memory is outside this estimate.
        let bytes = size.x * size.y * 4 * 3
        guard let estimate = ResourceResidencyEstimate(logicalByteCount: bytes, estimatedByteCount: bytes)
        else { throw Failure.invalidCapture }
        return try ledger.admit(estimate, to: .staging)
    }

    private static func measure(_ shot: Shot, ledger: ResourceResidencyBudget,
                                evidence: CharacterOutputDirectory?) throws -> [String: Any] {
        let session = try CharacterLabSession(url: shot.file, scenario: .portrait, ledger: ledger,
                                              lashCoverage: shot.lashCoverage)
        let hero = session.hero
        let device = hero.renderer.device
        guard hero.model.detailed else { throw Failure.invalidPack }
        let stem = shot.file.deletingPathExtension().lastPathComponent
        let alternate = stem == hero.pack.name + "-alt"
        guard stem == hero.pack.name || alternate else { throw Failure.invalidPack }
        var inputSHA256: String?
        if let url = shot.project {
            let record = try CharacterDesign.Project.readWithBytes(url)
            guard record.project.source == hero.pack.sha256, record.project.base == hero.pack.name,
                  record.project.alternate == alternate else { throw Failure.invalidPack }
            try hero.apply(record.project.design())
            inputSHA256 = digest(SHA256.hash(data: record.bytes))
        }
        let project = CharacterDesign.Project(design: hero.design, pack: hero.pack, alternate: alternate)
        let hardware = NativeHardwareReport(device: device, screen: nil)
        let probe = shot.mode == .native ? nil : NativeMetal4Diagnostic.runBound(device: device)
        let environment = hardware.techniqueEnvironment(engineRevision: "unqualified", workloadID: "character-uhd",
                                                        metal4Diagnostic: probe)
        let supported = probe?.report.status == .passed && GraphicsRoute.metal4Spatial.supported(in: environment)
        if shot.mode == .metal4 && !supported { throw Resolution.Failure.unsupported }
        let pressure = monitor(device, ledger)
        defer { pressure?.stop() }
        let output = try Resolution(device: device, ledger: ledger, output: size,
                                    budgetMilliseconds: budget, metal4Supported: supported)
        let charge = try reserveReadback(ledger)
        defer { withExtendedLifetime(charge) {} }
        let reader = try WeatherReadback(device: device, width: size.x, height: size.y)
        let detail = CharacterLab.Detail(rawValue: shot.view)
        let yaw: Float = shot.view == "profile" ? -0.95 : 0
        var pressureSamples = 0
        var keepCandidate = shot.mode == .adaptive
        func frame(_ mode: Resolution.Mode, _ tick: Int) throws -> Resolution.Frame {
            let decision = pressure?.sample()
            if decision != nil { pressureSamples += 1 }
            let admission = mode == .native && !keepCandidate ? nil : decision?.optionalAdmission
            return try output.draw(mode: mode, admission: admission) { pass in
                try session.draw(tick: tick, yaw: yaw, light: shot.light, portrait: shot.view != "body",
                                 detail: detail, pass: pass) { _ in }
                guard hero.samples == 1, session.lastDraws > 0 else { throw Failure.invalidCapture }
                return session.lastGPU
            }
        }
        func pixels(_ frame: Resolution.Frame) throws -> Data {
            guard frame.texture.width == size.x, frame.texture.height == size.y,
                  frame.texture.pixelFormat == .bgra8Unorm_srgb else { throw Failure.invalidCapture }
            return try withExtendedLifetime(frame) {
                try reader.finish(try hero.renderer.beginFrame(), texture: frame.texture)
            }
        }

        // These checks only qualify a within-run experiment on this one
        // shot. They never enter the technique registry or set a user default.
        var qualification = "notRequested"
        var calibration = [[String: Any]]()
        var timingTrials = [[String: Any]]()
        var effective = shot.mode
        if shot.mode == .adaptive {
            qualification = supported ? "checking" : "unsupported"
            effective = .native
            if supported {
                do {
                    // Match the settled renderer used by the measured take.
                    // The first extended portrait can differ by a code value.
                    _ = try frame(.native, 0)
                    _ = try frame(.metal4, 0)
                    var accepted = true
                    for tick in keys.sorted() {
                        try autoreleasepool {
                            let reference = try pixels(frame(.native, tick))
                            let candidate = try pixels(frame(.metal4, tick))
                            let check = try comparison(reference, candidate)
                            calibration.append(["tick": tick, "nativeSHA256": digest(SHA256.hash(data: reference)),
                                                "scaledSHA256": digest(SHA256.hash(data: candidate)),
                                                "overallMAE": check.overall, "centerMAE": check.center,
                                                "centerP99": check.p99, "clippedWhites": check.clipped])
                            if !check.passed { accepted = false }
                        }
                    }
                    if accepted {
                        let ticks = Array(stride(from: 0, to: 96, by: 4))
                        func cost(_ mode: Resolution.Mode) throws -> (Double, Double)? {
                            var samples = [Double](), wall = [Double]()
                            for _ in 0..<5 { _ = try frame(mode, 0) }
                            for tick in ticks {
                                try autoreleasepool {
                                    let start = ProcessInfo.processInfo.systemUptime
                                    let value = try frame(mode, tick)
                                    wall.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
                                    if let ms = value.gpuMS { samples.append(ms) }
                                }
                            }
                            timingTrials.append(["mode": mode.rawValue, "ticks": ticks, "gpuSamples": samples.count,
                                                "gpuMS": samples.count == ticks.count ? samples : [], "wallMS": wall])
                            guard let gpu = distribution(samples, expected: ticks.count)["p95"],
                                  let elapsed = distribution(wall, expected: ticks.count)["p95"] else { return nil }
                            return (gpu, elapsed)
                        }
                        if let native = try cost(.native), let reduced = try cost(.metal4) {
                            calibration.append(["pairedTicks": ticks.count, "nativeGPU95": native.0,
                                                "scaledGPU95": reduced.0, "nativeWall95": native.1,
                                                "scaledWall95": reduced.1])
                            if reduced.0 < native.0 && reduced.1 < native.1 {
                                effective = .adaptive
                                qualification = "localComparisonAccepted"
                            } else { qualification = "noMeasuredBenefit" }
                        } else { qualification = "missingTiming" }
                    } else { qualification = "qualityRejected" }
                } catch Resolution.Failure.pressure {
                    qualification = "pressure"
                } catch Resolution.Failure.resolve {
                    qualification = "resolveFailed"
                } catch Resolution.Failure.allocation {
                    qualification = "allocationFailed"
                }
            }
        }
        // If the optional path lost the comparison, the next native draw
        // drops the candidate generation before the take starts.
        keepCandidate = effective == .adaptive
        var gpu = [Double](), wall = [Double](), scaling = [Double]()
        var inputs = [Int](), reasons = [String: Int](), hashes = [String: String]()
        var poses = Data()
        var timeline = [[String: Any]]()
        timeline.reserveCapacity(96)
        let thermal = ProcessInfo.processInfo.thermalState.rawValue
        for i in 0..<8 { _ = try frame(effective == .adaptive ? .native : effective, i) }
        for tick in 0..<96 {
            try autoreleasepool {
                let start = ProcessInfo.processInfo.systemUptime
                let result = try frame(effective, tick)
                let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
                guard elapsed.isFinite, elapsed > 0 else { throw Failure.invalidCapture }
                wall.append(elapsed)
                var sample: [String: Any] = ["tick": tick, "width": result.input.x, "height": result.input.y,
                                             "reason": result.reason.rawValue, "serialMS": elapsed]
                sample["sceneMS"] = result.sceneMS
                sample["scaleMS"] = result.scaleMS
                sample["gpuMS"] = result.gpuMS
                timeline.append(sample)
                if let ms = result.gpuMS { gpu.append(ms) }
                if let ms = result.scaleMS { scaling.append(ms) }
                inputs.append(result.input.x)
                reasons[result.reason.rawValue, default: 0] += 1
                guard let source = session.lastPose else { throw Failure.invalidPose }
                let pose = try hero.fittedPose(source)
                for local in pose.locals {
                    let t = local.translation, r = local.rotationXYZW, s = local.scale
                    for v in [t.x,t.y,t.z,r.x,r.y,r.z,r.w,s.x,s.y,s.z] {
                        withUnsafeBytes(of: v.bitPattern.littleEndian) { poses.append(contentsOf: $0) }
                    }
                }
                if keys.contains(tick) {
                    let data = try pixels(result)
                    hashes[String(tick)] = digest(SHA256.hash(data: data))
                    if let evidence {
                        try evidence.write(CharacterLabSession.picturePNG(data, width: size.x, height: size.y),
                                           name: "Frame-\(tick).png")
                    }
                }
            }
        }
        // Revisit the exact initial tier rather than comparing a native
        // opening image with a later scaled frame.
        let reset = try pixels(frame(inputs[0] == size.x ? .native : .metal4, 0))
        guard hashes["0"] == digest(SHA256.hash(data: reset)), Set(hashes.values).count >= 2
        else { throw Failure.invalidCapture }
        let designSHA256 = digest(SHA256.hash(data: try project.encoded()))
        return [
            "schemaVersion": 1, "scope": "offscreenDiagnostic", "presentedFrames": 0, "resetExact": true,
            "device": device.name, "os": hardware.macOSVersion, "view": shot.view, "light": shot.light.rawValue,
            "lashCoverage": shot.lashCoverage, "base": stem, "assetSHA256": digest(hero.pack.sha256),
            "projectSHA256": inputSHA256 ?? designSHA256, "designSHA256": designSHA256,
            "hasProject": inputSHA256 != nil, "elapsedSamples": wall.count,
            "width": size.x, "height": size.y, "format": "BGRA8_sRGB", "frameCount": 96,
            "targetFPS": 60, "budgetMS": budget, "requested": shot.mode.rawValue, "mode": effective.rawValue,
            "probe": probe?.report.status.rawValue ?? "notRequested", "metal4SpatialGate": supported,
            "comparison": qualification, "calibration": calibration, "timingTrials": timingTrials, "widthByTick": inputs, "reasons": reasons,
            "gpuMS": distribution(gpu, expected: 96), "gpuSamples": gpu.count, "timeline": timeline,
            "scaleMS": distribution(scaling, expected: inputs.filter { $0 < size.x }.count),
            "serialFrameMS": distribution(wall, expected: 96), "pixelsSHA256": hashes,
            "poseSHA256": digest(SHA256.hash(data: poses)),
            "pressureSamples": pressureSamples, "thermalStart": thermal, "thermalEnd": ProcessInfo.processInfo.thermalState.rawValue
        ]
    }

    private struct Difference {
        let overall, center: Double
        let p99, clipped: Int
        var passed: Bool { overall <= 4 && center <= 6 && p99 <= 40 && clipped == 0 }
    }

    /// Absolute RGB differences in encoded SDR values. The central third
    /// of each axis isolates the face. Ignore the unused alpha byte.
    private static func comparison(_ original: Data, _ resolved: Data) throws -> Difference {
        let pixels = size.x * size.y
        guard original.count == pixels * 4, original.count == resolved.count else { throw Failure.invalidCapture }
        var total = 0, central = 0, clipped = 0
        var histogram = [Int](repeating: 0, count: 256)
        original.withUnsafeBytes { a in
            resolved.withUnsafeBytes { b in
                let source = a.bindMemory(to: UInt8.self)
                let target = b.bindMemory(to: UInt8.self)
                for y in 0..<size.y {
                    let row = (size.y / 3 ..< 2 * size.y / 3).contains(y)
                    for x in 0..<size.x {
                        let center = row && (size.x / 3 ..< 2 * size.x / 3).contains(x)
                        let i = (y * size.x + x) * 4
                        if target[i] == 255 && target[i+1] == 255 && target[i+2] == 255 &&
                           (source[i] < 255 || source[i+1] < 255 || source[i+2] < 255) { clipped += 1 }
                        for channel in i..<(i+3) {
                            let d = abs(Int(source[channel]) - Int(target[channel]))
                            total += d
                            if center { central += d; histogram[d] += 1 }
                        }
                    }
                }
            }
        }
        let samples = pixels / 9 * 3
        var cumulative = 0, p99 = 255
        for (d, count) in histogram.enumerated() {
            cumulative += count
            if cumulative * 100 >= samples * 99 { p99 = d; break }
        }
        return .init(overall: Double(total) / Double(pixels * 3),
                     center: Double(central) / Double(samples), p99: p99, clipped: clipped)
    }
}
