import AegisCore
import AegisPlatform

/// All action names, bindings and menu rules belong to this sample.
@MainActor
final class SnapshotInteractionLab {
    private enum Action: Hashable { case pause, confirm, up, down, pageUp, pageDown, launch }
    private enum Failure: Error { case replayMismatch }
    private typealias Actions = ActionInput<Action>
    private static let keys: [(code: UInt16, name: String)] = [(49, "Space"), (38, "J"), (14, "E")]
    private static let buttons: [(code: NativeControllerButton, name: String)] = [(.west, "West"), (.north, "North")]

    private let simulation: InteractionSimulation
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
            .init(.key(53), to: .pause), .init(.key(36), to: .confirm),
            .init(.key(126), to: .up), .init(.key(125), to: .down),
            .init(.key(123), to: .pageUp), .init(.key(124), to: .pageDown),
            .init(.key(keys[key].code), to: .launch)
        ]
        let pad: [(NativeControllerButton, Action)] = [
            (.menu, .pause), (.east, .pause), (.south, .confirm), (.dpadUp, .up), (.dpadDown, .down),
            (.dpadLeft, .pageUp), (.dpadRight, .pageDown), (buttons[button].code, .launch)
        ]
        for slot in 0..<NativeSceneInput.maximumControllers {
            for (code, action) in pad {
                bindings.append(.init(.controllerButton(device: UInt8(slot), code: code.rawValue), to: action))
            }
        }
        return try Actions.Bindings(bindings)
    }

    private init(simulation: InteractionSimulation) throws {
        self.simulation = simulation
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
            heading = "Cell \(simulation.cell)  ·  " + (simulation.ready ? "Ready" : "In motion")
            hint = "\(keyName) or \(buttonName) to launch  ·  Esc or Menu to pause"
            items = []
        case 1:
            heading = "Paused"
            hint = "↑ ↓ or D-pad to move  ·  Return or South to select"
            items = ["Resume", "Settings"]
        case 2:
            heading = "Settings"
            hint = "← → to scroll  ·  Esc or East to go back"
            items = ["Launch controls", "Text size  ·  \(Int(textScale * 100))%",
                     "High contrast  ·  \(highContrast ? "On" : "Off")",
                     "Captions  ·  \(captions ? "On" : "Off")", "Back"]
        default:
            heading = "Launch controls"
            hint = "Select a new binding or go back to keep your controls."
            items = Self.keys.map { "Keyboard  ·  " + $0.name + ($0.name == keyName ? "  ✓" : "") }
                + Self.buttons.map { "Controller  ·  " + $0.name + ($0.name == buttonName ? "  ✓" : "") }
                + ["Back"]
        }
        let showCaption = menu.depth == 0 && captions && simulation.tickCount < captionEnd
        return SceneOverlayContent(heading: heading, items: items, selection: menu.selection,
                                   hint: hint, caption: showCaption ? caption : "",
                                   textScale: textScale, highContrast: highContrast)
    }

    private func pause() {
        launchPending = false
        previousTime = nil
        clock.reset()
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
                case .up, .down: menu.move(forward: action == .down)
                case .pageUp, .pageDown: overlay.scroll(forward: action == .pageDown)
                case .confirm: activate()
                case .launch: if menu.depth == 0 && simulation.ready { launchPending = true }
                }
            }
        }
        guard focused, menu.depth == 0 else { previousTime = nil; return }
        let delta = elapsed - (previousTime ?? elapsed)
        previousTime = elapsed
        for _ in 0..<clock.advance(elapsedSeconds: delta).fixedSteps {
            let oldCell = simulation.cell
            try simulation.stepWithRecovery(launch: launchPending)
            launchPending = false
            if simulation.cell != oldCell {
                caption = "Box crossed into cell \(simulation.cell)"
                captionEnd = simulation.tickCount + 120
            }
        }
    }

    static func run() throws {
        let session = try SnapshotInteractionLab(simulation: InteractionSimulation())
        let input = NativeSceneInput()
        var failed = false
        if let failure = NativeSceneSnapshotApp.runReportingStartupFailure(
            meshes: try SnapshotLabScene.makeMeshes(), viewIdentifier: SnapshotLabScene.viewID,
            title: "AEGIS Interaction Lab", cadence: .adaptive(maximum: .oneTwenty),
            input: input, overlay: session.overlay, snapshotProvider: { aspect, frame, elapsed in
                if !failed {
                    do {
                        try session.update(input.drain(), elapsed: elapsed)
                        session.overlay.present(session.content)
                    } catch {
                        failed = true
                        session.overlay.present(SceneOverlayContent(heading: "Simulation stopped",
                            hint: "Close and reopen the lab to restart."))
                    }
                }
                return SnapshotLabScene.makeSnapshot(aspectRatio: aspect, frameIdentifier: frame,
                    elapsedSeconds: Double(session.simulation.tickCount) / 60,
                    interactivePose: session.simulation.pose,
                    pedestrianPosition: session.simulation.pedestrianPosition,
                    pedestrianWalking: session.simulation.pedestrianWalking,
                    pedestrianYaw: session.simulation.pedestrianYaw)
            }) {
            presentNativeHostStartupFailure(failure)
            throw failure
        }
    }

    /// Exercise the same menu and fixed-step update as the window without synthesizing OS events.
    static func verify() throws {
        for pad in [false, true] {
            let session = try SnapshotInteractionLab(simulation: InteractionSimulation(initialScratchLimit: 1))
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
            guard session.menu.depth == 1, session.menu.selection == 1, session.simulation.tickCount == 0,
                  pad ? session.button == 1 : session.key == 1 else { throw Failure.replayMismatch }
            now += 20
            try tap(53, .east)
            guard session.simulation.tickCount == 0 else { throw Failure.replayMismatch }
            try tap(49, .west)
            guard session.simulation.ready, session.simulation.tickCount == 1,
                  session.simulation.peakOverflowBytes > 0,
                  session.simulation.needsScratchRecovery else { throw Failure.replayMismatch }
            try tap(38, .north)
            let reference = try InteractionSimulation()
            try reference.step(launch: false)
            try reference.step(launch: true)
            guard !session.simulation.ready, !session.launchPending, !session.simulation.needsScratchRecovery,
                  session.simulation.tickCount == 2, session.simulation.pose == reference.pose,
                  session.simulation.observation == reference.observation else { throw Failure.replayMismatch }
            for _ in 0..<30 {
                now += 1.0 / 60
                try session.update([], elapsed: now)
            }
            guard session.simulation.cell == 2, session.content?.caption == "Box crossed into cell 2"
            else { throw Failure.replayMismatch }
            for _ in 0..<125 {
                now += 1.0 / 60
                try session.update([], elapsed: now)
            }
            guard session.content?.caption == "" else { throw Failure.replayMismatch }
            let before = session.simulation.tickCount
            now += 1
            try session.update([pad ? .disconnected(0) : .focus(false)], elapsed: now)
            try session.update([.focus(true)], elapsed: now + 1)
            guard session.menu.depth == 1, session.simulation.tickCount == before,
                  session.content?.heading == "Paused" else { throw Failure.replayMismatch }
        }
    }
}
