import Metal
import AegisCore
import AegisPlatform
import Foundation
import simd

/// All action names, bindings and menu rules belong to this sample.
@MainActor
final class SnapshotInteractionLab {
    private enum Action: Hashable { case pause, confirm, up, down, pageUp, pageDown, launch, camera, openHands }
    private enum Failure: Error { case replayMismatch }
    private typealias Actions = ActionInput<Action>
    private static let keys: [(code: UInt16, name: String)] = [(49, "Space"), (38, "J"), (14, "E")]
    private static let buttons: [(code: NativeControllerButton, name: String)] = [(.west, "West"), (.north, "North")]

    private enum Route {
        case box(InteractionSimulation)
        case drive(VehicleTrip)
    }
    private let route: Route
    private var cabin = false
    private var needsNeutral = false
    private var actionName: String {
        if case .drive = route { return "Vehicle controls" }
        return "Launch controls"
    }
    private var ticks: UInt64 {
        switch route {
        case .box(let simulation): return simulation.tickCount
        case .drive(let trip): return trip.ticks
        }
    }
    private var actions: Actions
    private var menu = SceneMenuNavigation()
    private var clock = FixedStepClock()
    private var previousTime: Double?
    private var focused = false
    private var key = 0
    private var button = 0
    private var textScale = 1.0
    private var highContrast = false
    private var captions = true
    private var caption = ""
    private var captionEnd: UInt64 = 0
    private var launchPending = false
    private let overlay = NativeSceneOverlay()

    private static func bindings(key: Int, button: Int) throws -> Actions.Bindings {
        var bindings: [Actions.Binding] = [
            .init(.key(8), to: .camera), .init(.key(53), to: .pause), .init(.key(36), to: .confirm),
            .init(.key(126), to: .up), .init(.key(125), to: .down),
            .init(.key(123), to: .pageUp), .init(.key(124), to: .pageDown),
            .init(.key(keys[key].code), to: .launch)
        ]
        bindings.append(.init(.key(5), to: .openHands))
        let pad: [(NativeControllerButton, Action)] = [
            (.rightShoulder, .openHands),
            (.leftShoulder, .camera), (.menu, .pause), (.east, .pause), (.south, .confirm), (.dpadUp, .up), (.dpadDown, .down),
            (.dpadLeft, .pageUp), (.dpadRight, .pageDown), (buttons[button].code, .launch)
        ]
        for slot in 0..<NativeSceneInput.maximumControllers {
            for (code, action) in pad {
                bindings.append(.init(.controllerButton(device: UInt8(slot), code: code.rawValue), to: action))
            }
        }
        return try Actions.Bindings(bindings)
    }

    private init(route: Route) throws {
        self.route = route
        actions = Actions(bindings: try Self.bindings(key: 0, button: 0), focused: false)
        overlay.onActivate = { [weak self] index in
            guard let self, self.focused, self.menu.select(index) else { return }
            self.activate()
            self.overlay.present(self.content)
        }
    }

    private var content: SceneOverlayContent? {
        let keyName = Self.keys[key].name, buttonName = Self.buttons[button].name
        let heading: String, hint: String, items: [String]
        switch menu.depth {
        case 0:
            switch route {
            case .box(let simulation):
                heading = "Cell \(simulation.cell)  ·  " + (simulation.ready ? "Ready" : "In motion")
                hint = "\(keyName) or \(buttonName) to launch  ·  Esc or Menu to pause"
            case .drive(let trip):
                heading = trip.state.release > 0 ? "Parked · Release G or RB to grip" : trip.state.driving ? "Driving · \(Int(trip.state.speed * 3.6)) km/h" : "On foot"
                let binding = "\(keyName) or \(buttonName)"
                if needsNeutral {
                    hint = "Release movement and grip controls to resume"
                } else if trip.state.door.active {
                    if trip.state.boardingTick != nil {
                        let action = trip.state.driving ? "Getting out" : "Getting in"
                        hint = trip.state.door.closing ? "Returning" : "\(action) · \(binding) to cancel"
                    } else {
                        hint = trip.state.door.closing ? "Closing door" : "Opening door · \(binding) to cancel"
                    }
                } else if trip.doors && !trip.state.driving {
                    hint = "Stand by the rear driver-side wheel · \(binding) to enter · Esc pauses"
                } else {
                    hint = trip.state.driving ? "Arrows drive · G/RB open at rest · C/LB view · \(binding) to exit · Esc pauses" :
                        "Arrows or D-pad to walk · \(binding) near the coupe to enter · Esc pauses"
                }
            }
            items = []
        case 1:
            heading = "Paused"
            hint = "↑ ↓ or D-pad to move  ·  Return or South to select"
            items = ["Resume", "Settings"]
        case 2:
            heading = "Settings"
            hint = "← → to scroll  ·  Esc or East to go back"
            items = [actionName, "Text size  ·  \(Int(textScale * 100))%",
                     "High contrast  ·  \(highContrast ? "On" : "Off")",
                     "Captions  ·  \(captions ? "On" : "Off")", "Back"]
        default:
            heading = actionName
            hint = "Select a new binding or go back to keep your controls."
            items = Self.keys.map { "Keyboard  ·  " + $0.name + ($0.name == keyName ? "  ✓" : "") }
                + Self.buttons.map { "Controller  ·  " + $0.name + ($0.name == buttonName ? "  ✓" : "") }
                + ["Back"]
        }
        let showCaption = menu.depth == 0 && captions && ticks < captionEnd
        return SceneOverlayContent(heading: heading, items: items, selection: menu.selection,
                                   hint: hint, caption: showCaption ? caption : "",
                                   textScale: textScale, highContrast: highContrast)
    }

