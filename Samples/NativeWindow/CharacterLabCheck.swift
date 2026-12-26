import AegisAssets
import AegisCore
import CryptoKit
import Foundation
import Metal

@MainActor
enum CharacterLabCheck {
    typealias Failure = CharacterLabAsset.Failure

    private struct Options {
        let url: URL
        let scenario: CharacterLabScenario
        var light = CharacterLabLight.studio
        var listener = false
        var allFrames = false
        var exchange = false
        var count: Int?
        var save = CharacterLabAsset.SaveMode.memory
        var cycles = 1

        init(_ argv: [String]) throws {
            guard (4...10).contains(argv.count), argv.count.isMultiple(of: 2),
                  let take = CharacterLabScenario(rawValue: argv[3]), !argv[1].isEmpty
            else { throw DemoArgumentsError.usage }
            url = URL(fileURLWithPath: argv[1])
            scenario = take
            var flags = Set<String>()
            for i in stride(from: 4, to: argv.count, by: 2) {
                let key = argv[i], value = argv[i+1]
                guard flags.insert(key).inserted, !value.isEmpty, !value.hasPrefix("--"), value.utf8.count <= 4096
                else { throw DemoArgumentsError.usage }
                switch key {
                case "--frames":
                    guard (take == .conversation && ["all", "exchange"].contains(value))
                       || (take == .movement && value == "all") else { throw DemoArgumentsError.usage }
                    allFrames = true
                    exchange = value == "exchange"
                case "--view":
                    guard take == .conversation, value == "listener" else { throw DemoArgumentsError.usage }
                    listener = true
                case "--actors":
                    guard take == .population, let n = Int(value), [4,16,32,64].contains(n)
                    else { throw DemoArgumentsError.usage }
                    count = n
                case "--cycles":
                    guard take == .sustained, let n = Int(value), (1...60).contains(n)
                    else { throw DemoArgumentsError.usage }
                    cycles = n
                case "--light":
                    guard let choice = CharacterLabLight(rawValue: value) else { throw DemoArgumentsError.usage }
                    light = choice
                case "--record", "--restore":
                    guard take == .replay, case .memory = save else { throw DemoArgumentsError.usage }
                    let file = URL(fileURLWithPath: value)
                    save = key == "--record" ? .record(file) : .restore(file)
                default: throw DemoArgumentsError.usage
                }
            }
            guard !exchange || !listener else { throw DemoArgumentsError.usage }
        }
    }

    static func run(_ argv: [String]) throws {
        let options = try Options(argv)
        let ledger = CharacterLabSession.budget()
        var result = try autoreleasepool { try execute(options, ledger: ledger) }
        let drained = ledger.snapshot
        guard drained.liveLeaseCount == 0, drained.currentLogicalByteCount == 0, drained.peakLiveLeaseCount > 0
        else { throw Failure.invalidCapture }
        result["outstandingLeases"] = drained.liveLeaseCount
        result["peakRendererBytes"] = drained.peakLogicalByteCount
        result["peakRendererLeases"] = drained.peakLiveLeaseCount
        result["status"] = "passed"
        let bytes = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
        print(String(decoding: bytes, as: UTF8.self))
    }

    private static func auditBlinkCadence() throws -> Double {
        guard let policy = CharacterFidelity(closeMetres: 3, farMetres: 7) else { throw Failure.invalidPose }
        var checked = 0
        for (distance, load) in [(5.0, AdaptiveDetail.Tier.full), (9, .balanced), (9, .constrained)] {
            let actor = SimulationRelevance(id: 2, critical: false, visible: true, distance: distance,
                                            predictedDistance: distance, lastDetailTick: nil)
            for tick in 0..<96 {
                guard let timing = policy.sample(actor, tick: UInt64(tick), lastTick: 95, load: load)
                else { throw Failure.invalidPose }
                func closure(_ t: Int) -> Float { CharacterLabAsset.eyelidClosure((t + 17) % 96) }
                let a = closure(Int(timing.firstTick)), b = closure(Int(timing.lastTick))
                let direct = CharacterLabSession.requiresBlinkKey(tick: tick, index: 1, timing: timing)
                let value = direct ? closure(tick) : a + (b - a) * timing.blend
                guard value == closure(tick) else { throw Failure.invalidPose }
                checked += 1
            }
        }
        return Double(checked)
    }

