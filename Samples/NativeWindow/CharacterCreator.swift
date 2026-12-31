import AppKit
import UniformTypeIdentifiers

/// The studio keeps the live camera between the existing scene inspector
/// and this editing panel. Integer values are also editable without a pointer.
@MainActor
final class CharacterCreator: NSView {
    typealias State = CharacterLabInspectorState
    typealias Trait = CharacterDesign.Trait
    typealias Group = CharacterDesign.Group
    typealias Point = CharacterDesign.Point
    var send: ((State.Action) -> Void)?
    var snapshot: (() throws -> Data)?
    private let state: State
    private let nextSeed: () -> UInt64
    private var saved: CharacterDesign.Project
    private let casting: CharacterCastPanel
    private let person = NSButton(title: "New person", target: nil, action: nil)
    private let keep = NSButton(checkboxWithTitle: "Keep group", target: nil, action: nil)
    private let heading = NSTextField(labelWithString: "")
    private var pins = [Trait: NSButton]()
    private var showingCast = false
    private let sections = NSSegmentedControl(labels: ["Face", "Points", "Body", "Style", "Cast"],
                                              trackingMode: .selectOne, target: nil, action: nil)
    private let region = NSPopUpButton()
    private let preset = NSPopUpButton()
    private let point = NSPopUpButton()
    private let symmetry = NSButton(checkboxWithTitle: "Mirror paired points", target: nil, action: nil)
    private let undo = NSButton(title: "Undo", target: nil, action: nil)
    private let redo = NSButton(title: "Redo", target: nil, action: nil)
    private let compare = NSButton(title: "Show original", target: nil, action: nil)
    private let sectionReset = NSButton(title: "Reset group", target: nil, action: nil)
    private let reset = NSButton(title: "Reset all", target: nil, action: nil)
    private let variation = NSButton(title: "New face", target: nil, action: nil)
    private let save = NSButton(title: "Save As…", target: nil, action: nil)
    private let open = NSButton(title: "Open…", target: nil, action: nil)
    private let export = NSButton(title: "Save PNG…", target: nil, action: nil)
    private let message = NSTextField(wrappingLabelWithString: "")
    private let title = NSTextField(labelWithString: "Character creator")
    private let count = NSTextField(labelWithString: "")
    private final class Form: NSView { override var isFlipped: Bool { true } }
    private let rows = Form()
    private var current: Group?
    private var fields: [(String, Int?, Slider, NSTextField)] = []
    private static let regions: [Group] = [.shape, .eyes, .nose, .mouth]
    static let width: CGFloat = 364
    override var isFlipped: Bool { true }