    private func pause() {
        launchPending = false
        previousTime = nil
        clock.reset()
        needsNeutral = true
        if menu.depth == 0 { menu.enter(count: 2) }
    }

    private func activate() {
        guard let selected = menu.selection else { return }
        switch (menu.depth, selected) {
        case (1, 0): menu.close()
        case (1, 1): menu.enter(count: 5)
        case (2, 0): menu.enter(count: Self.keys.count + Self.buttons.count + 1)
        case (2, 1): textScale = textScale == 1.5 ? 1 : textScale + 0.25
        case (2, 2): highContrast.toggle()
        case (2, 3): captions.toggle()
        case (3, 0..<(Self.keys.count + Self.buttons.count)):
            let nextKey = selected < Self.keys.count ? selected : key
            let nextButton = selected < Self.keys.count ? button : selected - Self.keys.count
            guard let next = try? Self.bindings(key: nextKey, button: nextButton),
                  (try? actions.advance([], replacingBindings: next)) != nil else { return }
            key = nextKey
            button = nextButton
            menu.back()
        default: menu.back()
        }
        previousTime = nil
    }

    private func update(_ events: [ActionInputEvent], elapsed: Double) throws {
        let snapshot = try actions.advance(events)
        var interrupted = false
        for event in events {
            switch event {
            case let .focus(value):
                if focused && !value { interrupted = true }
                focused = value
            case .disconnected: interrupted = true
            default: break
            }
        }
        if interrupted { pause() }
        if focused && !interrupted {
            for case let .pressed(action) in snapshot.edges {
                switch action {
                case .pause:
                    if menu.depth == 0 { pause() } else { menu.back() }
                case .up, .down: if menu.depth > 0 { menu.move(forward: action == .down) }
                case .pageUp, .pageDown: if menu.depth > 0 { overlay.scroll(forward: action == .pageDown) }
                case .confirm: activate()
                case .openHands: break // sampled as a held value on fixed ticks
                case .camera:
                    if menu.depth == 0, case .drive(let trip) = route, trip.state.driving, !trip.state.door.active { cabin.toggle() }
                case .launch:
                    guard menu.depth == 0 else { continue }
                    switch route {
                    case .box(let simulation): launchPending = simulation.ready
                    case .drive: launchPending = true
                    }
                }
            }
        }
        guard focused, menu.depth == 0 else { previousTime = nil; return }
        let delta = elapsed - (previousTime ?? elapsed)
        previousTime = elapsed
        let x = (snapshot.values[.pageUp] ?? 0) - (snapshot.values[.pageDown] ?? 0)
        let z = (snapshot.values[.up] ?? 0) - (snapshot.values[.down] ?? 0)
        let gripHeld = snapshot.values[.openHands] != nil
        if [.pageUp, .pageDown, .up, .down].allSatisfy({ snapshot.values[$0] == nil }) {
            switch route {
            case .drive where gripHeld: break
            default: needsNeutral = false
            }
        }
        for _ in 0..<clock.advance(elapsedSeconds: delta).fixedSteps {
            switch route {
            case .box(let simulation):
                let oldCell = simulation.cell
                try simulation.stepWithRecovery(launch: launchPending)
                if simulation.cell != oldCell {
                    caption = "Box crossed into cell \(simulation.cell)"
                    captionEnd = simulation.tickCount + 120
                }
            case .drive(let trip):
                try trip.step(horizontal: needsNeutral ? 0 : x, vertical: needsNeutral ? 0 : z, interact: launchPending,
                              openHands: !needsNeutral && gripHeld)
                if !trip.state.driving || trip.state.door.active { cabin = false }
                if launchPending || (trip.state.door.step == VehicleTrip.Door.ticks && trip.state.boardingTick == nil) {
                    caption = trip.message
                    captionEnd = trip.ticks + 120
                }
            }
            launchPending = false
        }
    }