    private static func execute(_ options: Options, ledger: ResourceResidencyBudget) throws -> [String:Any] {
        let scenario = options.scenario
        let session = try CharacterLabSession(url: options.url, scenario: scenario, count: options.count,
                                              ledger: ledger, save: options.save, exchange: options.exchange)
        let model = session.hero.model
        var measures = [String:Double]()
        switch scenario {
        case .movement, .interaction, .recovery, .anatomy:
            measures = try model.auditMotor(scenario: scenario)
        case .conversation, .environment, .population:
            if scenario == .population { measures["blinkCadenceChecks"] = try auditBlinkCadence() }
            for (i,lab) in session.labs.enumerated() {
                let audit = try lab.model.auditPerformance(scenario: scenario, attention: session.attention)
                for (name, value) in audit { measures[i == 0 ? name : "fit\(i)." + name] = value }
            }
        case .replay: measures["matchedAfterRestore"] = Double(session.replay.count - 34)
        default: measures["maxSoleHeightErrorMM"] = Double(try model.checkMotion()) * 10
        }
        if options.exchange {
            let route = try CharacterLabExchange.audit(session.labs[1].model, attention: session.attention)
            for (key, value) in route { measures[key] = value }
        }
        let device = session.hero.renderer.device
        let portrait = scenario == .portrait || options.listener
        let w = portrait ? 640 : 1920, h = portrait ? 896 : 1080
        func target(_ format: MTLPixelFormat) throws -> any MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
            d.storageMode = .private
            d.usage = .renderTarget
            guard let image = device.makeTexture(descriptor: d) else { throw Failure.invalidCapture }
            return image
        }
        let pass = MTLRenderPassDescriptor()
        let color = try target(.bgra8Unorm_srgb)
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].storeAction = .store
        pass.depthAttachment.texture = try target(.depth32Float)
        pass.depthAttachment.clearDepth = 1
        let size = w * h * 4
        guard let readback = device.makeBuffer(length: size, options: .storageModeShared)
        else { throw Failure.invalidCapture }
        var reference = Data(), hashes = [String:String]()
        var finalTiers = [String:Int](), finalDraws = 0
        var gpu = [Double](), cpu = [Double](), wall = [Double]()
        let yaw: Float = switch scenario {
        case .movement: -1.04
        case .interaction: 0.94
        case .conversation, .population: 0
        default: 0.16
        }
        let keyframes = options.listener ? [0, 8, 12, 15, 18, 21, 25, 35, 40, 49, 68, 77, 83] : scenario.frames
        let frames = options.allFrames ? Array(0..<(options.exchange ? 720 : 96)) : keyframes
        let captures: Set<Int> = scenario == .sustained ? [0,19,42,68] : Set(frames)
        let duration = frames.count * options.cycles
        let start = ProcessInfo.processInfo.systemUptime
        let thermal = ProcessInfo.processInfo.thermalState.rawValue
        for index in 0...duration {
            try autoreleasepool {
                let tick = frames[index % frames.count]
                let capture = index == duration || (index < frames.count && captures.contains(tick))
                let before = ProcessInfo.processInfo.systemUptime
                try session.draw(tick: tick, yaw: yaw, light: options.light, portrait: portrait, pass: pass) { frame in
                    if capture {
                        try frame.withBlitCommandEncoder {
                            $0.copy(from: color, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                                    sourceSize: MTLSize(width: w, height: h, depth: 1), to: readback,
                                    destinationOffset: 0, destinationBytesPerRow: w*4, destinationBytesPerImage: size)
                        }
                    }
                }
                if index < duration {
                    finalTiers = session.tiers
                    finalDraws = session.lastDraws
                    wall.append((ProcessInfo.processInfo.systemUptime - before) * 1000)
                    cpu.append(session.lastCPU)
                    if let ms = session.lastGPU { gpu.append(ms) }
                }
                guard capture else { return }
                let pixels = Data(bytes: readback.contents(), count: size)
                if index == duration {
                    guard pixels == reference else { throw Failure.invalidCapture }
                    return
                }
                if tick == 0 { reference = pixels }
                hashes[String(tick)] = hex(SHA256.hash(data: pixels))
                let view = options.exchange ? "-exchange" : options.listener ? "-listener" : ""
                let name = "\(model.name)\(view)-\(scenario.rawValue)-\(session.count)-\(options.light.rawValue)-\(tick)"
                try writeWeatherCaptures([(name,pixels)], width: w, height: h)
            }
        }
        guard Set(hashes.values).count >= 2 else { throw Failure.invalidCapture }
        func distribution(_ samples: [Double]) -> [String:Double] {
            let values = samples.sorted()
            guard values.count == duration else { return [:] }
            func p(_ fraction: Double) -> Double { values[Int(ceil(Double(values.count)*fraction))-1] }
            return ["p50":p(0.5), "p95":p(0.95), "p99":p(0.99), "maximum":p(1)]
        }
        let ids = session.labs.map { hex($0.pack.sha256) }
        var report: [String: Any] = [
            "schemaVersion": 1, "scenario": scenario.rawValue, "light": options.light.rawValue,
            "assetSHA256": ids[0], "castSHA256": ids, "presentedFrames": 0,
            "replayMode": options.save.label, "scope": "offscreenDiagnostic", "device": device.name, "width": w, "height": h,
            "listenerView": options.listener, "actors": session.count, "frameCount": duration, "resetExact": true, "samples": session.hero.samples,
            "samplingTargetBytes": session.hero.scratchBytes,
            "lastFrameDraws": finalDraws, "lastFrameTiers": finalTiers,
            "gpuSamples": gpu.count, "gpuMS": distribution(gpu), "poseCPUMS": distribution(cpu),
            "serialFrameMS": distribution(wall), "metrics": measures, "pixelsSHA256": hashes,
            "thermalStateStart": thermal, "thermalStateEnd": ProcessInfo.processInfo.thermalState.rawValue,
            "elapsedSeconds": ProcessInfo.processInfo.systemUptime - start
        ]
        if options.exchange {
            report["exchange"] = true
            report["routeActorIndex"] = 1
            report["routeAssetSHA256"] = ids[1]
        }
        return report
    }

    private static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}
