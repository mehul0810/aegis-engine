import AppKit
import AegisAssets
import AegisCore
import AegisMetal
import Metal
import AegisPlatform
import Darwin
import Foundation

private struct AdaptiveReport: Encodable {
    let schemaVersion = 1
    let hardware: NativeHardwareReport
    let limits: NativeCadenceLimits
    let initialRequestedFPS: Int
    let apiAvailability: [String: TechniqueCatalog.Fact]
    let deviceSupport: [String: TechniqueCatalog.Fact]
}

private struct RigPackInspection: Encodable {
    let bodyKilograms: Double?
    let joints: Int
    let vertices: Int
    let keyframes: Int
    let durationSeconds: Double
    let endpointsDiffer: Bool
}

enum DemoArgumentsError: Error {
    case usage
}

do {
    if CommandLine.arguments.dropFirst().elementsEqual(["--adaptive-report"]) {
        let device = MTLCreateSystemDefaultDevice()
        let report = NativeHardwareReport(device: device)
        let limits = report.cadenceLimits(device: device)
        let facts = report.techniqueEnvironment(engineRevision: "unqualified", workloadID: "interactive-lab")
        let result = AdaptiveReport(hardware: report, limits: limits,
                                    initialRequestedFPS: min(60, limits.maximumRequestedFPS),
                                    apiAvailability: facts.apiAvailability, deviceSupport: facts.deviceSupport)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        print(String(decoding: try encoder.encode(result), as: UTF8.self))
        exit(EXIT_SUCCESS)
    }
    if CommandLine.arguments.dropFirst().elementsEqual(["--hardware-report"]) {
        let report = NativeHardwareReport()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        print(String(decoding: try encoder.encode(report), as: UTF8.self))
        exit(EXIT_SUCCESS)
    }
    if CommandLine.arguments.dropFirst().elementsEqual(["--metal4-diagnostic"]) {
        let report = NativeMetal4Diagnostic.run()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        print(String(decoding: try encoder.encode(report), as: UTF8.self))
        exit(report.status == .passed ? EXIT_SUCCESS : EXIT_FAILURE)
    }
    var routeArguments = Array(CommandLine.arguments.dropFirst())
    let labRoutes = ["--character-lab", "--character-lab-controls", "--character-lab-design-check"]
    let filterLashes = routeArguments.count > 2 && labRoutes.contains(routeArguments[0])
        && routeArguments[2] == "--lash-coverage"
    if filterLashes { routeArguments.remove(at: 2) }
    if routeArguments.first == "--metal4-diagnostic" {
        let graph = ["--metal4-diagnostic", "--scene-graph"]
        let pixels = graph + ["--include-pixels"]
        let mismatch = pixels + ["--inject-mismatch"]
        guard routeArguments == graph || routeArguments == pixels || routeArguments == mismatch else {
            throw DemoArgumentsError.usage
        }
        let report = Metal4SceneDiagnostic.run(includePixels: routeArguments != graph,
                                               injectMismatch: routeArguments == mismatch)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        FileHandle.standardOutput.write(try encoder.encode(report))
        FileHandle.standardOutput.write(Data([10]))
        exit(report.status == .passed ? EXIT_SUCCESS : EXIT_FAILURE)
    }
    func validPath(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("--") && path.utf8.count <= 4096
    }
    if routeArguments.first == "--character-lab-design-check" {
        let number = CharacterCast.number
        guard routeArguments.count >= 2, validPath(routeArguments[1]) else { throw DemoArgumentsError.usage }
        let mode: CharacterCreator.DesignCheck
        switch routeArguments.count {
        case 2:
            mode = .editor
        case 4 where routeArguments[2] == "--project" && validPath(routeArguments[3]):
            mode = .project(URL(fileURLWithPath: routeArguments[3]))
        case 5 where routeArguments[2] == "--generate":
            // A saved project reopens its pack by the canonical .acl name.
            guard URL(fileURLWithPath: routeArguments[1]).pathExtension == "acl",
                  let seed = number(routeArguments[3]), let actor = number(routeArguments[4]), actor > 0,
                  let path = ProcessInfo.processInfo.environment["AEGIS_WEATHER_EVIDENCE_DIR"],
                  validPath(path) else { throw DemoArgumentsError.usage }
            mode = .generate(seed: seed, actorID: actor)
        case 6, 8, 10, 12, 14, 16, 18, 20, 22:
            let people = routeArguments[2] == "--people"
            guard people || routeArguments[2] == "--cast", URL(fileURLWithPath: routeArguments[1]).pathExtension == "acl",
                  let seed = number(routeArguments[3]), let first = number(routeArguments[4]), first > 0,
                  let count = number(routeArguments[5]), (1...32).contains(count),
                  first <= UInt64.max - (count - 1),
                  let path = ProcessInfo.processInfo.environment["AEGIS_WEATHER_EVIDENCE_DIR"],
                  validPath(path) else { throw DemoArgumentsError.usage }
            var project: URL?
            var locked = Set<CharacterDesign.Trait>()
            var options = [String: String]()
            for i in stride(from: 6, to: routeArguments.count, by: 2) {
                let value = routeArguments[i+1]
                guard validPath(value) else { throw DemoArgumentsError.usage }
                switch routeArguments[i] {
                case "--from" where project == nil: project = URL(fileURLWithPath: value)
                case "--keep" where locked.isEmpty:
                    let keys = value.split(separator: ",", omittingEmptySubsequences: false)
                    guard keys.count <= CharacterDesign.Trait.allCases.count else { throw DemoArgumentsError.usage }
                    for key in keys {
                        guard let trait = CharacterDesign.Trait.allCases.first(where: { $0.key == key }),
                              locked.insert(trait).inserted else { throw DemoArgumentsError.usage }
                    }
                case let key where people && ["--ages", "--region", "--family", "--exposure", "--palette", "--length"].contains(key):
                    guard options.updateValue(value, forKey: key) == nil else { throw DemoArgumentsError.usage }
                default: throw DemoArgumentsError.usage
                }
            }
            mode = .cast(seed: seed, first: first, count: Int(count), locked: locked, project: project,
                         population: people ? try CharacterPopulation.parse(options) : nil)
        default: throw DemoArgumentsError.usage
        }
        try CharacterCreator.verify(url: URL(fileURLWithPath: routeArguments[1]), mode: mode,
                                    lashCoverage: filterLashes)
        exit(EXIT_SUCCESS)
    }
    if routeArguments.first == "--character-lab" || routeArguments.first == "--character-lab-controls" {
        guard routeArguments.count >= 2, validPath(routeArguments[1]) else { throw DemoArgumentsError.usage }
        let url = URL(fileURLWithPath: routeArguments[1])
        let project: CharacterDesign.Project?
        switch routeArguments.count {
        case 2: project = nil
        case 4 where routeArguments[2] == "--project" && validPath(routeArguments[3]):
            project = try CharacterDesign.Project.read(URL(fileURLWithPath: routeArguments[3]))
        default: throw DemoArgumentsError.usage
        }
        if routeArguments.first == "--character-lab-controls" {
            print(try CharacterLabWindow.verifyControls(url: url, lashCoverage: filterLashes, project: project))
        } else {
            try CharacterLabWindow.run(url: url, lashCoverage: filterLashes, project: project)
        }
        exit(EXIT_SUCCESS)
    }
    if routeArguments.first == "--character-lab-check" {
        guard routeArguments.count >= 2, !routeArguments[1].hasPrefix("--"),
              routeArguments[1].utf8.count <= 4096 else { throw DemoArgumentsError.usage }
        if routeArguments.dropFirst(2).first == "--uhd" {
            try CharacterLabUHD.run(routeArguments)
            exit(EXIT_SUCCESS)
        }
        if routeArguments.dropFirst(2).first == "--scenario" {
            try CharacterLabCheck.run(routeArguments)
            exit(EXIT_SUCCESS)
        }
        let flags = routeArguments.dropFirst(2)
        let details = CharacterLab.Detail.allCases.filter { flags.contains("--" + $0.rawValue) }
        let framing = flags.filter { ["--hand", "--portrait"].contains($0) }
        let allowed = ["--portrait", "--sequence", "--profile", "--hand", "--grazing", "--large", "--gaussian-resolve", "--lash-coverage"]
            + CharacterLab.Detail.allCases.map { "--" + $0.rawValue }
        guard Set(flags).isSubset(of: allowed), framing.count + details.count <= 1,
              !flags.contains("--sequence") || isatty(STDOUT_FILENO) == 0,
              Set(flags).count == flags.count else { throw DemoArgumentsError.usage }
        let lab = try CharacterLab(url: URL(fileURLWithPath: routeArguments[1]),
                                   lashCoverage: flags.contains("--lash-coverage"))
        try lab.check(portrait: flags.contains("--portrait"), sequence: flags.contains("--sequence"),
                      yaw: flags.contains("--profile") ? -0.95 : 0.16,
                      hand: flags.contains("--hand"), grazing: flags.contains("--grazing"), large: flags.contains("--large"),
                      detail: details.first, filter: flags.contains("--gaussian-resolve") ? .gaussian : .box)
        exit(EXIT_SUCCESS)
    }
    if routeArguments.first == "--rig-reaction-checkpoint" {
        try RigReactionCheckpoint.run(Array(routeArguments.dropFirst()))
        exit(EXIT_SUCCESS)
    }
    if let command = routeArguments.first, ["--replay-record", "--replay-check"].contains(command) {
        exit(await ReplaySessionCLI.run(routeArguments))
    }
    if routeArguments.first == "--living-world-check" {
        try await LivingWorldCheck.run(Array(routeArguments.dropFirst()))
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--replay-input-check"] {
        print(try ReplayInputCLI.run())
        exit(EXIT_SUCCESS)
    }
    if routeArguments.first == "--room-route-check", routeArguments.count == 2 ||
        (routeArguments.count == 3 && routeArguments.last == "--offscreen") {
        let pack = URL(fileURLWithPath: routeArguments[1])
        if routeArguments.count == 2 { try ContinuityRoute.run(room: pack) }
        else { try await ContinuityRoute.sessions(visible: false, room: pack) }
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--residential-temporal-check"] || routeArguments == ["--residential-temporal-check", "--paired"] {
        try HomeScene().verifyTemporal(paired: routeArguments.count == 2)
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--residential-front-frames"] {
        try await HomeScene().verify(uhd: true, frontMovie: true)
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--residential-light-reference"] {
        try HomeScene().verifyLocalLightReference()
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--residential-check"] || routeArguments == ["--residential-check", "--4k"] {
        try await HomeScene().verify(uhd: routeArguments.count == 2)
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--residential-v2-check"] ||
        routeArguments == ["--residential-v2-check", "--4k"] ||
        routeArguments == ["--residential-v2-check", "--mfx"] {
        try await HomeScene().verifyProductionV2(
            uhd: routeArguments.contains("--4k"),
            mfx: routeArguments.contains("--mfx"))
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--residential-check", "--local-light-shadows"] ||
        routeArguments == ["--residential-check", "--local-light-shadows", "--4k"] {
        try await HomeScene().verify(uhd: routeArguments.count == 3, measureLocalShadows: true)
        exit(EXIT_SUCCESS)
    }
    if routeArguments.first == "--residential-lab" {
        try HomeScene.run(Array(routeArguments.dropFirst()))
        exit(EXIT_SUCCESS)
    }
    if routeArguments.count == 4,
       routeArguments.prefix(2).elementsEqual(["--snapshot-weather-check", "--specular"]) {
        try await StorefrontSpecularCheck.run(path: routeArguments[2], digest: routeArguments[3])
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--snapshot-weather-check", "--fine-edges"] {
        try verifyStorefrontEdges()
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--snapshot-weather-check"] {
        try verifyWeatherMetal()
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--snapshot-interaction-lab", "--pressure-live-check"] {
        try SnapshotInteractionLab.verifyLivePressureSetup()
        exit(EXIT_SUCCESS)
    }
    let displayRoute = ["--snapshot-interaction-lab", "--drive", "--doors", "--adaptive-resolution", "--4k"]
    if routeArguments == displayRoute + ["--pressure-live"] {
        guard let device = MTLCreateSystemDefaultDevice() else { throw RenderError.badCommand("Metal unavailable") }
        let display = try NativeReconstructedDisplay(device: device)
        try SnapshotInteractionLab.run(drive: true, doors: true, adaptiveResolution: true,
                                       display: display, device: device, livePressure: true)
        exit(EXIT_SUCCESS)
    }
    if routeArguments == displayRoute || routeArguments == displayRoute + ["--preflight"] {
        guard let device = MTLCreateSystemDefaultDevice() else { throw RenderError.badCommand("Metal unavailable") }
        if routeArguments.last == "--preflight" {
            let preflight = NativeReconstructedDisplay.modePreflight(screen: NSScreen.main)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            print(String(decoding: try encoder.encode(preflight), as: UTF8.self))
            guard preflight.currentModeAccepted else {
                if preflight.displayID == nil {
                    print("The main display could not be queried. No capture window was created.")
                } else if preflight.currentModeMatchesTarget {
                    print("The active 3840x2160 mode does not meet exact backing geometry or advertised cadence requirements. No capture window was created.")
                } else if !preflight.modeEnumerationSucceeded {
                    print("Could not enumerate display modes and the active mode is ineligible. No capture window was created.")
                } else if preflight.modeListTruncated && preflight.available4K60Modes.isEmpty {
                    print("The bounded display-mode inventory is incomplete and found no eligible mode. Availability is unknown; no capture window was created.")
                } else if preflight.available4K60Modes.isEmpty {
                    print("No eligible 3840x2160 60 Hz display mode was found. No capture window was created.")
                } else {
                    print("An eligible 3840x2160 60 Hz mode is available but inactive. Activate it manually; no capture window was created.")
                }
                exit(EXIT_FAILURE)
            }
            let display = try NativeReconstructedDisplay(device: device)
            let size = try display.checkHiddenView(device: device)
            print("Hidden view preflight only, no presentation. Display \(display.displayID), " +
                  "\(display.refreshHz) Hz, scale \(display.scale), MetalFX spatial supported, " +
                  "drawable size \(Int(size.width))x\(Int(size.height))")
        } else {
            let display = try NativeReconstructedDisplay(device: device)
            try SnapshotInteractionLab.run(drive: true, doors: true, adaptiveResolution: true,
                                           display: display, device: device)
        }
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--snapshot-interaction-lab"] || routeArguments == ["--snapshot-interaction-lab", "--drive"] ||
        routeArguments == ["--snapshot-interaction-lab", "--drive", "--doors"] ||
        routeArguments == ["--snapshot-interaction-lab", "--drive", "--doors", "--adaptive-resolution"] {
        try SnapshotInteractionLab.run(drive: routeArguments.count >= 2, doors: routeArguments.contains("--doors"),
                                       adaptiveResolution: routeArguments.last == "--adaptive-resolution")
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--snapshot-interaction-metal-check", "--adaptive-resolution", "--4k-offscreen", "--pressure-device"] {
        try verifyInteractionResolution4K(pressureDevice: true)
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--snapshot-interaction-metal-check", "--adaptive-resolution", "--4k-offscreen", "--pressure-monitor"] {
        try verifyInteractionResolution4K(pressureMonitor: true)
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--snapshot-interaction-metal-check", "--adaptive-resolution", "--4k-offscreen", "--pressure-gate"] {
        try verifyInteractionResolution4K(pressureGate: true)
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--snapshot-interaction-metal-check", "--adaptive-resolution", "--4k-offscreen", "--pressure"] {
        try verifyInteractionResolution4K(tier: .quality, pressure: true)
        try verifyInteractionResolution4K(tier: .balanced, pressure: true)
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--snapshot-interaction-metal-check", "--adaptive-resolution", "--4k-offscreen", "--tiers"] {
        try verifyInteractionResolution4K(tier: .quality)
        try verifyInteractionResolution4K(tier: .balanced)
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--snapshot-interaction-metal-check", "--adaptive-resolution", "--4k-offscreen"] ||
        routeArguments == ["--snapshot-interaction-metal-check", "--adaptive-resolution", "--4k-offscreen", "--overlap"] {
        try verifyInteractionResolution4K(overlap: routeArguments.last == "--overlap")
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--snapshot-interaction-metal-check", "--adaptive-resolution"] {
        try verifyInteractionResolution()
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--snapshot-interaction-metal-check"] ||
        routeArguments == ["--snapshot-interaction-metal-check", "--capture"] ||
        routeArguments == ["--snapshot-interaction-metal-check", "--capture-cabin"] ||
        routeArguments == ["--snapshot-interaction-metal-check", "--capture-grip"] ||
        routeArguments == ["--snapshot-interaction-metal-check", "--capture-door"] {
        try verifyInteractionMetal(capture: routeArguments.last == "--capture", captureCabin: routeArguments.last == "--capture-cabin",
                                   captureGrip: routeArguments.last == "--capture-grip", captureDoor: routeArguments.last == "--capture-door")
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--snapshot-interaction-check", "--worker-costs"] ||
        routeArguments == ["--snapshot-interaction-check", "--worker-costs", "--paired"] {
        try await InteractionSimulation.verifyWorkerCosts(paired: routeArguments.last == "--paired")
        exit(EXIT_SUCCESS)
    }
    if routeArguments.first == "--snapshot-interaction-check", routeArguments.count == 3 {
        guard ["--record-vehicle", "--restore-vehicle"].contains(routeArguments[1]),
              !routeArguments[2].isEmpty, !routeArguments[2].hasPrefix("-") else { throw DemoArgumentsError.usage }
        let url = URL(fileURLWithPath: routeArguments[2], isDirectory: true)
        let slot: InteractionSimulation.VehicleSlot = routeArguments[1] == "--record-vehicle" ? .record(url) : .restore(url)
        try await InteractionSimulation.verifyOptionalWork(vehicleSlot: slot)
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--snapshot-interaction-check"] {
        try SnapshotInteractionLab.verify()
        try InteractionSimulation.verify()
        try await InteractionSimulation.verifyStreamedCollision()
        try await InteractionSimulation.verifyOptionalWork()
        print("Snapshot interaction check passed.")
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--reference-walk-check"] {
        print(String(decoding: try referenceWalkCheck(), as: UTF8.self))
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--temporal-residency-report"] {
        print(String(decoding: try await runTemporalResidencyReport(), as: UTF8.self))
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--temporal-lab-report"] {
        print(String(decoding: try runNativeTemporalReport(), as: UTF8.self))
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--temporal-lab-check"] {
        print(String(decoding: try TemporalLab.verify(), as: UTF8.self))
        exit(EXIT_SUCCESS)
    }
    if routeArguments.first == "--temporal-lab" {
        let options = try TemporalLab.WindowOptions(routeArguments.dropFirst())
        let scene = try TemporalLab.scene(temporal: !options.currentOnly)
        let material = try TemporalLab.material()
        let mode = options.currentOnly ? "Current HDR" : "Temporal HDR"
        let title = "AEGIS · \(mode) · A/D move, R reset"
        if options.smoke {
            let count = try NativeStreetApp.probeWindow(layout: TemporalLab.layout, title: title,
                                                        intervalsURL: options.intervalsURL, frameRate: options.frameRate,
                                                        frontageMaterial: material, colorPath: .linearHDRToSDR,
                                                        explicitScene: scene)
            print("\(mode) lab presented \(count) Metal drawables.")
        } else {
            if let failure = NativeStreetApp.runReportingStartupFailure(
                layout: TemporalLab.layout, title: title, intervalsURL: options.intervalsURL,
                frameRate: options.frameRate, frontageMaterial: material,
                colorPath: .linearHDRToSDR, explicitScene: scene
            ) {
                presentNativeHostStartupFailure(failure)
                exit(EXIT_FAILURE)
            }
        }
        exit(EXIT_SUCCESS)
    }
    if routeArguments.first == "--sector-checkpoint" {
        guard routeArguments.count == 3 else { throw RenderError.badCommand("Expected action and a private slot directory") }
        do {
            let result = try await SectorRoute.checkpointCommand(routeArguments[1], directory: URL(fileURLWithPath: routeArguments[2]))
            print(String(decoding: result, as: UTF8.self))
            exit(EXIT_SUCCESS)
        } catch let limit as CheckpointStore.WriteLimit {
            let reason = limit == .outOfSpace ? "storage capacity exhausted" : "file size limit reached"
            FileHandle.standardError.write(Data("Checkpoint not saved: \(reason).\n".utf8))
        } catch {
            FileHandle.standardError.write(Data("Checkpoint operation failed. Check the action, directory and save data.\n".utf8))
        }
        exit(EXIT_FAILURE)
    }
    if routeArguments == ["--exposure-transition-check"] {
        print(String(decoding: try runExposureRouteCheck(), as: UTF8.self))
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--streamed-sector-route-check"] {
        print(String(decoding: try await SectorRoute.verifyStreamed(), as: UTF8.self))
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--streamed-sector-replay-preflight"] {
        let fps = SectorRouteReplayTrace.framesPerSecond
        let target = NativeFrameDiagnosticCaptureSession.Target(targetFPS: fps, outputMode: .native,
            internalWidth: 1920, internalHeight: 1080, outputWidth: 1920, outputHeight: 1080)
        let id = try NativeStreetApp.preflightReplayWindow(target: target, frameRate: .sixty)
        let report = ["displayID": Int(id), "outputWidth": target.outputWidth, "outputHeight": target.outputHeight,
                      "targetFPS": fps, "presentedFrames": 0]
        print(String(decoding: try JSONEncoder().encode(report), as: UTF8.self))
        exit(EXIT_SUCCESS)
    }
    if routeArguments.first == "--streamed-sector-replay-capture" {
        guard routeArguments.count == 5,
              routeArguments[1].wholeMatch(of: /[0-9a-f]{40}/) != nil,
              (1...256).contains(routeArguments[2].utf8.count), !routeArguments[2].hasPrefix("-"),
              !routeArguments[2].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !routeArguments[3].isEmpty, !routeArguments[3].hasPrefix("-"),
              ["--prepare", "--attended"].contains(routeArguments[4]) else { throw DemoArgumentsError.usage }
        try SectorRoute.runNativeReplay(revision: routeArguments[1], toolchain: routeArguments[2],
            directory: URL(fileURLWithPath: routeArguments[3], isDirectory: true), attended: routeArguments[4] == "--attended")
        exit(EXIT_SUCCESS)
    }
    if routeArguments.first == "--streamed-sector-replay-check" {
        let sample = routeArguments.count == 5 && routeArguments[3] == "--sample"
            && !routeArguments[4].isEmpty && !routeArguments[4].hasPrefix("-")
        guard routeArguments.count == 3 || (routeArguments.count == 4 && routeArguments[3] == "--paced") || sample,
              routeArguments[1].wholeMatch(of: /[0-9a-f]{40}/) != nil,
              (1...256).contains(routeArguments[2].utf8.count),
              !routeArguments[2].hasPrefix("-") else { throw DemoArgumentsError.usage }
        let check = try await SectorRoute.checkReplay(revision: routeArguments[1], toolchain: routeArguments[2],
                                                      paced: routeArguments.count == 4,
                                                      sampleDirectory: sample ? URL(fileURLWithPath: routeArguments[4]) : nil)
        try FileHandle.standardOutput.write(contentsOf: check)
        exit(EXIT_SUCCESS)
    }
    if routeArguments.first == "--streamed-sector-replay-trace" {
        guard routeArguments.count == 1
                || (routeArguments.count == 3 && routeArguments[1] == "--expect-sha256")
        else { throw DemoArgumentsError.usage }
        let trace = try SectorRouteReplayTrace()
        if routeArguments.count == 3 {
            try trace.validate(expectedSHA256: routeArguments[2])
        }
        try FileHandle.standardOutput.write(contentsOf: trace.routeJSON)
        exit(EXIT_SUCCESS)
    }
    if routeArguments.first == "--streamed-sector-route-report" {
        let goalPack: URL?
        var twoCellStorefront = false
        let feedback: SectorFeedback.Mode? = routeArguments.count == 2
            ? SectorFeedback.Mode(rawValue: routeArguments[1]) : nil
        if routeArguments.count == 1 || feedback != nil {
            goalPack = nil
        } else if routeArguments.count == 3, routeArguments[1] == "--goal-pack", !routeArguments[2].hasPrefix("-") {
            goalPack = URL(fileURLWithPath: routeArguments[2])
        } else if routeArguments.count == 3, routeArguments[1] == "--two-cell-storefront", !routeArguments[2].hasPrefix("-") {
            goalPack = URL(fileURLWithPath: routeArguments[2])
            twoCellStorefront = true
        } else {
            throw DemoArgumentsError.usage
        }
        print(String(decoding: try await SectorRoute.verifyStreamed(measure: true, mappedGoalPack: goalPack,
                                                                    twoCellStorefront: twoCellStorefront, feedback: feedback), as: UTF8.self))
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--async-sector-route-check"] {
        print(String(decoding: try await SectorRoute.verifyAsync(), as: UTF8.self))
        exit(EXIT_SUCCESS)
    }
    if routeArguments.count == 3, routeArguments.prefix(2) == ["--snapshot-route-check", "--world-slot"] {
        try await RouteWorldSave.run(routeArguments[2])
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--snapshot-route-check", "--autosave-slot"] {
        try await ContinuityRoute.compareAutosave(preview: false)
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--snapshot-route-check", "--autosave-slot", "--preview"] {
        try ContinuityRoute.withApplication(preview: true) {
            try await ContinuityRoute.compareAutosave(preview: true)
        }
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--snapshot-route-check", "--record-slot"] ||
        routeArguments == ["--snapshot-route-check", "--restore-slot"] {
        let mode = try RouteCheckpoint.Mode.open(record: routeArguments.last == "--record-slot")
        try await ContinuityRoute.sessions(visible: false, checkpoint: mode)
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--snapshot-route-check", "--4k-offscreen"] {
        try await Route4KCheck.run()
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--snapshot-route-check", "--capture"] {
        try await ContinuityRoute.sessions(visible: false, export: true)
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--snapshot-route-check", "--offscreen", "--system-pressure"] {
        try await ContinuityRoute.sessions(visible: false, observeSystemPressure: true)
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--snapshot-route-check", "--offscreen"] {
        if ProcessInfo.processInfo.environment["AEGIS_ROUTE_SOAK"] == "1" {
            try await RouteSoak.run()
        } else {
            try await ContinuityRoute.sessions(visible: false)
        }
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--snapshot-route-check"] || routeArguments == ["--snapshot-route-check", "--preview"] {
        try ContinuityRoute.run(preview: routeArguments.last == "--preview")
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--sector-route-check"] {
        let route = try SectorRoute()
        print(String(decoding: try route.verify(), as: UTF8.self))
        exit(EXIT_SUCCESS)
    }
    if let mode = routeArguments.first, ["--sector-route", "--async-sector-route", "--streamed-sector-route"].contains(mode),
       routeArguments == [mode] || routeArguments == [mode, "--window-smoke"] ||
       routeArguments == ["--streamed-sector-route", "--prefetch"] ||
       routeArguments == ["--streamed-sector-route", "--window-smoke", "--prefetch"] {
        let streamed = mode == "--streamed-sector-route"
        let asynchronous = streamed || mode == "--async-sector-route"
        let route = try asynchronous ? SectorRoute.asyncRoute(streamedGeometry: streamed) : SectorRoute()
        let windowSmoke = routeArguments.contains("--window-smoke")
        let prefetch = routeArguments.last == "--prefetch"
        let replayProbe = streamed && windowSmoke
        let scene = if replayProbe {
            try route.streamedWindowProbeScene(adaptivePrefetch: prefetch)
        } else {
            try route.scene(adaptivePrefetch: prefetch)
        }
        let label = streamed ? "Streamed sector route" : (asynchronous ? "Async sector route" : "Sector route")
        let title = "AEGIS · " + label
        if windowSmoke {
            let count = try NativeStreetApp.probeWindow(layout: SectorRoute.layout, title: title, explicitScene: scene)
            if prefetch { try await route.reportProbeAdmission() }
            let replay = replayProbe ? " with distinct replay step identities" : ""
            print("\(label) presented \(count) Metal drawables\(replay).")
        } else {
            if let failure = NativeStreetApp.runReportingStartupFailure(
                layout: SectorRoute.layout, title: title, cadence: .adaptive(maximum: .oneTwenty), explicitScene: scene
            ) {
                presentNativeHostStartupFailure(failure)
                exit(EXIT_FAILURE)
            }
        }
        exit(EXIT_SUCCESS)
    }
    if routeArguments.first == "--rig-pack-check" {
        guard routeArguments.count == 2, !routeArguments[1].isEmpty,
              !routeArguments[1].hasPrefix("--"), routeArguments[1].utf8.count <= 4096
        else { throw DemoArgumentsError.usage }
        let asset = try SkinnedMeshPack.read(from: URL(fileURLWithPath: routeArguments[1]))
        guard let first = asset.clip.sample(at: 0), let last = asset.clip.sample(at: asset.clip.durationSeconds),
              asset.binding.palette(for: first) != nil, asset.binding.palette(for: last) != nil
        else { throw RenderError.badCommand("Could not evaluate the rig pack's endpoint poses") }
        let report = RigPackInspection(bodyKilograms: asset.body?.kilograms, joints: asset.binding.skeleton.joints.count,
                                       vertices: asset.binding.mesh.vertices.count,
                                       keyframes: asset.clip.keyframeCount,
                                       durationSeconds: asset.clip.durationSeconds,
                                       endpointsDiffer: first.locals != last.locals)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        print(String(decoding: try encoder.encode(report), as: UTF8.self))
        exit(EXIT_SUCCESS)
    }
    let wardrobe = ["--rig-clip-check", "--surfaces", "--wardrobe"]
    if routeArguments == wardrobe || routeArguments == wardrobe + ["--tailored"] {
        let result = try await RigWardrobeCheck.run(tailored: routeArguments.count == 4)
        print(String(decoding: try JSONEncoder().encode(result), as: UTF8.self))
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--rig-clip-check", "--surfaces"] {
        try verifyRigSurfaces()
        exit(EXIT_SUCCESS)
    }
    if let mode = routeArguments.first, ["--rig-clip-check", "--rig-lab"].contains(mode),
       routeArguments.dropFirst().first == "--locomotion" {
        let check = mode == "--rig-clip-check"
        let exportLong = routeArguments.dropFirst(2).elementsEqual(["--export-walk","--body","--long-legs"])
        let exportBody = exportLong || routeArguments.dropFirst(2).elementsEqual(["--export-walk","--body"])
        if check && (exportBody || routeArguments.dropFirst(2).elementsEqual(["--export-walk"])) {
            guard isatty(STDOUT_FILENO) == 0 else { throw DemoArgumentsError.usage }
            try FileHandle.standardOutput.write(contentsOf: RigPlayback.exportWalk(includeBody: exportBody, longLegs: exportLong))
            exit(EXIT_SUCCESS)
        }
        var options = routeArguments.dropFirst(2)
        var walkURL: URL?
        if options.first == "--walk-pack" {
            guard let path = options.dropFirst().first, !path.isEmpty, !path.hasPrefix("--"),
                  path.utf8.count <= 4096 else { throw DemoArgumentsError.usage }
            walkURL = URL(fileURLWithPath: path)
            options = options.dropFirst(2)
        }
        var course = RigMotion.Course.legacy
        if options.first == "--course" {
            guard let name = options.dropFirst().first, let selection = RigMotion.Course(rawValue: name),
                  selection != .legacy else { throw DemoArgumentsError.usage }
            course = selection
            options = options.dropFirst(2)
        }
        var gripSize: RigGrip.Size?
        if options.first == "--grip" {
            guard course == .level, let value = options.dropFirst().first, let size = RigGrip.Size(rawValue: value)
            else { throw DemoArgumentsError.usage }
            gripSize = size
            options = options.dropFirst(2)
        }
        var lightingSetup: RigLighting.Setup?
        if options.first == "--lighting" {
            guard let name = options.dropFirst().first, let setup = RigLighting.Setup(rawValue: name)
            else { throw DemoArgumentsError.usage }
            lightingSetup = setup
            options = options.dropFirst(2)
        }
        var photo: RigLab.Photo?
        if options.first == "--photo" {
            let values = options.dropFirst().prefix(4)
            guard check, isatty(STDOUT_FILENO) == 0, values.count == 4,
                  let request = RigLab.Photo(Array(values)) else { throw DemoArgumentsError.usage }
            photo = request
            options = options.dropFirst(5)
        }
        let flags = Set(options)
        let lighting = try lightingSetup.map { try RigLighting($0, humanLight: flags.contains("--human-light")) }
        let frames = flags.contains("--frames")
        let grip = gripSize.map { RigGrip(size: $0, opposed: flags.contains("--opposition")) }
        let snapshotSkin = flags.contains("--snapshot-skin")
        let storefront = flags.contains("--storefront")
        let skinShadow = flags.contains("--skin-shadow")
        guard !skinShadow || storefront, !storefront || snapshotSkin,
              !snapshotSkin || (check && course == .level && photo == nil && lighting == nil && grip == nil
              && flags.contains("--study") && flags.contains("--fixed") != storefront
              && flags.isSubset(of: ["--study", "--fixed", "--storefront", "--volume", "--snapshot-skin", "--skin-shadow"])),
              flags.isDisjoint(with: ["--cup","--opposition"]) || grip != nil,
              !flags.contains("--weight-shift") || course != .legacy,
              !flags.contains("--double-support") || flags.contains("--weight-shift"),
              grip == nil || (flags.contains("--study") && flags.isDisjoint(with:
                ["--performance","--long-legs","--social","--reaction","--portrait","--history","--volume"])),
              photo == nil || flags.isDisjoint(with: ["--slow", "--frames", "--history", "--fixed"]),
              flags.count == options.count, flags.isSubset(of: ["--opposition", "--cup", "--slow", "--curb", "--warm", "--fixed", "--volume", "--long-legs", "--weight-shift", "--double-support", "--reaction", "--study", "--diffusion", "--human-light", "--soft-face", "--angular-face", "--portrait", "--performance", "--phonemes", "--secondary", "--surfaces", "--tailored", "--history", "--snapshot-skin", "--storefront", "--skin-shadow", "--social", "--frames", "--window-smoke"]),
              !flags.contains("--diffusion") || flags.contains("--study"),
              !flags.contains("--human-light") || (lighting != nil && flags.contains("--diffusion") &&
                  flags.isDisjoint(with: ["--snapshot-skin", "--history"])),
              !flags.contains("--social") || (course == .level && flags.contains("--study") &&
                  !flags.contains("--history") && !flags.contains("--portrait") && !flags.contains("--curb")),
              !flags.contains("--history") || (check && flags.contains("--fixed") && flags.contains("--study") && course != .legacy),
              lighting == nil || (flags.contains("--study") && !flags.contains("--warm")),
              flags.isDisjoint(with: ["--soft-face", "--angular-face"]) ||
                (flags.contains("--soft-face") != flags.contains("--angular-face") &&
                 flags.isSuperset(of: ["--tailored", "--human-light"])),
              !flags.contains("--tailored") || flags.contains("--surfaces"),
              !flags.contains("--surfaces") || flags.contains("--secondary"),
              !flags.contains("--secondary") || (flags.contains("--performance") && course != .legacy),
              !flags.contains("--performance") || flags.contains("--study"),
              !flags.contains("--phonemes") || flags.contains("--performance"),
              !flags.contains("--study") || walkURL == nil,
              !flags.contains("--portrait") || (flags.contains("--study") && !flags.contains("--fixed")),
              !flags.contains("--reaction") || course != .legacy,
              !flags.contains("--curb") || course == .legacy || course == .level,
              !check || !flags.contains("--window-smoke"),
              !frames || (check && isatty(STDOUT_FILENO) == 0) else { throw DemoArgumentsError.usage }
        let setupStart = DispatchTime.now().uptimeNanoseconds
        let lab = try RigPlayback(slow: flags.contains("--slow"), curb: flags.contains("--curb") || course == .stairs,
                                  warm: flags.contains("--warm"), fixed: flags.contains("--fixed"), course: course,
                                  volume: flags.contains("--volume"), longLegs: flags.contains("--long-legs"), weightShift: flags.contains("--weight-shift"),
                                  doubleSupport: flags.contains("--double-support"),
                                  reaction: flags.contains("--reaction"), study: flags.contains("--study"),
                                  portrait: flags.contains("--portrait"), performance: flags.contains("--performance"),
                                  phonemes: flags.contains("--phonemes"), secondary: flags.contains("--secondary"),
                                  surfaces: flags.contains("--surfaces"), tailored: flags.contains("--tailored"),
                                  humanLight: flags.contains("--human-light"),
                                  face: flags.contains("--soft-face") ? .soft : flags.contains("--angular-face") ? .angular : nil,
                                  lighting: lighting, social: flags.contains("--social"), diffusion: flags.contains("--diffusion"),
                                  grip: grip, cup: flags.contains("--cup"), imported: try walkURL.map { try SkinnedMeshPack.read(from: $0) })
        if storefront {
            if let report = try RigLab.snapshotTracking(lab, shadow: skinShadow) {
                print(String(decoding: try JSONEncoder().encode(report), as: UTF8.self))
            } else {
                print(#"{"temporal":"unsupported"}"#)
            }
            exit(EXIT_SUCCESS)
        }
        if snapshotSkin {
            let report = try RigLab.snapshotMotion(lab)
            print(String(decoding: try JSONEncoder().encode(report), as: UTF8.self))
            exit(report.temporal == "rejected" ? EXIT_FAILURE : EXIT_SUCCESS)
        }
        if let photo {
            let data = try RigLab.still(lab, photo)
            try FileHandle.standardOutput.write(contentsOf: data)
            exit(EXIT_SUCCESS)
        }
        if check {
            let setupMS = Double(DispatchTime.now().uptimeNanoseconds - setupStart) / 1e6
            var result = try RigLab.replay(lab, frames: frames, history: flags.contains("--history"))
            result.setupMS = setupMS
            let report = try JSONEncoder().encode(result) + Data([10])
            try (frames ? FileHandle.standardError : FileHandle.standardOutput).write(contentsOf: report)
            exit(result.passed ? EXIT_SUCCESS : EXIT_FAILURE)
        }
        let title = "AEGIS · Diagnostic locomotion"
        if flags.contains("--window-smoke") {
            let count = try NativeStreetApp.probeWindow(layout: RigLab.layout, title: title, pointLight: lab.light,
                                                         frameRate: .sixty, diffuseProbe: lab.lighting?.probe, colorPath: lab.colorPath,
                                                         explicitScene: try lab.replayScene())
            print("Locomotion lab presented \(count) distinct pose steps.")
            exit(EXIT_SUCCESS)
        }
        if let failure = NativeStreetApp.runReportingStartupFailure(
            layout: RigLab.layout, title: title, pointLight: lab.light, cadence: .adaptive(maximum: .oneTwenty),
            diffuseProbe: lab.lighting?.probe, colorPath: lab.colorPath, explicitScene: try lab.scene()
        ) {
            presentNativeHostStartupFailure(failure)
            exit(EXIT_FAILURE)
        }
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--rig-clip-check"] {
        try RigMotion.verifyPoseSearch()
        print(String(decoding: try JSONEncoder().encode(RigLab.verifyControls()), as: UTF8.self))
        exit(EXIT_SUCCESS)
    }
    if routeArguments == ["--rig-lab"] || routeArguments == ["--rig-lab", "--window-smoke"] {
        let scene = try RigLab.scene()
        if routeArguments.count == 2 {
            let count = try NativeStreetApp.probeWindow(layout: RigLab.layout, title: "AEGIS · Rig Lab", explicitScene: scene)
            print("Rig lab presented \(count) Metal drawables.")
        } else {
            if let failure = NativeStreetApp.runReportingStartupFailure(
                layout: RigLab.layout, title: "AEGIS · Rig Lab", cadence: .adaptive(maximum: .oneTwenty), explicitScene: scene
            ) {
                presentNativeHostStartupFailure(failure)
                exit(EXIT_FAILURE)
            }
        }
        exit(EXIT_SUCCESS)
    }
    let layout = try StreetPack.bundledLab()
    var arguments = Array(CommandLine.arguments.dropFirst())[...]
    var smoke = false
    var hdrResolve = false
    var neutralExposure: ToneMapPass.Exposure?
    var automaticExposure = false
    var continuity = false
    var materialLab = false
    var mappedMaterialLab = false
    var instancedMaterials = false
    var frontageLab = false
    var shadowLab = false
    var filteredShadows = false
    var followShadowTarget = false
    var shadowCascades = false
    var shadowDepthSlices = false
    var shadowCasterCulling = false
    var environmentLab = false
    var hdrProbeURL: URL?
    var frustumCulling = false
    var filterStreetGrain = false
    var gallery: (String, String)?
    var galleryControls = false
    var snapshotLab = false
    var snapshotWeatherLab = false
    var intervalsURL: URL?
    var frameRate: NativeStreetFrameRate = .sixty
    var hasFrameRate = false
    var explicitAuto = false
    while let argument = arguments.popFirst() {
        switch argument {
        case "--window-smoke" where !smoke:
            smoke = true
        case "--hdr-resolve" where !hdrResolve && neutralExposure == nil && !automaticExposure:
            hdrResolve = true
        case "--pbr-neutral" where !hdrResolve && neutralExposure == nil && !automaticExposure:
            guard let token = arguments.popFirst(), let stops = Float(token),
                  let value = ToneMapPass.Exposure(stops: stops) else { throw DemoArgumentsError.usage }
            neutralExposure = value
        case "--auto-exposure" where !hdrResolve && neutralExposure == nil && !automaticExposure:
            automaticExposure = true
        case "--mesh-gallery" where gallery == nil:
            guard let left = arguments.popFirst(), let right = arguments.popFirst(),
                  [left, right].allSatisfy({ !$0.isEmpty && !$0.hasPrefix("--") && $0.utf8.count <= 4096 }) else {
                throw DemoArgumentsError.usage
            }
            gallery = (left, right)
        case "--gallery-controls" where !galleryControls:
            galleryControls = true
        case "--camera-continuity" where !continuity:
            continuity = true
        case "--material-lab" where !materialLab && !mappedMaterialLab:
            materialLab = true
        case "--mapped-material-lab" where !materialLab && !mappedMaterialLab:
            mappedMaterialLab = true
        case "--instanced-materials" where !instancedMaterials:
            instancedMaterials = true
        case "--frontage-lab" where !frontageLab:
            frontageLab = true
        case "--shadow-lab" where !shadowLab:
            shadowLab = true
        case "--filtered-shadows" where !filteredShadows:
            filteredShadows = true
        case "--follow-shadow-target" where !followShadowTarget:
            followShadowTarget = true
        case "--shadow-cascades" where !shadowCascades:
            shadowCascades = true
        case "--shadow-depth-slices" where !shadowDepthSlices:
            shadowDepthSlices = true
        case "--shadow-caster-culling" where !shadowCasterCulling:
            shadowCasterCulling = true
        case "--diffuse-linear-srgb-hdr" where hdrProbeURL == nil:
            guard let path = arguments.popFirst(), !path.isEmpty, !path.hasPrefix("--"), path.utf8.count <= 4096
            else { throw DemoArgumentsError.usage }
            hdrProbeURL = URL(fileURLWithPath: path)
        case "--environment-lab" where !environmentLab:
            environmentLab = true
        case "--filter-street-grain" where !filterStreetGrain:
            filterStreetGrain = true
        case "--frustum-culling" where !frustumCulling:
            frustumCulling = true
        case "--snapshot-lab" where !snapshotLab && !snapshotWeatherLab:
            snapshotLab = true
        case "--snapshot-weather-lab" where !snapshotLab && !snapshotWeatherLab:
            snapshotWeatherLab = true
        case "--fps" where !hasFrameRate:
            guard let value = arguments.popFirst() else { throw DemoArgumentsError.usage }
            if value == "auto" {
                explicitAuto = true
            } else {
                guard let number = Int(value), let parsed = NativeStreetFrameRate(rawValue: number)
                else { throw DemoArgumentsError.usage }
                frameRate = parsed
            }
            hasFrameRate = true
        case "--record-presentation" where intervalsURL == nil:
            guard let path = arguments.popFirst(), !path.isEmpty, !path.hasPrefix("--") else {
                throw DemoArgumentsError.usage
            }
            intervalsURL = URL(fileURLWithPath: path)
        default:
            throw DemoArgumentsError.usage
        }
    }
    guard !(filteredShadows || followShadowTarget || shadowCascades || shadowDepthSlices || shadowCasterCulling) || shadowLab,
          !shadowDepthSlices || !(shadowCascades || followShadowTarget) else { throw DemoArgumentsError.usage }
    guard !galleryControls || gallery != nil else { throw DemoArgumentsError.usage }
    guard gallery == nil || (!materialLab && !mappedMaterialLab && !continuity) else { throw DemoArgumentsError.usage }
    guard !explicitAuto || (!smoke && intervalsURL == nil) else { throw DemoArgumentsError.usage }
    let cadence: NativeFrameCadence = (hasFrameRate && !explicitAuto) || intervalsURL != nil
        ? .fixed(frameRate) : .adaptive(maximum: .oneTwenty)
    if snapshotLab || snapshotWeatherLab {
        guard !smoke, !hdrResolve, neutralExposure == nil, !automaticExposure,
              gallery == nil, !galleryControls, !continuity, !materialLab, !mappedMaterialLab,
              !instancedMaterials, !frontageLab, !shadowLab, !filteredShadows, !followShadowTarget,
              !shadowCascades, !shadowDepthSlices, !shadowCasterCulling, !environmentLab,
              hdrProbeURL == nil, !frustumCulling, !filterStreetGrain, intervalsURL == nil, !hasFrameRate
        else { throw DemoArgumentsError.usage }
        try SnapshotLabScene.run(weather: snapshotWeatherLab)
        exit(EXIT_SUCCESS)
    }
    let explicitScene: NativeStreetScene?
    if let (left, right) = gallery {
        explicitScene = try makeMeshGallery(left: left, right: right, controls: galleryControls)
    } else {
        explicitScene = nil
    }
    // Original synthetic swatch, not production art. It is decorative and has no collider.
    let decoration: SceneMesh?
    if materialLab || mappedMaterialLab {
        let x = layout.playerStart.x + 2.2, z = layout.playerStart.y - 2
        let normal: SIMD3<Float> = [0, 0, 1]
        let tangent: SIMD4<Float>? = mappedMaterialLab ? [1, 0, 0, 1] : nil
        let vertices = [
            SceneMesh.Vertex(position: [x - 1, 0.3, z], normal: normal, uv: [0, 0], tangent: tangent),
            SceneMesh.Vertex(position: [x + 1, 0.3, z], normal: normal, uv: [1, 0], tangent: tangent),
            SceneMesh.Vertex(position: [x + 1, 3, z], normal: normal, uv: [1, 1], tangent: tangent),
            SceneMesh.Vertex(position: [x - 1, 3, z], normal: normal, uv: [0, 1], tangent: tangent)
        ]
        let materialMap = SceneMesh.LinearTexture(width: 2, height: 2,
            rgba: [0, 64, 255, 255, 0, 200, 255, 255, 0, 100, 40, 255, 0, 230, 40, 255])
        let normalMap = SceneMesh.LinearTexture(width: 2, height: 2,
            rgba: [128, 128, 255, 255, 180, 128, 235, 255,
                   128, 180, 235, 255, 76, 128, 235, 255])
        guard let color = SceneMesh.BaseColor(width: 2, height: 2,
                                              rgba: [160, 90, 45, 255, 110, 140, 160, 255,
                                                     90, 115, 130, 255, 185, 125, 65, 255]),
              let material = SceneMesh.MetallicRoughness(metallic: 0.7, roughness: 0.45),
              let materialMap, let normalMap,
              let swatch = SceneMesh(vertices: vertices, indices: [0, 1, 2, 0, 2, 3], linearColor: [1, 1, 1],
                                     baseColor: color, metallicRoughness: material,
                                     metallicRoughnessMap: mappedMaterialLab ? materialMap : nil,
                                     normalMap: mappedMaterialLab ? normalMap : nil)
        else { throw RenderError.resources }
        decoration = swatch
    } else {
        decoration = nil
    }
    guard hdrProbeURL == nil || !environmentLab else { throw DemoArgumentsError.usage }
    let diffuseProbe = try hdrProbeURL.map { url in
        let image = try RadianceEnvironmentImage.readLinearSRGB(from: url)
        guard let probe = StreetDiffuseEnvironmentProbe(width: image.width, height: image.height, linearRGB: image.linearRGB)
        else { throw RenderError.badCommand("HDR diffuse probe requires finite linear radiance in 0…32") }
        return probe
    }
    let surfaces: StreetInstancedMaterials? = (instancedMaterials || environmentLab || diffuseProbe != nil) ? StreetInstancedMaterials(
        road: SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.9)!,
        structures: SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.75)!,
        vehicleBody: SceneMesh.MetallicRoughness(metallic: 0.65, roughness: 0.35)!) : nil
    // Original bounded engineering tile; it is not production game art.
    let frontage: StreetFrontageMaterial?
    if frontageLab {
        guard let color = SceneMesh.BaseColor(width: 2, height: 2,
                                              rgba: [180, 140, 110, 255, 155, 120, 95, 255,
                                                     165, 128, 100, 255, 190, 150, 120, 255]),
              let data = SceneMesh.LinearTexture(width: 2, height: 2,
                                                 rgba: [0, 180, 0, 255, 0, 220, 0, 255,
                                                        0, 190, 0, 255, 0, 210, 0, 255]),
              let factors = SceneMesh.MetallicRoughness(metallic: 1, roughness: 1),
              let option = StreetFrontageMaterial(buildingIndex: 4, baseColor: color, metallicRoughnessMap: data,
                                                   factors: factors, metersPerTile: 2) else { throw RenderError.resources }
        frontage = option
    } else {
        frontage = nil
    }
    let camera = continuity ? StreetCameraContinuityOptions(
        proxy: CameraVisibilityProxy(lower: [-0.275, 0, -0.17], upper: [0.275, 1.815, 0.17])!,
        anticipation: 6.5, speed: 6) : nil
    let shadow: StreetDirectionalShadow?
    if shadowLab {
        let anchor: StreetDirectionalShadow.Anchor
        if shadowDepthSlices {
            guard let slices = StreetDirectionalShadow.DepthSlices(splitMeters: 12, farMeters: 56) else {
                throw RenderError.resources
            }
            anchor = .cameraDepth(slices)
        } else {
            anchor = followShadowTarget || shadowCascades ? .viewTarget : .fixed
        }
        guard let options = StreetDirectionalShadow(center: [layout.playerStart.x, 2, layout.playerStart.y], radius: 24,
                                                     filtering: filteredShadows ? .filtered : .hard,
                                                     anchor: anchor,
                                                     farRadius: shadowCascades ? 64 : nil, cullStaticCasters: shadowCasterCulling)
        else { throw RenderError.resources }
        shadow = options
    } else {
        shadow = nil
    }
    let environment: StreetEnvironment?
    if environmentLab {
        guard let options = StreetEnvironment(upperRadiance: [0.6, 0.8, 1.2], lowerRadiance: [0.25, 0.18, 0.12])
        else { throw RenderError.resources }
        environment = options
    } else {
        environment = nil
    }
    let report: (@MainActor (StreetCameraStatus) -> Void)?
    if continuity {
        report = { status in print("Camera status: \(status)") }
    } else {
        report = nil
    }
    let colorPath: NativeStreetColorPath
    if automaticExposure {
        guard let settings = ExposureAdaptation() else { throw RenderError.resources }
        colorPath = .meteredPBRNeutral(settings)
    } else if let neutralExposure {
        colorPath = .pbrNeutral(exposure: neutralExposure)
    } else {
        colorPath = hdrResolve ? .linearHDRToSDR : .directSDR
    }
    if smoke {
        let count = try NativeStreetApp.probeWindow(layout: layout, title: "AEGIS · Presentation Check",
                                                    decoration: decoration, intervalsURL: intervalsURL, frameRate: frameRate,
                                                    cameraContinuity: camera, instancedMaterials: surfaces, frontageMaterial: frontage,
                                                    directionalShadow: shadow, environment: environment, diffuseProbe: diffuseProbe,
                                                    staticFrustumCulling: frustumCulling, filterStreetGrain: filterStreetGrain,
                                                    colorPath: colorPath, explicitScene: explicitScene, cameraStatusChanged: report)
        print("Native AppKit window presented \(count) Metal drawables.")
    } else {
        if let failure = NativeStreetApp.runReportingStartupFailure(
            layout: layout, title: "AEGIS Engine Lab", decoration: decoration,
            intervalsURL: intervalsURL, cadence: cadence, cameraContinuity: camera,
            instancedMaterials: surfaces, frontageMaterial: frontage,
            directionalShadow: shadow, environment: environment, diffuseProbe: diffuseProbe,
            staticFrustumCulling: frustumCulling, filterStreetGrain: filterStreetGrain, colorPath: colorPath,
            explicitScene: explicitScene, cameraStatusChanged: report
        ) {
            presentNativeHostStartupFailure(failure)
            throw failure
        }
    }
} catch DemoArgumentsError.usage {
    FileHandle.standardError.write(Data("Usage: aegis-demo --metal4-diagnostic [--scene-graph [--include-pixels [--inject-mismatch]]] | --character-lab FILE [--lash-coverage] [--project JSON] | --character-lab-controls FILE [--lash-coverage] [--project JSON] | --character-lab-design-check FILE [--lash-coverage] [--project JSON | --generate SEED ACTOR_ID | (--cast|--people) SEED FIRST COUNT [--from JSON] [--keep KEYS] [--ages MIN-MAX] [--family ID] [--region NAME] [--exposure N] [--palette N] [--length N]] | --character-lab-check FILE --uhd native|metal4|adaptive [--lash-coverage] [--project JSON] [--view face|body|profile|eye|hairline] [--light NAME] | --character-lab-check FILE --scenario NAME [--light NAME] [--actors N | --cycles N] [--record NEW_DIR | --restore DIR] | --character-lab-check FILE [--portrait | --hand | --eye | --hairline | --fingertips] [--profile] [--grazing] [--large] [--gaussian-resolve] [--lash-coverage] [--sequence] | --rig-reaction-checkpoint [--record NEW_DIR | --interrupt NEW_DIR | --restore DIR] | --living-world-check --population [--connected [--scan] | --scan | --record NEW_DIR | --restore DIR] | --living-world-check --district [--record NEW_DIR | --restore DIR] | --living-world-check [--record NEW_DIR | --record-resolved NEW_DIR | --restore DIR | --record-transfer NEW_DIR | --restore-transfer DIR | --record-protected-transfer NEW_DIR | --restore-protected-transfer DIR | --record-return NEW_DIR | --interrupt-return NEW_DIR | --restore-return DIR] | --replay-record FILE [--offscreen] | --replay-check FILE [--offscreen | --preview] [--change-state | --change-image] | --replay-check FILE --preview --pilot CANDIDATE_SHA256 DIRECTORY | --replay-input-check | --reference-walk-check | --snapshot-route-check [--preview | --offscreen [--system-pressure] | --4k-offscreen | --capture | --record-slot | --restore-slot | --autosave-slot [--preview] | --world-slot autosave|restore|migrate|interrupt] | --residential-v2-check [--4k | --mfx] | --residential-lab [--v2 [--no-mfx] | --local-light-shadows | --record NEW_DIR | --restore DIR] | --residential-check [--local-light-shadows] [--4k] | --residential-front-frames | --residential-light-reference | --residential-temporal-check [--paired] | --snapshot-lab | --snapshot-weather-check [--specular FILE SHA256|--fine-edges] | --snapshot-interaction-lab [--pressure-live-check | --drive [--doors [--adaptive-resolution [--4k [--preflight | --pressure-live]]]]] | --snapshot-interaction-check [--worker-costs [--paired] | --record-vehicle NEW_DIR | --restore-vehicle DIR] | --snapshot-interaction-metal-check [--adaptive-resolution [--4k-offscreen [--overlap | --tiers | --pressure | --pressure-gate | --pressure-monitor | --pressure-device]] | --capture | --capture-cabin | --capture-grip | --capture-door] | --snapshot-weather-lab | --adaptive-report | --hardware-report | --temporal-lab-check | --temporal-lab-report | --temporal-residency-report | --temporal-lab [--current-only] [--window-smoke] [--fps 30|60|120] [--record-presentation OUTPUT_FILE] | --exposure-transition-check | --rig-pack-check FILE | --rig-clip-check --locomotion --course level --study (--fixed | --storefront [--skin-shadow]) --snapshot-skin [--volume] | --rig-clip-check [--surfaces [--wardrobe [--tailored]] | --locomotion --export-walk [--body [--long-legs]] | --locomotion [--walk-pack FILE] [--course level|ramp|stairs] [--grip small|large] [--lighting overcast|interior|rain] [--photo TICK YAW PITCH SCALE] [--fixed] [--volume] [--long-legs] [--weight-shift [--double-support]] [--reaction] [--study [--opposition] [--cup] [--diffusion [--human-light [--soft-face|--angular-face]]] [--portrait] [--performance [--phonemes] [--secondary [--surfaces [--tailored]]]]] [--slow] [--curb] [--warm] [--social] [--history] [--frames]] | --rig-lab [--window-smoke | --locomotion [--walk-pack FILE] [--course level|ramp|stairs] [--grip small|large] [--lighting overcast|interior|rain] [--fixed] [--volume] [--long-legs] [--weight-shift [--double-support]] [--reaction] [--study [--opposition] [--cup] [--diffusion [--human-light [--soft-face|--angular-face]]] [--portrait] [--performance [--phonemes] [--secondary [--surfaces [--tailored]]]]] [--slow] [--curb] [--warm] [--social] [--window-smoke]] | --sector-route-check | --sector-route [--window-smoke] | --async-sector-route-check | --async-sector-route [--window-smoke] | --streamed-sector-route-check | --streamed-sector-route-report [--feedback | --prefetch | --async-prefetch | --goal-pack PACK | --two-cell-storefront PACK] | --streamed-sector-replay-trace [--expect-sha256 SHA256] | --streamed-sector-replay-preflight | --streamed-sector-replay-capture REVISION TOOLCHAIN NEW_DIR (--prepare | --attended) | --streamed-sector-replay-check REVISION TOOLCHAIN [--paced | --sample NEW_DIR] | --streamed-sector-route [--window-smoke] [--prefetch] | aegis-demo [--window-smoke] [--hdr-resolve | --pbr-neutral STOPS | --auto-exposure] [--mesh-gallery LEFT.mesh.json RIGHT.mesh.json [--gallery-controls]] [--material-lab|--mapped-material-lab] [--instanced-materials] [--frontage-lab] [--shadow-lab [--filtered-shadows] [--follow-shadow-target] [--shadow-cascades | --shadow-depth-slices] [--shadow-caster-culling]] [--environment-lab|--diffuse-linear-srgb-hdr INPUT.hdr] [--frustum-culling] [--filter-street-grain] [--camera-continuity] [--fps auto|30|60|120] [--record-presentation OUTPUT_FILE]\n".utf8))
    exit(EXIT_FAILURE)
} catch {
    FileHandle.standardError.write(Data("AEGIS demo failed: \(error)\n".utf8))
    exit(EXIT_FAILURE)
}