    static func run(drive: Bool, doors: Bool = false, adaptiveResolution: Bool = false,
                    display: NativeReconstructedDisplay? = nil, device: (any MTLDevice)? = nil,
                    livePressure: Bool = false) throws {
        let route: Route = try drive ? .drive(VehicleTrip(doors: doors)) : .box(InteractionSimulation())
        let scene = try drive ? VehicleTripScene(doors: doors) : nil
        let session = try SnapshotInteractionLab(route: route)
        let input = NativeSceneInput()
        var failed = false
        let meshes = try scene?.meshes ?? SnapshotLabScene.makeMeshes()
        let title = drive ? "AEGIS Interaction Lab · Driving" : "AEGIS Interaction Lab"
        let controls: NativeAdaptiveScene?
        if adaptiveResolution {
            let cap = 768 << 20
            guard let limits = ResourceResidencyBudgetLimits(maximumDecodePeakEstimatedBytes: 0,
                maximumStagingEstimatedBytes: 0, maximumResidentEstimatedBytes: cap,
                maximumInFlightRetirementEstimatedBytes: 0, maximumTotalEstimatedBytes: cap,
                maximumTotalLogicalBytes: cap, maximumLiveLeaseCount: 32)
            else { throw Failure.replayMismatch }
            let budget = try HomeScene.limits().rendererBudget
            let ledger = ResourceResidencyBudget(limits: limits)
            if let display {
                controls = NativeAdaptiveScene(rendererBudget: budget, sharedBudget: ledger, display: display)
            } else {
                controls = NativeAdaptiveScene(rendererBudget: budget, sharedBudget: ledger, budgetMilliseconds: 1000 / 60)
            }
            guard controls != nil else { throw Failure.replayMismatch }
        } else {
            controls = nil
        }
        var pressureMonitor: NativeResourcePressureMonitor?
        if livePressure {
            guard let controls else { throw Failure.replayMismatch }
            let monitor = try makeLivePressureMonitor(controls.sharedBudget)
            guard controls.startPressureSampling(monitor, intervalNanoseconds: 1_000_000_000,
                                                  maximumAgeNanoseconds: 3_000_000_000)
            else { monitor.stop(); throw Failure.replayMismatch }
            pressureMonitor = monitor
        }
        defer { controls?.stopPressureSampling(); pressureMonitor?.stop() }
        let provider: NativeSceneSnapshotProvider = { aspect, frame, elapsed in
            if !failed {
                do {
                    let cabin = session.cabin
                    try session.update(input.drain(), elapsed: elapsed)
                    if cabin != session.cabin { controls?.resetFeedback() }
                    session.overlay.present(session.content)
                } catch {
                    failed = true
                    session.overlay.present(SceneOverlayContent(heading: "Simulation stopped",
                        hint: "Close and reopen the lab to restart."))
                }
            }
            switch route {
            case .drive(let trip): return scene?.snapshot(trip.state, aspect: aspect, frame: frame, cabin: session.cabin)
            case .box(let simulation):
                return SnapshotLabScene.makeSnapshot(aspectRatio: aspect, frameIdentifier: frame,
                    elapsedSeconds: Double(simulation.tickCount) / 60,
                    interactivePose: simulation.pose,
                    pedestrianPosition: simulation.pedestrianPosition,
                    pedestrianWalking: simulation.pedestrianWalking,
                    pedestrianYaw: simulation.pedestrianYaw)
            }
        }
        let failure: NativeHostStartupFailure?
        if let controls {
            failure = NativeSceneSnapshotApp.runReportingStartupFailure(
                meshes: meshes, viewIdentifier: SnapshotLabScene.viewID, title: title, adaptive: controls,
                device: device ?? MTLCreateSystemDefaultDevice(),
                input: input, overlay: session.overlay, snapshotProvider: provider)
        } else {
            failure = NativeSceneSnapshotApp.runReportingStartupFailure(
                meshes: meshes, viewIdentifier: SnapshotLabScene.viewID, title: title,
                cadence: .adaptive(maximum: .oneTwenty), workingSet: try drive ? HomeScene.limits() : nil,
                input: input, overlay: session.overlay, snapshotProvider: provider)
        }
        if let failure {
            presentNativeHostStartupFailure(failure)
            throw failure
        }
    }