    private final class Slider: NSSlider {
        var dispatch: ((State.Action) -> Void)?
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                integerValue = 0
                sendAction(action, to: target)
                return
            }
            dispatch?(.beginEdit)
            super.mouseDown(with: event)
            dispatch?(.finishEdit)
        }
    }

    var dirty: Bool {
        state.design.values != saved.settings || state.hero.pack.sha256 != saved.source || state.alternate != saved.alternate
    }

    init(state: State, nextSeed: @escaping () -> UInt64 = { .random(in: .min ... .max) }) {
        self.state = state
        self.nextSeed = nextSeed
        saved = state.project
        casting = CharacterCastPanel(state: state, seed: nextSeed())
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: 734))
        title.font = .systemFont(ofSize: 20, weight: .semibold)
        title.frame = NSRect(x: 18, y: 16, width: 232, height: 28)
        addSubview(title)
        count.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        count.textColor = .secondaryLabelColor
        count.alignment = .right
        count.frame = NSRect(x: 244, y: 23, width: 100, height: 19)
        addSubview(count)
        func control(_ item: NSControl, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ label: String? = nil) {
            item.frame = NSRect(x: x, y: y, width: w, height: 30)
            item.target = self
            item.action = #selector(activate(_:))
            if let label { item.setAccessibilityLabel(label) }
            addSubview(item)
        }
        func separator(_ y: CGFloat) {
            let rule = NSBox(frame: NSRect(x: 18, y: y, width: 328, height: 1))
            rule.boxType = .separator
            addSubview(rule)
        }
        preset.addItems(withTitles: ["Templates"] + CharacterDesign.Template.allCases.map(\.rawValue))
        preset.autoenablesItems = false
        variation.toolTip = "Vary unlocked face traits. Keep your point edits, body and colors."
        person.toolTip = "Generate the next actor using your locks and sculpt points. Set the seed and first ID in Cast."
        person.bezelColor = .controlAccentColor
        control(person, 13, 51, 119)
        control(variation, 132, 51, 95)
        control(preset, 226, 51, 124, "Apply a face template")
        separator(92)
        sections.segmentDistribution = .fillEqually
        control(sections, 16, 106, 332, "Edit region")
        region.addItems(withTitles: Self.regions.map(\.rawValue))
        point.addItems(withTitles: Point.allCases.map(\.label))
        control(region, 14, 143, 202, "Facial features")
        keep.allowsMixedState = true
        control(keep, 226, 143, 122)
        heading.frame = NSRect(x: 19, y: 149, width: 188, height: 21)
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        addSubview(heading)
        control(point, 14, 146, 160, "Sculpt point")
        control(symmetry, 179, 146, 175)
        rows.frame = bounds
        addSubview(rows, positioned: .below, relativeTo: nil)
        casting.redraw = { [weak self] in self?.refresh() }
        casting.report = { [weak self] text, error in
            self?.message.stringValue = text
            self?.message.textColor = error ? .systemOrange : .secondaryLabelColor
        }
        casting.choose = { [weak self] person in
            guard let self else { return }
            guard self.prepareSolo() else { return }
            self.send?(.select(person))
        }
        addSubview(casting)
        separator(552)
        control(undo, 13, 563, 84)
        control(redo, 97, 563, 84)
        control(compare, 183, 563, 168)
        control(sectionReset, 13, 598, 168)
        control(reset, 183, 598, 168)
        control(open, 13, 642, 93)
        control(save, 106, 642, 117)
        control(export, 223, 642, 128)
        message.frame = NSRect(x: 19, y: 682, width: 326, height: 48)
        message.font = .systemFont(ofSize: 12)
        addSubview(message)
        refresh()
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("No storyboard") }

    private func prepareSolo() -> Bool {
        if state.session.count == 1 && state.group != .points { return true }
        let prior = state.hero.pack.sha256
        send?(.group(.shape))
        guard state.session.count == 1, state.group == .shape, state.hero.pack.sha256 == prior else {
            refresh(error: "Couldn’t load the same solo model. Check its pack and try again.")
            return false
        }
        return true
    }

    @discardableResult
    func stopCasting(before action: State.Action? = nil) -> Bool {
        guard casting.busy else { return false }
        switch action {
        case .model, .next, .wardrobe, .restore, .scenario, .population, .group, nil:
            casting.stop()
            return true
        default: return false
        }
    }

    func refresh(error: String? = nil) {
        casting.refresh()
        casting.isHidden = !showingCast
        rows.isHidden = showingCast
        let group = state.group
        let sculpt = group == .points
        let face = Self.regions.firstIndex(of: group)
        sections.selectedSegment = showingCast ? 4 : face != nil ? 0 : sculpt ? 1 : group == .body ? 2 : 3
        if let face { region.selectItem(at: face) }
        region.isHidden = showingCast || face == nil
        point.isHidden = showingCast || !sculpt
        symmetry.isHidden = showingCast || !sculpt
        keep.isHidden = showingCast || sculpt
        keep.isEnabled = !state.comparing
        heading.isHidden = showingCast || sculpt || face != nil
        heading.stringValue = group.rawValue
        symmetry.state = state.mirror ? .on : .off
        symmetry.isEnabled = state.point.twin != nil
        point.selectItem(withTitle: state.point.label)
        let controls = Trait.allCases.filter { $0.group == group && (state.hero.model.detailed || ($0 != .iris && $0 != .irisLight)) }
        if group != current || (sculpt && fields.first?.0 != state.point.key(0)) {
            current = group
            rows.subviews.forEach { $0.removeFromSuperview() }
            fields.removeAll()
            pins.removeAll()
            if sculpt {
                for (i, title) in ["Horizontal", "Vertical", "Depth"].enumerated() {
                    addRow(label: title, key: state.point.key(i), axis: i, y: 193 + CGFloat(i) * 44)
                }
                let help = NSTextField(wrappingLabelWithString:
                    "Drag a point on the face to move it. Shift-drag up or down for depth. Turn off Mirror to edit just one side.\n\nLeft and right refer to the character. Use the fields above for precise changes.")
                help.frame = NSRect(x: 20, y: 343, width: 314, height: 126)
                help.textColor = .secondaryLabelColor
                rows.addSubview(help)
            } else {
                for (i, t) in controls.enumerated() {
                    addRow(label: t.label, key: t.key, axis: nil, y: 181 + CGFloat(i) * (controls.count == 10 ? 36 : 41))
                }
            }
        }
        let traits = Set(pins.keys)
        keep.state = casting.locked.isDisjoint(with: traits) ? .off : traits.isSubset(of: casting.locked) ? .on : .mixed
        for (trait, pin) in pins {
            pin.state = casting.locked.contains(trait) ? .on : .off
            pin.isEnabled = !state.comparing
        }
        for (key, _, slider, field) in fields {
            let value = state.design[key]
            if slider.integerValue != value { slider.integerValue = value }
            if field.currentEditor() == nil { field.stringValue = String(value) }
            slider.isEnabled = !state.comparing
            field.isEnabled = !state.comparing
        }
        title.stringValue = state.actor.map { "Actor \($0.id)" } ?? "Character creator"
        title.font = .systemFont(ofSize: title.stringValue.count > 18 ? 14 : 20, weight: .semibold)
        title.toolTip = state.actor.map { "Actor \($0.id) · Seed \($0.seed)" }
        count.stringValue = state.comparing ? "Original" :
            state.actor.map { $0.design == state.design ? "Generated" : "Edited" } ?? "\(state.design.values.count) edits"
        sections.isEnabled = !casting.busy
        open.isEnabled = !casting.busy
        undo.isEnabled = state.canUndo && !state.comparing && !casting.busy
        redo.isEnabled = state.canRedo && !state.comparing && !casting.busy
        sectionReset.isEnabled = !state.comparing && !showingCast
        reset.isEnabled = (!state.design.neutral || state.actor != nil) && !state.comparing && !casting.busy
        compare.isEnabled = !state.design.neutral && !casting.busy
        compare.title = state.comparing ? "Return to edits" : "Show original"
        let available = CharacterCast.supported(detailed: state.hero.model.detailed).subtracting(casting.locked)
        person.isEnabled = !state.comparing && !casting.busy && !available.isEmpty
        variation.isEnabled = !state.comparing && !casting.busy && available.contains { Self.regions.contains($0.group) }
        preset.isEnabled = !state.comparing && !casting.busy
        export.isEnabled = !state.comparing
        message.textColor = error == nil ? .secondaryLabelColor : .systemOrange
        message.stringValue = error ?? (state.comparing ? "Showing the base. Return to edits to continue." :
            casting.busy ? "Rendering one person at a time. Stay in Cast or cancel to return to editing." :
            showingCast ? "Save As keeps this person. Export cast regenerates unlocked traits from the first ID shown." :
            sculpt && !state.showPoints ? "Select Points again to return to the face." :
            "Lock traits to keep them during generation. Type −100 to 100 or double-click a slider to reset it.")
        window?.isDocumentEdited = dirty
    }

    private func addRow(label: String, key: String, axis: Int?, y: CGFloat) {
        let caption = NSTextField(labelWithString: label)
        caption.frame = NSRect(x: 19, y: y+6, width: 113, height: 22)
        caption.font = .systemFont(ofSize: 13, weight: .medium)
        let slider = Slider(frame: NSRect(x: 130, y: y+2, width: axis == nil ? 130 : 159, height: 26))
        slider.minValue = -100
        slider.maxValue = 100
        slider.isContinuous = true
        slider.altIncrementValue = 1
        slider.dispatch = { [weak self] in self?.send?($0) }
        let input = NSTextField(frame: NSRect(x: 295, y: y+3, width: 50, height: 24))
        input.alignment = .center
        input.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        input.bezelStyle = .roundedBezel
        (input.cell as? NSTextFieldCell)?.sendsActionOnEndEditing = true
        let title = axis == nil ? label : state.point.label + " " + label
        slider.setAccessibilityLabel(title)
        input.setAccessibilityLabel(title + " value")
        if axis == nil, let trait = Trait.allCases.first(where: { $0.key == key }) {
            input.frame.origin.x = 265
            let pin = NSButton()
            pin.frame = NSRect(x: 319, y: y+2, width: 28, height: 26)
            pin.setButtonType(.toggle)
            pin.isBordered = false
            pin.imagePosition = .imageOnly
            pin.image = NSImage(systemSymbolName: "lock.open", accessibilityDescription: nil)
            pin.alternateImage = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil)
            pin.target = self
            pin.action = #selector(activate(_:))
            pin.setAccessibilityLabel("Keep " + label)
            pin.toolTip = "Keep " + label + " when generating people or faces."
            rows.addSubview(pin)
            pins[trait] = pin
        }
        for item: NSControl in [slider, input] {
            item.target = self
            item.action = #selector(adjust(_:))
            item.tag = fields.count
            rows.addSubview(item)
        }
        rows.addSubview(caption)
        fields.append((key, axis, slider, input))
    }

    @objc private func adjust(_ sender: NSControl) {
        guard fields.indices.contains(sender.tag) else { return }
        let (key, axis, slider, field) = fields[sender.tag]
        let amount = sender === slider ? Int(slider.doubleValue.rounded()) : Int(field.stringValue.trimmingCharacters(in: .whitespaces))
        guard let amount, (-100...100).contains(amount) else {
            field.stringValue = String(state.design[key])
            refresh(error: "Enter a whole number from −100 to 100.")
            return
        }
        var design = state.design
        if let axis { design.set(state.point, axis: axis, amount: amount, mirror: state.mirror) }
        else { design[key] = amount }
        if design != state.design { send?(.edit(design)) }
    }

    @objc private func activate(_ sender: NSControl) {
        // Commit the field editor before snapshots, history, or a save prompt.
        guard window?.makeFirstResponder(nil) != false else { return }
        var next = state.design
        switch sender {
        case sections:
            let index = sections.selectedSegment
            guard (0..<5).contains(index) else { return }
            if index == 4 {
                guard prepareSolo() else { return }
                showingCast = true
                refresh()
                return
            }
            showingCast = false
            send?(.group([Self.regions[max(0, region.indexOfSelectedItem)], .points, .body, .colors][index]))
        case person: casting.newPerson()
        case keep: casting.toggle(Set(pins.keys))
        case region: send?(.group(Self.regions[region.indexOfSelectedItem]))
        case point: send?(.point(Point.allCases[point.indexOfSelectedItem]))
        case symmetry: send?(.mirror)
        case undo: send?(.undo)
        case redo: send?(.redo)
        case compare: send?(.compare)
        case reset: send?(.clearDesign)
        case sectionReset: next.reset(state.group); send?(.edit(next))
        case variation, preset:
            let choice = preset.indexOfSelectedItem - 1
            if sender === variation {
                guard next.varyFace(seed: nextSeed(), actorID: 1) else {
                    refresh(error: "Couldn’t vary this face. Your edits are intact.")
                    return
                }
            } else {
                guard CharacterDesign.Template.allCases.indices.contains(choice) else { return }
                next.shape(CharacterDesign.Template.allCases[choice])
            }
            if sender === variation {
                for trait in casting.locked { next[trait.key] = state.design[trait.key] }
            }
            preset.selectItem(at: 0)
            showingCast = false
            guard prepareSolo() else { return }
            send?(.group(.shape))
            send?(.edit(next))
        case save: _ = saveFile(picture: false)
        case export: _ = saveFile(picture: true)
        case open:
            guard confirmDiscard() else { return }
            let dialog = NSOpenPanel()
            dialog.allowedContentTypes = [.json]
            dialog.canChooseDirectories = false
            dialog.allowsMultipleSelection = false
            guard dialog.runModal() == .OK, let url = dialog.url else { return }
            do {
                let project = try CharacterDesign.Project.read(url)
                try state.apply(.restore(project))
                saved = project
                send?(.finishEdit)
                message.stringValue = "Opened \(url.lastPathComponent)"
            } catch { refresh(error: "Couldn’t open that design. Check the version and source outfit. Your edits are intact.") }
        default:
            if let trait = pins.first(where: { $0.value === sender })?.key { casting.toggle([trait]) }
        }
    }

    func installMenus() {
        let root = NSMenu()
        func menu(_ title: String) -> NSMenu {
            let item = NSMenuItem()
            root.addItem(item)
            let submenu = NSMenu(title: title)
            item.submenu = submenu
            return submenu
        }
        let app = menu("Character Lab")
        app.addItem(withTitle: "Quit Character Lab", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let file = menu("File")
        let edit = menu("Edit")
        for (menu, button, key) in [(file, person, "n"), (file, open, "o"), (file, save, "s"), (file, export, "e"),
                                    (edit, undo, "z"), (edit, redo, "Z")] {
            let command = menu.addItem(withTitle: button.title, action: #selector(NSButton.performClick(_:)), keyEquivalent: key)
            command.target = button
        }
        file.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        NSApp.mainMenu = root
    }

    private func saveFile(picture: Bool) -> Bool {
        let dialog = NSSavePanel()
        dialog.allowedContentTypes = picture ? [.png] : [.json]
        dialog.nameFieldStringValue = state.hero.model.name + (picture ? ".png" : ".character.json")
        guard dialog.runModal() == .OK, let url = dialog.url else { return false }
        do {
            if picture {
                guard let snapshot else { throw State.Failure.invalidCapture }
                try snapshot().write(to: url, options: .atomic)
            } else {
                let project = state.project
                try project.write(url)
                saved = project
            }
            refresh()
            message.stringValue = "Saved \(url.lastPathComponent)"
            return true
        } catch {
            refresh(error: "Save failed. Try another folder. Your edits are intact.")
            return false
        }
    }

    func confirmDiscard() -> Bool {
        if stopCasting() { refresh(error: "Cast cancelled. No files were saved.") }
        guard dirty else { return true }
        let alert = NSAlert()
        alert.messageText = "Save this character before continuing?"
        alert.informativeText = "Unsaved changes to the character and outfit will be lost."
        alert.addButton(withTitle: "Save As…")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Discard")
        let result = alert.runModal()
        return result == .alertThirdButtonReturn || (result == .alertFirstButtonReturn && saveFile(picture: false))
    }
}

extension CharacterCreator {
    // A check may exercise the field editor and key equivalents, but must
    // never place its panel on the user's desktop.
    private final class CheckPanel: NSPanel {
        override func order(_ place: NSWindow.OrderingMode, relativeTo otherWindow: Int) {
            if place == .out { super.order(place, relativeTo: otherWindow) }
        }
    }

    // Operate the real AppKit controls in an unordered panel. No desktop access.
    static func exercisePanel(_ state: State, folder: URL?) throws {
        _ = NSApplication.shared
        let editor = CharacterCreator(state: state, nextSeed: { 0 })
        func failure(_ line: Int = #line) -> CharacterLabAsset.Failure {
            print("failed=creator control line=\(line)")
            return .invalidCapture
        }
        var rejected = false
        editor.send = { [weak editor] action in
            do { try state.apply(action); editor?.refresh() }
            catch {
                print("failed=editor action refused")
                rejected = true
            }
        }
        let window = CheckPanel(contentRect: editor.bounds, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = editor
        func check(_ name: String) throws {
            editor.layoutSubtreeIfNeeded()
            for (_, _, slider, field) in editor.fields where !editor.showingCast {
                let track = slider.convert(slider.bounds, to: editor)
                let entry = field.convert(field.bounds, to: editor)
                guard track.maxY < 552, track.minY > editor.sections.frame.maxY,
                      !track.intersects(entry), editor.bounds.contains(entry), slider.isEnabled,
                      !entry.intersects(editor.compare.frame) else { throw failure() }
            }
            guard !window.isVisible else { print("failed=panel ordered at \(name)"); throw failure() }
            guard !rejected else { throw failure() }
            // Verify layout and drawing even without a destination for PNGs.
            guard let bitmap = editor.bitmapImageRepForCachingDisplay(in: editor.bounds) else { throw failure() }
            editor.cacheDisplay(in: editor.bounds, to: bitmap)
            if let folder {
                guard let data = bitmap.representation(using: .png, properties: [:]) else { throw failure() }
                try data.write(to: folder.appendingPathComponent("editor-" + name + ".png"), options: .withoutOverwriting)
            }
        }
        try check("head")
        let (_, _, slider, field) = editor.fields[0]
        slider.doubleValue = 42
        slider.sendAction(slider.action, to: editor)
        guard state.design["width"] == 42, editor.dirty, field.stringValue == "42" else { throw failure() }
        field.stringValue = "101"
        field.sendAction(field.action, to: editor)
        guard state.design["width"] == 42, field.stringValue == "42" else { throw failure() }
        field.stringValue = "-35"
        field.sendAction(field.action, to: editor)
        guard state.design["width"] == -35 else { throw failure() }
        editor.undo.performClick(nil)
        guard state.design["width"] == 42 else { throw failure() }
        editor.redo.performClick(nil)
        guard state.design["width"] == -35 else { throw failure() }
        guard window.makeFirstResponder(field), let live = field.currentEditor() else { throw failure() }
        live.string = "23"
        editor.compare.performClick(nil)
        guard state.comparing, state.design["width"] == 23 else { throw failure() }
        editor.compare.performClick(nil)
        editor.reset.performClick(nil)
        guard state.design.neutral else { throw failure() }
        var custom = CharacterDesign()
        custom["waist"] = 23
        custom["dye"] = -42
        custom.set(.leftJaw, axis: 1, amount: 14, mirror: false)
        try state.apply(.edit(custom))
        editor.refresh()
        editor.variation.performClick(nil)
        let varied = state.design
        var kept = varied
        for group in regions { kept.reset(group) }
        var expected = custom
        guard !rejected, varied != custom, kept == custom, expected.varyFace(seed: 0, actorID: 1),
              varied == expected else { throw failure() }
        editor.undo.performClick(nil)
        guard state.design == custom else { throw failure() }
        editor.redo.performClick(nil)
        guard state.design == varied else { throw failure() }
        editor.reset.performClick(nil)
        guard state.design.neutral else { throw failure() }
        // Generate through the keyboard command, using a pending field
        // value and one explicit zero lock, then test undo as a single edit.
        guard let pin = editor.pins[.width], let zero = editor.pins[.jaw] else { throw failure() }
        pin.performClick(nil)
        zero.performClick(nil)
        guard editor.keep.state == .mixed, editor.casting.locked == [.width, .jaw] else { throw failure() }
        try state.apply(.edit(custom))
        editor.refresh()
        guard window.makeFirstResponder(field), let entry = field.currentEditor() else { throw failure() }
        entry.string = "37"
        let priorMenu = NSApp.mainMenu
        editor.installMenus()
        let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
                                    timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                    characters: "n", charactersIgnoringModifiers: "n", isARepeat: false, keyCode: 45)
        let handled = key.map { NSApp.mainMenu?.performKeyEquivalent(with: $0) == true } ?? false
        NSApp.mainMenu = priorMenu
        custom["width"] = 37
        let cast = try CharacterCast(seed: 0, first: 1, count: 1, locked: [.width, .jaw],
                                     base: custom, detailed: state.hero.model.detailed)
        guard handled, !rejected, state.design == cast.designs[0], state.design["width"] == 37,
              state.design["jaw"] == 0, state.design["leftJaw.y"] == 14 else { throw failure() }
        editor.undo.performClick(nil)
        guard state.design == custom, state.actor == nil else { throw failure() }
        editor.redo.performClick(nil)
        guard state.design == cast.designs[0], state.actor == cast.actor(at: 0),
              editor.title.stringValue == "Actor 1" else { throw failure() }
        editor.compare.performClick(nil)
        guard !editor.person.isEnabled, !pin.isEnabled else { throw failure() }
        editor.compare.performClick(nil)
        editor.keep.performClick(nil)
        guard editor.keep.state == .on else { throw failure() }
        try check("locks")
        editor.keep.performClick(nil)
        guard editor.casting.locked.isEmpty else { throw failure() }
        editor.sections.selectedSegment = 4
        editor.sections.sendAction(editor.sections.action, to: editor)
        guard editor.showingCast, !editor.casting.isHidden else { throw failure() }
        try editor.casting.exercise(folder: folder, preservesOrbit: {
            !editor.stopCasting(before: .orbit(0.1))
        }, inspect: { try check("cast") })
        editor.reset.performClick(nil)
        guard state.design.neutral, state.actor == nil, !rejected else { throw failure() }
        for segment in [2,3,1] {
            editor.sections.selectedSegment = segment
            editor.sections.sendAction(editor.sections.action, to: editor)
            try check(["face","points","body","style"][segment])
        }
        guard state.showPoints else { throw failure() }
        let guide = CharacterLabInspectorGuide(frame: NSRect(x: 0, y: 0, width: 500, height: 700))
        _ = try state.picture()
        guide.update(state)
        guard guide.points.count == Point.allCases.count,
              let tip = guide.points[.tip], guide.nearest(tip) == .tip else { throw failure() }
        try CharacterLabWindow.checkDrag(state: state)
        // Simulate a denied group change before the editor applies an actor.
        let send = editor.send
        let before = state.design
        var attempted = false
        editor.send = { action in
            if case .group = action { attempted = true; return }
            send?(action)
        }
        editor.person.performClick(nil)
        editor.send = send
        guard attempted, state.design == before, state.group == .points else { throw failure() }
        try state.apply(.group(.shape))
    }
}
