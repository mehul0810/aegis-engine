import AppKit
import AegisCore
import simd

/// Read the camera of the completed hero draw. Ensemble views have multiple
/// world transforms and intentionally omit this single-subject guide.
@MainActor
final class CharacterLabInspectorGuide: NSView {
    private var bones = [(CGPoint, CGPoint)]()
    private var contacts = [CGPoint]()
    typealias Point = CharacterDesign.Point
    private(set) var points = [Point: CGPoint]()
    private var selection: Point?

    func nearest(_ point: CGPoint) -> Point? {
        var best: Point?
        var d: CGFloat = 13
        for mark in Point.allCases {
            guard let p = points[mark] else { continue }
            let distance = hypot(p.x - point.x, p.y - point.y)
            if distance < d { best = mark; d = distance }
        }
        return best
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(_ state: CharacterLabInspectorState) {
        isHidden = (!state.overlay && !state.showPoints) || state.session.count != 1
        points.removeAll(keepingCapacity: true)
        selection = state.showPoints ? state.point : nil
        needsDisplay = true
        bones.removeAll(keepingCapacity: true)
        contacts.removeAll(keepingCapacity: true)
        guard !isHidden, let view = state.hero.inspectionCamera, let pose = state.session.lastPose,
              let matrices = state.hero.model.rig.globalMatrices(for: pose) else { return }
        let scale = Float(bounds.height) / (2 * tan(view.fov * 0.5))
        func project(_ i: Int, offset: SIMD3<Float> = .zero) -> CGPoint? {
            let column = matrices[i] * SIMD4(offset, 1)
            let world = SIMD3<Float>(column.x, column.y * state.hero.heightScale, column.z) / 100
            let p = view.orientation.inverse.act(world - view.position)
            guard p.z < -0.06 else { return nil }
            return CGPoint(x: bounds.midX - CGFloat(scale * p.x / p.z), y: bounds.midY - CGFloat(scale * p.y / p.z))
        }
        if state.showPoints {
            let hero = state.hero
            let field = hero.sculpt ?? CharacterSculpt(state.design, model: hero.model)
            for mark in Point.allCases {
                let offset = field.landmark(mark) - hero.model.joints[4]
                if let p = project(4, offset: offset), bounds.contains(p) { points[mark] = p }
            }
        }
        guard state.overlay else { return }
        for tip in [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 15, 16, 17, 18, 19, 20] {
            guard let parent = state.hero.model.rig.joints[tip].parentIndex,
                  let a = project(parent), let b = project(tip) else { continue }
            bones.append((a, b))
        }
        if [.anatomy, .movement, .interaction, .recovery].contains(state.scenario) {
            for ankle in [7, 17] {
                if let foot = try? state.hero.model.motorPlant(state.tick, ankle: ankle, scenario: state.scenario),
                   foot.planted, let point = project(ankle, offset: [0,-state.hero.model.joints[ankle].y,0]) { contacts.append(point) }
            }
            if state.scenario == .interaction, (30...62).contains(state.tick), let palm = state.hero.model.motorPalm,
               let p = project(10, offset: palm) { contacts.append(p) }
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        for mark in Point.allCases {
            guard let p = points[mark] else { continue }
            let r: CGFloat = mark == selection ? 7 : 4.5
            let ring = NSBezierPath(ovalIn: NSRect(x: p.x-r, y: p.y-r, width: 2*r, height: 2*r))
            (mark == selection ? NSColor.systemYellow : NSColor.white).setFill()
            ring.fill()
            NSColor.black.withAlphaComponent(0.72).setStroke()
            ring.lineWidth = 1.5
            ring.stroke()
        }
        let line = NSBezierPath()
        for (a, b) in bones { line.move(to: a); line.line(to: b) }
        line.lineWidth = 4
        NSColor.black.withAlphaComponent(0.65).setStroke()
        line.stroke()
        line.lineWidth = 1.5
        NSColor.cyan.setStroke()
        line.stroke()
        for point in contacts {
            let ring = NSBezierPath(ovalIn: NSRect(x: point.x - 6, y: point.y - 6, width: 12, height: 12))
            NSColor.systemYellow.setFill()
            ring.fill()
            NSColor.black.setStroke()
            ring.stroke()
        }
    }
}

@MainActor
final class CharacterLabInspector: NSView {
    typealias State = CharacterLabInspectorState
    let state: State
    var send: ((State.Action) -> Void)?
    private let scenario = NSPopUpButton()
    private let model = NSPopUpButton()
    private let wardrobe = NSButton(title: "Change", target: nil, action: nil)
    private let people = NSPopUpButton()
    private let frameLabel = NSTextField(labelWithString: "")
    private let scrub = NSSlider(value: 0, minValue: 0, maxValue: 95, target: nil, action: nil)
    private let play = NSButton(title: "Pause", target: nil, action: nil)
    private let step = NSButton(title: "Step", target: nil, action: nil)
    private let reset = NSButton(title: "Reset", target: nil, action: nil)
    private let speed = NSPopUpButton()
    private let light = NSPopUpButton()
    private let camera = NSPopUpButton()
    private let angle = NSSlider(value: 0.16, minValue: -1.25, maxValue: 1.25, target: nil, action: nil)
    private let overlay = NSButton(checkboxWithTitle: "Skeleton and contact markers", target: nil, action: nil)
    private let metrics = NSTextField(wrappingLabelWithString: "")
    private let status = NSTextField(wrappingLabelWithString: "")

    init(state: State) {
        self.state = state
        super.init(frame: NSRect(x: 0, y: 0, width: 332, height: 700))
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18)
        ])
        func heading(_ text: String) {
            let label = NSTextField(labelWithString: text)
            label.font = .systemFont(ofSize: 14, weight: .semibold)
            if let previous = stack.arrangedSubviews.last {
                stack.setCustomSpacing(15, after: previous)
                let separator = NSBox()
                separator.boxType = .separator
                separator.widthAnchor.constraint(equalToConstant: 296).isActive = true
                stack.addArrangedSubview(separator)
            }
            stack.addArrangedSubview(label)
        }
        func row(_ name: String, _ control: NSControl) {
            control.setAccessibilityLabel(name)
            let title = NSTextField(labelWithString: name)
            title.textColor = .secondaryLabelColor
            title.widthAnchor.constraint(equalToConstant: 80).isActive = true
            control.widthAnchor.constraint(equalToConstant: 208).isActive = true
            let line = NSStackView(views: [title, control])
            line.spacing = 8
            stack.addArrangedSubview(line)
        }
        scenario.addItems(withTitles: CharacterLabScenario.allCases.map(\.label))
        model.addItems(withTitles: state.codes)
        people.addItems(withTitles: State.counts.map { "\($0) actors" })
        light.addItems(withTitles: CharacterLabLight.allCases.map { $0.rawValue.capitalized })
        speed.addItems(withTitles: ["¼×", "½×", "1×", "1½×"])
        heading("Scene")
        row("Scenario", scenario)
        row("Subject", model)
        row("Outfit", wardrobe)
        row("Population", people)
        heading("Timeline")
        frameLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        stack.addArrangedSubview(frameLabel)
        scrub.widthAnchor.constraint(equalToConstant: 296).isActive = true
        scrub.isContinuous = true
        scrub.setAccessibilityLabel("Frame, zero to 95")
        stack.addArrangedSubview(scrub)
        let transport = NSStackView(views: [play, step, reset, speed])
        transport.distribution = .fillEqually
        transport.widthAnchor.constraint(equalToConstant: 296).isActive = true
        speed.setAccessibilityLabel("Playback speed")
        step.setAccessibilityLabel("Advance one frame and pause")
        stack.addArrangedSubview(transport)
        heading("View")
        row("Camera", camera)
        row("Light", light)
        row("Orbit", angle)
        stack.addArrangedSubview(overlay)
        heading("Frame measurements")
        for field in [metrics, status] {
            field.widthAnchor.constraint(equalToConstant: 296).isActive = true
            field.heightAnchor.constraint(equalToConstant: field === metrics ? 78 : 54).isActive = true
            field.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            stack.addArrangedSubview(field)
        }
        for control: NSControl in [scenario, model, wardrobe, people, scrub, play, step, reset, speed, camera,
                                   light, angle, overlay] {
            control.target = self
            control.action = #selector(changed(_:))
        }
        refresh()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("No storyboard") }

    @objc private func changed(_ control: NSControl) {
        switch control {
        case scenario: send?(.scenario(CharacterLabScenario.allCases[scenario.indexOfSelectedItem]))
        case model: send?(.model(model.indexOfSelectedItem))
        case wardrobe: send?(.wardrobe)
        case people: send?(.population(State.counts[people.indexOfSelectedItem]))
        case scrub: send?(.seek(Int(scrub.doubleValue.rounded())))
        case play: send?(.play)
        case step: send?(.step)
        case reset: send?(.reset)
        case speed: send?(.speed(speed.indexOfSelectedItem))
        case camera: send?(.camera(camera.indexOfSelectedItem))
        case light: send?(.light(CharacterLabLight.allCases[light.indexOfSelectedItem]))
        case angle: send?(.orbit(angle.floatValue))
        case overlay: send?(.overlay)
        default: return
        }
    }

    func refresh(error: String? = nil) {
        scenario.selectItem(withTitle: state.scenario.label)
        model.selectItem(withTitle: state.hero.model.name)
        model.isEnabled = state.codes.count > 1
        wardrobe.isEnabled = state.canChangeWardrobe
        wardrobe.title = !wardrobe.isEnabled ? "One outfit available" : state.alternate ? "Use original" : "Use alternate"
        people.isEnabled = state.scenario == .population
        people.selectItem(at: State.counts.firstIndex(of: state.session.count) ?? 0)
        speed.selectItem(at: state.speed)
        light.selectItem(withTitle: state.light.rawValue.capitalized)
        if camera.numberOfItems != state.cameraCount {
            camera.removeAllItems()
            camera.addItems(withTitles: Array(State.cameras.prefix(state.cameraCount)))
        }
        camera.isEnabled = state.cameraCount > 1
        camera.selectItem(at: state.camera)
        overlay.isEnabled = state.session.count == 1
        overlay.state = overlay.isEnabled && state.overlay ? .on : .off
        angle.floatValue = state.yaw
        status.textColor = error == nil ? .secondaryLabelColor : .labelColor
        status.stringValue = error ?? (state.session.count > 1
            ? "Group camera active. Select a solo scenario for close-ups and joint markers."
            : "Space plays or pauses. Period steps. Arrow keys change subject and orbit. P face · H hand · L light.")
        updateFrame()
    }

    func updateFrame() {
        play.title = state.paused ? (state.scenario.endsAtRest && state.tick == 95 ? "Replay" : "Play") : "Pause"
        let scene = state.session
        frameLabel.stringValue = String(format: "Frame %02d / 95     %.2f s     24 fps", state.tick, Double(state.tick) / 24)
        scrub.integerValue = state.tick
        let gpu = scene.lastGPU.map { String(format: "%.2f ms", $0) } ?? "unavailable"
        let memory = Double(scene.ledger.snapshot.currentEstimatedByteCount) / 1_048_576
        var lines = [
            String(format: "Pose CPU %.2f ms   GPU %@", scene.lastCPU, gpu),
            String(format: "%d draws   %.1f MiB ledger", scene.lastDraws, memory),
            String(format: "%.1f cm   %d joints   %d subjects", state.hero.model.height * state.hero.heightScale, state.hero.model.joints.count, scene.count)
        ]
        if state.scenario == .population {
            lines.append(scene.tiers.keys.sorted().map { "\($0) \(scene.tiers[$0] ?? 0)" }.joined(separator: "  "))
        } else if [.anatomy, .movement, .interaction, .recovery].contains(state.scenario) {
            let feet = [7, 17].compactMap { i -> String? in
                guard (try? state.hero.model.motorPlant(state.tick, ankle: i, scenario: state.scenario))?.planted == true
                else { return nil }
                return i == 7 ? "left" : "right"
            }
            var line = "Stance " + (feet.isEmpty ? "airborne" : feet.joined(separator: " + "))
            if state.scenario == .interaction && (30...62).contains(state.tick) { line += "   Palm hold" }
            lines.append(line)
        }
        metrics.stringValue = lines.joined(separator: "\n")
    }
}

extension CharacterLabInspector {
    /// Inspect this panel's own backing store without ordering a window,
    /// activating the app or recording any part of the user's desktop.
    static func verifyLayout(_ state: State, directory: URL) throws {
        _ = NSApplication.shared
        let panel = CharacterLabInspector(state: state)
        let window = NSPanel(contentRect: panel.bounds, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = panel
        panel.layoutSubtreeIfNeeded()
        for item in [panel.scenario, panel.model, panel.play, panel.scrub, panel.overlay, panel.status] as [NSView] {
            let rect = item.convert(item.bounds, to: panel)
            guard !rect.isEmpty, panel.bounds.contains(rect) else { throw State.Failure.invalidCapture }
        }
        guard let bitmap = panel.bitmapImageRepForCachingDisplay(in: panel.bounds) else {
            throw State.Failure.invalidCapture
        }
        panel.cacheDisplay(in: panel.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]),
              !window.isVisible else { throw State.Failure.invalidCapture }
        let name = "inspector-" + state.scenario.rawValue + ".png"
        try png.write(to: directory.appendingPathComponent(name), options: .withoutOverwriting)
    }
}