    private static func makeLivePressureMonitor(_ ledger: ResourceResidencyBudget) throws -> NativeResourcePressureMonitor {
        guard let threshold = ResourcePressurePolicy.ByteThresholds(lowWaterBytes: 512 << 20,
                  warningBytes: 640 << 20, criticalBytes: 736 << 20),
              let configuration = ResourcePressurePolicy.Configuration(budgetLimits: ledger.limits,
                  engineEstimateThresholds: threshold, maximumOptionalAdmissionEstimatedBytes: 0,
                  maximumResidencyReductionEstimatedBytes: 0, minimumRecoverySamples: 3,
                  recoveryCooldownNanoseconds: 5_000_000_000, observesSystemPressure: true),
              let monitor = NativeResourcePressureMonitor(budget: ledger, configuration: configuration)
        else { throw Failure.replayMismatch }
        return monitor
    }

    /// Start and stop the real monitor without creating a window or claiming presentation.
    static func verifyLivePressureSetup() throws {
        let cap = 768 << 20
        guard let limits = ResourceResidencyBudgetLimits(maximumDecodePeakEstimatedBytes: 0,
              maximumStagingEstimatedBytes: 0, maximumResidentEstimatedBytes: cap,
              maximumInFlightRetirementEstimatedBytes: 0, maximumTotalEstimatedBytes: cap,
              maximumTotalLogicalBytes: cap, maximumLiveLeaseCount: 32) else { throw Failure.replayMismatch }
        let ledger = ResourceResidencyBudget(limits: limits)
        guard let controls = NativeAdaptiveScene(rendererBudget: try HomeScene.limits().rendererBudget,
              sharedBudget: ledger, budgetMilliseconds: 1000 / 60) else { throw Failure.replayMismatch }
        let monitor = try makeLivePressureMonitor(ledger)
        defer { controls.stopPressureSampling(); monitor.stop() }
        guard controls.startPressureSampling(monitor, intervalNanoseconds: 1_000_000_000,
                                              maximumAgeNanoseconds: 3_000_000_000) else { throw Failure.replayMismatch }
        print("Live pressure setup accepted. No window, sampled pressure, or presentation verified.")
    }

    /// Exercise the same menu and fixed-step update as the window without synthesizing OS events.
    static func verify() throws {
        try CoupeDriver.verify()
        guard try driveReplay(controller: false, doors: true) == driveReplay(controller: true, doors: true)
        else { throw Failure.replayMismatch }
        guard try driveReplay(controller: false) == driveReplay(controller: true) else { throw Failure.replayMismatch }
        guard try driveReplay(controller: false, releaseStudy: true) == driveReplay(controller: true, releaseStudy: true)
        else { throw Failure.replayMismatch }
        for pad in [false, true] {
            let simulation = try InteractionSimulation(initialScratchLimit: 1)
            let session = try SnapshotInteractionLab(route: .box(simulation))
            var now = 0.0
            try session.update([.connected(0), .focus(true)], elapsed: now)
            func tap(_ key: UInt16, _ button: NativeControllerButton) throws {
                let events: [ActionInputEvent] = [true, false].map { down in
                    pad ? .button(device: 0, code: button.rawValue, down: down) : .key(key, down: down)
                }
                now += 0.02
                try session.update(events, elapsed: now)
            }
            try tap(53, .menu)
            try tap(125, .dpadDown)
            try tap(36, .south)
            try tap(36, .south)
            try tap(53, .east)
            guard session.menu.depth == 2, session.menu.selection == 0, session.key == 0, session.button == 0
            else { throw Failure.replayMismatch }
            try tap(36, .south)
            if pad { try tap(126, .dpadUp); try tap(126, .dpadUp) } else { try tap(125, .dpadDown) }
            try tap(36, .south)
            // Confirm the return path and exercise the largest text size and both toggles.
            guard session.menu.selection == 0 else { throw Failure.replayMismatch }
            try tap(125, .dpadDown)
            try tap(36, .south)
            try tap(36, .south)
            try tap(125, .dpadDown)
            try tap(36, .south)
            try tap(125, .dpadDown)
            try tap(36, .south)
            guard session.content?.highContrast == true, session.content?.textScale == 1.5,
                  !session.captions else { throw Failure.replayMismatch }
            try tap(36, .south)
            try tap(53, .east)
            guard session.menu.depth == 1, session.menu.selection == 1, simulation.tickCount == 0,
                  pad ? session.button == 1 : session.key == 1 else { throw Failure.replayMismatch }
            now += 20
            try tap(53, .east)
            guard simulation.tickCount == 0 else { throw Failure.replayMismatch }
            try tap(49, .west)
            guard simulation.ready, simulation.tickCount == 1,
                  simulation.peakOverflowBytes > 0,
                  simulation.needsScratchRecovery else { throw Failure.replayMismatch }
            try tap(38, .north)
            let reference = try InteractionSimulation()
            try reference.step(launch: false)
            try reference.step(launch: true)
            guard !simulation.ready, !session.launchPending, !simulation.needsScratchRecovery,
                  simulation.tickCount == 2, simulation.pose == reference.pose,
                  simulation.observation == reference.observation else { throw Failure.replayMismatch }
            for _ in 0..<30 {
                now += 1.0 / 60
                try session.update([], elapsed: now)
            }
            guard simulation.cell == 2, session.content?.caption == "Box crossed into cell 2"
            else { throw Failure.replayMismatch }
            for _ in 0..<125 {
                now += 1.0 / 60
                try session.update([], elapsed: now)
            }
            guard session.content?.caption == "" else { throw Failure.replayMismatch }
            let before = simulation.tickCount
            now += 1
            try session.update([pad ? .disconnected(0) : .focus(false)], elapsed: now)
            try session.update([.focus(true)], elapsed: now + 1)
            guard session.menu.depth == 1, simulation.tickCount == before,
                  session.content?.heading == "Paused" else { throw Failure.replayMismatch }
        }
    }
}

extension SnapshotInteractionLab {
    /// Check the mesh selected for each displayed tick, including repeated
    /// shapes between samples. These are geometric anchors, not load sensors.
    private static func verifyBoardingSupport(poses: [CoupeBoarding], frames: [CoupeBoarding.Frame], reportPlant: Bool) throws {
        typealias Point = SIMD3<Float>
        let pan = CoupeDriver.cushionCenter
        let half = CoupeDriver.cushionSize * 0.5
        let top = pan + Point(0,half.y,0)
        let target = CoupeBoarding.trailingAnkle
        func drift(_ ankle: Point) -> Float {
            simd_length(SIMD2(ankle.x-target.x,ankle.z-target.z))
        }
        func planted(_ ankle: Point) -> Bool {
            abs(ankle.y-CoupeDriver.soleDepth) <= 0.015 && drift(ankle) <= 0.025
        }
        func supported(_ pelvis: Point) -> Bool {
            // Central rectangle inside the eight-sided cushion top.
            let delta = pelvis - top
            return abs(delta.y) <= 0.01 && abs(delta.x) <= half.x * CoupeDriver.cushionTaper
                && abs(delta.z) <= half.z * CoupeDriver.cushionTaper * 0.74
        }
        guard frames.count == CoupeBoarding.bend+1, planted(target), supported(top),
              !planted(target+[0,0.02,0]), !planted(target+[0.03,0,0]),
              !supported(top+[0,0.02,0]), !supported(top+[half.x,0,0])
        else { throw Failure.replayMismatch }
        var overlap = 0, plantedTicks = 0, seatedTicks = 0
        var maxDrift: Float = 0
        var previous: (ankle: Point, sole: Point)?
        var peakAnkle: Float = 0, peakSole: Float = 0
        for (tick,frame) in frames.enumerated() {
            let q = simd_quatf(angle: frame.yaw, axis: [0,1,0])
            let ankle = frame.root + q.act(frame.ankle(poses,leg: 1))
            let pelvis = frame.root + q.act([0,CoupeDriver.pelvisRing,0.02])
            let ground = planted(ankle)
            let seat = supported(pelvis)
            guard ground || seat, tick > 0 || ground, tick < CoupeBoarding.bend || seat,
                  seatedTicks == 0 || seat, !ground || plantedTicks == tick
            else { throw Failure.replayMismatch }
            if ground {
                let sole = ankle + q.act([0.008,-CoupeDriver.soleDepth,-0.062])
                if reportPlant {
                    print("Plant sample", tick, ankle.x, ankle.y, ankle.z, sole.x, sole.y, sole.z)
                }
                if let previous {
                    peakAnkle = max(peakAnkle,simd_distance(previous.ankle,ankle))
                    peakSole = max(peakSole,simd_distance(previous.sole,sole))
                }
                previous = (ankle,sole)
                plantedTicks += 1
                maxDrift = max(maxDrift,drift(ankle))
            }
            if seat { seatedTicks += 1 }
            if ground && seat { overlap += 1 }
        }
        print("Boarding step ankle_m", peakAnkle, "sole_m", peakSole)
        guard overlap >= 2, plantedTicks >= 63, maxDrift <= 0.01, peakAnkle <= 0.01, peakSole <= 0.01 else { throw Failure.replayMismatch }
        print("Boarding support ground", plantedTicks, "seat", seatedTicks, "overlap", overlap, "drift_m", maxDrift)
    }

    /// Same action mapping, pause handling and fixed clock as the native host.
    static func driveReplay(controller: Bool, releaseStudy: Bool = false, doors: Bool = false,
                            reportPlant: Bool = false) throws -> [VehicleTrip.State] {
        let trip = try VehicleTrip(doors: doors)
        let session = try SnapshotInteractionLab(route: .drive(trip))
        var trace = [VehicleTrip.State]()
        var elapsed = [UInt64]()
        var now = 0.0
        func event(_ key: UInt16, _ button: NativeControllerButton, _ down: Bool) -> ActionInputEvent {
            controller ? .button(device: 0, code: button.rawValue, down: down) : .key(key, down: down)
        }
        func advance(_ count: Int, _ events: [ActionInputEvent] = []) throws {
            for i in 0..<count {
                now += 1.0 / 60
                let start = DispatchTime.now().uptimeNanoseconds
                try session.update(i == 0 ? events : [], elapsed: now)
                elapsed.append(DispatchTime.now().uptimeNanoseconds - start)
                let lock = trip.state.steering
                guard abs(lock - (trace.last?.steering ?? 0)) <= 1 else { throw Failure.replayMismatch }
                for hub in trip.state.hubs.suffix(2) {
                    let axle = simd_quatf(vector: hub.rotation).act([1, 0, 0])
                    guard abs(atan2(-axle.z, axle.x) - Float(lock)*0.26/6) < 0.001 else {
                        throw Failure.replayMismatch
                    }
                }
                trace.append(trip.state)
                guard trip.state.contacts == 4, trip.ticks == UInt64(trace.count) else { throw Failure.replayMismatch }
            }
        }
        let press = event(49, .west, true), release = event(49, .west, false)
        try session.update([.connected(0), .focus(true)], elapsed: now)
        now += 0.001
        try advance(1, [press, release])
        guard !trip.state.driving else { throw Failure.replayMismatch }
        try advance(60, [event(123, .dpadLeft, true)])
        guard let feet = trip.state.feet, abs(feet.x + 1.8) < 0.02 else { throw Failure.replayMismatch }
        if doors {
            let tap = [press, release]
            let ticks = VehicleTrip.Door.ticks
            // Too close to the swinging panel, even though in seat range.
            try advance(1, [event(123,.dpadLeft,false)] + tap)
            guard !trip.state.door.active, !trip.state.driving else { throw Failure.replayMismatch }
            try advance(33, [event(125,.dpadDown,true)])
            try advance(1, [event(125,.dpadDown,false)])
            let start = trace.count
            try advance(ticks/2, tap)
            let paused = trip.state
            try session.update([controller ? .disconnected(0) : .focus(false)], elapsed: now)
            now += 5
            try session.update([controller ? .connected(0) : .focus(true)], elapsed: now)
            guard paused.door.step == ticks/2, session.menu.depth == 1, trip.state == paused else {
                throw Failure.replayMismatch
            }
            try session.update([event(36,.south,true),event(36,.south,false)], elapsed: now)
            now += 0.001
            try advance(ticks/2, tap)
            guard !trip.state.door.active, !trip.state.driving else { throw Failure.replayMismatch }
            guard let track = CoupeBoarding.track(), CoupeBoarding(tick: -1) == nil, CoupeBoarding(tick: CoupeBoarding.bend+1) == nil
            else { throw Failure.replayMismatch }
            try verifyBoardingSupport(poses: track.poses, frames: track.frames, reportPlant: reportPlant)
            var crossing = 0
            var soleError: Float = 0
            for (tick,frame) in track.frames.enumerated() {
                let pose = track.poses[frame.sample]
                let q = simd_quatf(angle: frame.yaw, axis: [0,1,0])
                let next = track.poses[min(frame.sample+1,track.poses.count-1)]
                let lean = simd_slerp(pose.lean, next.lean, frame.weight)
                let crown = frame.root + q.act(CoupeBoarding.hip + lean.act([0,0.876,0]))
                if (0.65...0.95).contains(abs(crown.x)) {
                    crossing += 1
                    guard crown.y <= 1.32 else { throw Failure.replayMismatch }
                }
                if tick <= 28 {
                    for leg in pose.legs.indices {
                        let ankle = frame.ankle(track.poses,leg: leg)
                        soleError = max(soleError,abs(frame.root.y + ankle.y - CoupeDriver.soleDepth))
                    }
                }
            }
            print("Boarding sole_error_m", soleError, "sill_samples", crossing)
            guard crossing > 0, soleError <= 0.015 else { throw Failure.replayMismatch }
            let handoff = ticks + CoupeBoarding.ticks
            for entering in [true,false] {
                let cancel = trace.count
                let midpoint = 96
                try advance(ticks + midpoint, tap)
                try advance(ticks + midpoint, tap)
                guard !trip.state.door.active, trace[cancel...].enumerated().allSatisfy({ i, state in
                    let step = ticks + midpoint - abs(ticks + midpoint - i - 1)
                    return state.driving != entering && state.door.step == min(ticks,step)
                        && state.door.traversal == max(0,step-ticks)
                }) else { throw Failure.replayMismatch }
                let index = trace.count
                let hold = event(126,.dpadUp,true)
                try advance(handoff, tap + [hold])
                guard trip.state.driving == entering, trip.state.door.step == ticks,
                      abs(trip.state.door.angle - 78 * Float.pi/180) < 0.0001 else {
                    throw Failure.replayMismatch
                }
                try advance(ticks)
                guard !trip.state.door.active,
                      trace[index...].enumerated().allSatisfy({ offset, state in
                          state.driving == (offset < handoff - 1 ? !entering : entering)
                              && state.door.step == min(ticks, offset+1, handoff+ticks-1-offset)
                              && state.door.traversal == (offset < handoff-1 ? max(0,offset+1-ticks) : 0)
                      }) else { throw Failure.replayMismatch }
                try advance(1, [event(126,.dpadUp,false)])
            }
            let p95 = elapsed.sorted()[(elapsed.count * 95 - 1) / 100]
            guard let end = trip.state.feet, let original = trace[start-1].feet,
                  simd_distance(end,original) < 0.05,
                  trace[start...].allSatisfy({ $0.speed < 0.05 && $0.steering == 0 }),
                  zip(trace,trace.dropFirst()).allSatisfy({ abs($0.door.angle-$1.door.angle) <= 0.06 }),
                  p95 < 10_000_000 else { throw Failure.replayMismatch }
            let transfers = trace.indices.dropFirst().filter { trace[$0].driving != trace[$0-1].driving }
            guard transfers.count == 2 else { throw Failure.replayMismatch }
            print("Driver door", controller ? "controller" : "keyboard", "ticks", trace.count, "p95_ns", p95,
                  "enter_tick", transfers[0]+1, "exit_tick", transfers[1]+1)
            return trace
        }
        try advance(3, [event(123, .dpadLeft, false), press])
        guard trip.state.driving else { throw Failure.replayMismatch }
        if releaseStudy {
            let hold = event(5, .rightShoulder, true), close = event(5, .rightShoulder, false)
            let count = CoupeDriver.releaseTicks
            let start = trace.count - 1
            try advance(count, [release, hold, event(8, .leftShoulder, true), event(8, .leftShoulder, false)])
            guard session.cabin, trip.state.release == count else { throw Failure.replayMismatch }
            try advance(count, [close])
            let cycle = Array(trace[start...])
            guard cycle.map(\.release) == Array(0...count) + Array((0..<count).reversed()) else {
                throw Failure.replayMismatch
            }
            // Interrupt every partial opening. Reversal must move one step
            // immediately, with neither a reset nor a new controller.
            for stop in 1..<count {
                try advance(stop, [hold])
                guard trip.state.release == stop else { throw Failure.replayMismatch }
                try advance(stop, [close])
                guard trip.state.release == 0 else { throw Failure.replayMismatch }
            }
            try advance(12, [hold])
            let paused = trip.state
            try session.update([controller ? .disconnected(0) : .focus(false)], elapsed: now)
            now += 5
            try session.update([controller ? .connected(0) : .focus(true)], elapsed: now)
            guard session.menu.depth == 1, trip.state == paused, paused.release == 12 else { throw Failure.replayMismatch }
            try session.update([event(36,.south,true), event(36,.south,false)], elapsed: now)
            now += 0.001
            try advance(12)
            guard trip.state.release == 0 else { throw Failure.replayMismatch }
            try advance(count, [hold])
            let go = event(126,.dpadUp,true), steer = event(123,.dpadLeft,true)
            try advance(count, [go, steer])
            guard trip.state.release == 0, trace[start...].allSatisfy({ $0.driving && $0.speed < 0.05 && $0.steering == 0 }),
                  zip(trace,trace.dropFirst()).allSatisfy({ abs($0.release - $1.release) <= 1 }) else {
                throw Failure.replayMismatch
            }
            try advance(40)
            try advance(10, [event(126,.dpadUp,false), event(123,.dpadLeft,false)])
            let p95 = elapsed.sorted()[(elapsed.count * 95 - 1) / 100]
            guard trace[trace.count - 11].steering == 6, trip.state.forwardSpeed > 1,
                  trip.state.steering == 0, trace.suffix(50).allSatisfy({ $0.driving && $0.release == 0 }),
                  p95 < 10_000_000 else { throw Failure.replayMismatch }
            print("Regrip", controller ? "controller" : "keyboard", "ticks", trace.count, "p95_ns", p95)
            return trace
        }
        try advance(115, [release, event(126, .dpadUp, true)])
        try advance(12, [event(123, .dpadLeft, true), event(8, .leftShoulder, true), event(8, .leftShoulder, false)])
        guard session.cabin, trip.state.steering == 6 else { throw Failure.replayMismatch }
        try advance(1, [event(123, .dpadLeft, false), press, release])
        let moving = trip.state
        guard moving.driving, moving.speed > 3, moving.car.transform.position.z > 5, abs(moving.yaw) > 0.01
        else { throw Failure.replayMismatch }

        try advance(210, [event(126, .dpadUp, false), event(125, .dpadDown, true)])
        let reversing = trip.state
        guard reversing.driving, reversing.forwardSpeed < -1 else { throw Failure.replayMismatch }
        try session.update([controller ? .disconnected(0) : .focus(false)], elapsed: now)
        now += 5
        try session.update([controller ? .connected(0) : .focus(true)], elapsed: now)
        guard session.menu.depth == 1, trip.state == reversing else { throw Failure.replayMismatch }
        try session.update([event(36, .south, true), event(36, .south, false),
                            event(125, .dpadDown, true)], elapsed: now)
        guard session.menu.depth == 0, trip.state == reversing else { throw Failure.replayMismatch }
        now += 0.001
        try advance(30)
        guard session.needsNeutral, trip.state.speed < reversing.speed else { throw Failure.replayMismatch }
        try advance(210, [event(125, .dpadDown, false)])
        guard trip.state.speed < 0.05, trip.state.driving else { throw Failure.replayMismatch }
        try advance(1, [press, release])
        guard !session.cabin, let landing = trip.state.feet else { throw Failure.replayMismatch }
        try advance(45, [event(124, .dpadRight, true)])
        guard let end = trip.state.feet, simd_distance(landing, end) > 1,
              zip(trace, trace.dropFirst()).filter({ $0.driving != $1.driving }).count == 2
        else { throw Failure.replayMismatch }
        let p95 = elapsed.sorted()[(elapsed.count * 95 - 1) / 100]
        guard p95 < 10_000_000 else { throw Failure.replayMismatch }
        print("Drive trip", controller ? "controller" : "keyboard", "ticks", trace.count,
              "moving_z", moving.car.transform.position.z, "heading", moving.yaw, "reverse_mps", reversing.forwardSpeed,
              "walk_m", simd_distance(landing, end), "p95_ns", p95)
        return trace
    }
}
