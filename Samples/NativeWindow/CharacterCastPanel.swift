import AppKit

/// Session tools. Locks affect sampling only. The V1 project always stores
/// the selected person's editable values, independent of the current recipe.
@MainActor
final class CharacterCastPanel: NSView, NSTextFieldDelegate {
    typealias Trait = CharacterDesign.Trait
    private let state: CharacterLabInspectorState
    let population = CharacterPopulationPanel()
    var redraw: (() -> Void)?
    var choose: ((CharacterCast.Actor) -> Void)?
    var report: ((String, Bool) -> Void)?
    private(set) var locked = Set<Trait>()
    private var supported: Set<Trait> { CharacterCast.supported(detailed: state.hero.model.detailed) }
    private let seed = NSTextField()
    private let first = NSTextField()
    private let counts = NSPopUpButton()
    private let range = NSTextField(labelWithString: "")
    private let sizes = [4, 8, 16, 32]
    private let clear = NSButton(title: "Unlock all", target: nil, action: nil)
    private let lock = NSButton(title: "Lock all", target: nil, action: nil)
    private let preview = NSButton(title: "Preview 4", target: nil, action: nil)
    private let previous = NSButton(title: "Previous", target: nil, action: nil)
    private let next = NSButton(title: "Next 4", target: nil, action: nil)
    private let save = NSButton(title: "Export cast…", target: nil, action: nil)
    private let cancel = NSButton(title: "Cancel", target: nil, action: nil)
    private let progress = NSProgressIndicator()
    private var regions = [NSButton]()
    private var tiles = [NSButton]()
    private var ids = [NSTextField]()
    private var sheet: CharacterCast?
    private var source = [UInt8]()
    private var pinned = CharacterDesign()
    private var completion: String?
    private var work: (() throws -> Bool)?
    private var job = UUID()
    var busy: Bool { work != nil }
    override var isFlipped: Bool { true }

    init(state: CharacterLabInspectorState, seed value: UInt64) {
        self.state = state
        super.init(frame: NSRect(x: 0, y: 136, width: 364, height: 412))
        func label(_ text: String, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat) -> NSTextField {
            let title = NSTextField(labelWithString: text)
            title.font = .systemFont(ofSize: 12, weight: .medium)
            title.textColor = .secondaryLabelColor
            title.frame = NSRect(x: x, y: y, width: width, height: 19)
            addSubview(title)
            return title
        }
        func control(_ item: NSControl, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat = 28) {
            item.frame = NSRect(x: x, y: y, width: w, height: h)
            item.target = self
            item.action = #selector(activate(_:))
            addSubview(item)
        }
        for (field, title, x) in [(seed, "World seed", 18.0), (first, "First actor ID", 186.0)] {
            _ = label(title, x, 1, 158)
            field.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            field.bezelStyle = .roundedBezel
            field.setAccessibilityLabel(title)
            field.delegate = self
            control(field, x, 21, 160, 25)
        }
        seed.stringValue = String(value)
        first.stringValue = "1"
        _ = label("Keep these traits", 18, 61, 126)
        control(lock, 154, 53, 90)
        control(clear, 244, 53, 106)
        for (i, group) in CharacterCast.Region.allCases.enumerated() {
            let title = state.hero.model.detailed && group == .skin ? "Age & skin" : group.rawValue
            let button = NSButton(checkboxWithTitle: title, target: nil, action: nil)
            button.allowsMixedState = true
            button.toolTip = "Keep these settings when generating a new character."
            button.setAccessibilityLabel("Keep " + title)
            button.tag = i
            control(button, 18 + 110 * CGFloat(i % 3), 86 + 25 * CGFloat(i / 3), 109, 23)
            regions.append(button)
        }
        control(previous, 13, 170, 105)
        control(preview, 118, 170, 126)
        control(next, 244, 170, 106)
        for i in 0..<4 {
            let tile = NSButton()
            tile.imageScaling = .scaleProportionallyUpOrDown
            tile.imagePosition = .imageOnly
            tile.bezelStyle = .regularSquare
            tile.tag = i
            tile.setAccessibilityLabel("Empty portrait")
            let x = 17 + 84 * CGFloat(i)
            control(tile, x, 205, 78, 109)
            tiles.append(tile)
            let name = label("—", x, 318, 78)
            name.alignment = .center
            name.lineBreakMode = .byTruncatingHead
            ids.append(name)
        }
        progress.style = .bar
        progress.isIndeterminate = false
        progress.frame = NSRect(x: 19, y: 338, width: 326, height: 8)
        addSubview(progress)
        counts.addItems(withTitles: sizes.map { "\($0) people" })
        counts.setAccessibilityLabel("Cast size")
        control(counts, 14, 351, 140, 29)
        control(save, 155, 351, 195)
        control(cancel, 155, 351, 195)
        range.frame = NSRect(x: 18, y: 386, width: 328, height: 20)
        range.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        range.textColor = .secondaryLabelColor
        addSubview(range)
        population.changed = { [weak self] in
            self?.invalidate()
            self?.redraw?()
        }
        refresh()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("No storyboard") }

    func toggle(_ traits: Set<Trait>) {
        let group = traits.intersection(supported)
        if group.isSubset(of: locked) { locked.subtract(group) }
        else { locked.formUnion(group) }
        invalidate()
        redraw?()
    }

    func refresh() {
        var template = state.design
        for trait in supported.subtracting(locked) { template[trait.key] = 0 }
        if source != state.hero.pack.sha256 || pinned != template {
            source = state.hero.pack.sha256
            pinned = template
            invalidate()
        }
        let enabled = !state.comparing && !busy
        let canGenerate = enabled && locked != supported
        lock.isEnabled = canGenerate
        clear.isEnabled = enabled && !locked.isEmpty
        for (item, region) in zip(regions, CharacterCast.Region.allCases) {
            let traits = region.traits.intersection(supported)
            item.isEnabled = enabled && !traits.isEmpty
            item.state = locked.isDisjoint(with: traits) ? .off : traits.isSubset(of: locked) ? .on : .mixed
        }
        for item in [seed, first, counts] as [NSControl] { item.isEnabled = enabled }
        preview.isEnabled = canGenerate
        previous.isEnabled = canGenerate && (CharacterCast.number(first.stringValue) ?? 0) > 4
        next.isEnabled = canGenerate && (CharacterCast.number(first.stringValue) ?? .max) <= .max - 7
        let span = UInt64(sizes[counts.indexOfSelectedItem] - 1)
        if let start = CharacterCast.number(first.stringValue), start > 0, start <= .max - span {
            range.stringValue = "Export IDs \(start)–\(start + span)"
            range.font = .monospacedDigitSystemFont(ofSize: range.stringValue.count > 38 ? 10 : 12, weight: .medium)
            save.isEnabled = canGenerate
        } else {
            range.stringValue = "Choose a valid first ID for this cast size."
            save.isEnabled = false
        }
        save.isHidden = busy
        cancel.isHidden = !busy
        progress.isHidden = !busy
        for (index, item) in tiles.enumerated() {
            item.isEnabled = canGenerate && sheet != nil
            if let sheet {
                let person = sheet.actor(at: index)
                let selected = state.actor == person
                let mark = selected ? (person.design == state.design ? "✓ " : "✎ ") : ""
                ids[index].textColor = selected ? .labelColor : .secondaryLabelColor
                ids[index].stringValue = mark + String(person.id)
            }
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        invalidate()
        refresh()
    }

    private func invalidate() {
        stop()
        sheet = nil
        for (tile, label) in zip(tiles, ids) {
            tile.image = nil
            tile.toolTip = nil
            tile.setAccessibilityLabel("Empty portrait")
            label.stringValue = "—"
        }
    }

    private func recipe(_ count: Int, offset: Int = 0) throws -> CharacterCast {
        guard let world = CharacterCast.number(seed.stringValue),
              let start = CharacterCast.number(first.stringValue), start != 0,
              offset >= 0 ? start <= .max - UInt64(offset) : start > UInt64(-offset)
        else { throw CharacterCast.Failure.invalidRange }
        let id = offset >= 0 ? start + UInt64(offset) : start - UInt64(-offset)
        let detailed = state.hero.model.detailed
        return try .init(seed: world, first: id, count: count, locked: locked,
                         base: state.design, model: state.hero.model, population: detailed ? try population.recipe() : nil)
    }

    func varyFace(_ design: inout CharacterDesign, seed sample: UInt64) -> Bool {
        if !state.hero.model.detailed { return design.varyFace(seed: sample, actorID: 1) }
        guard let world = CharacterCast.number(seed.stringValue), let profile = try? population.recipe() else { return false }
        // A single free slider can collide. Keep locked and non-facial
        // settings intact and try a bounded number of other samples.
        let initial = design
        for offset in 0..<4 {
            let id = max(1, max(1, sample) &+ UInt64(offset))
            guard let face = try? profile.faces(seed: world, first: id, count: 1).first else { return false }
            for t in supported.subtracting(locked) where [.shape, .eyes, .nose, .mouth, .planes].contains(t.group) {
                design[t.key] = face[t.key]
            }
            if design != initial { return true }
        }
        return false
    }

    /// The cursor advances only after a successful fit. It never wraps.
    func newPerson() {
        do {
            let cast = try recipe(1)
            let design = cast.designs[0]
            guard design != state.design else { throw CharacterCast.Failure.duplicate }
            if state.actor != nil || !state.design.neutral {
                try cast.population?.check([state.design, design], model: state.hero.model)
            }
            choose?(cast.actor(at: 0))
            guard state.design == design else { return }
            invalidate()
            first.stringValue = cast.first == .max ? "" : String(cast.first + 1)
            refresh()
            report?("Actor \(cast.first) · Seed \(cast.seed)\nSave As keeps this design and your edits.", false)
        } catch { explain(error) }
    }

    private func explain(_ error: Error) {
        let text: String
        switch error {
        case CharacterCast.Failure.invalidRange:
            text = "In Cast, enter a numeric seed and a positive first ID. Keep the full range within UInt64."
        case CharacterCast.Failure.invalidLocks:
            text = "Unlock at least one trait in Cast to vary this design."
        case CharacterCast.Failure.invalidPopulation:
            text = "In People, choose ages from 18 to 80 in order. Leave Family ID blank or use a positive whole number."
        case CharacterCast.Failure.similar:
            text = "These faces are too similar. Unlock more facial features or try a different seed."
        case CharacterCast.Failure.duplicate:
            text = "Designs match. Unlock more traits or change the first ID or seed in Cast."
        case CharacterCast.Failure.source:
            text = "The original .acl pack is missing or changed. Reopen the matching file first."
        case CharacterCast.Failure.cannotFit:
            text = "This selection couldn’t be fitted. Reduce the edits or choose another base."
        default:
            text = "Export failed. Choose a writable folder without an existing cast of this name."
        }
        report?(text, true)
    }

    @objc private func activate(_ sender: NSControl) {
        guard window?.makeFirstResponder(nil) != false else { return }
        if sender === cancel {
            stop()
            redraw?()
            report?("Cancelled. No cast was saved.", false)
            return
        }
        guard !busy, !state.comparing else { return }
        if sender === counts { refresh(); return }
        if sender === clear || sender === lock {
            locked = sender === lock ? supported : []
            invalidate()
            redraw?()
        } else if regions.contains(where: { $0 === sender }) {
            toggle(CharacterCast.Region.allCases[sender.tag].traits)
        } else if let index = tiles.firstIndex(where: { $0 === sender }), let sheet {
            let person = sheet.actor(at: index)
            choose?(person)
            if state.actor == person && state.design == person.design {
                report?("Actor \(sheet.first + UInt64(index)) · Seed \(sheet.seed)\nEdit any trait or save this design.", false)
            }
        } else if sender === save {
            let dialog = NSOpenPanel()
            dialog.prompt = "Export here"
            dialog.canChooseFiles = false
            dialog.canChooseDirectories = true
            dialog.canCreateDirectories = true
            dialog.allowsMultipleSelection = false
            guard dialog.runModal() == .OK, let folder = dialog.url else { return }
            export(to: folder)
        } else {
            show(offset: sender === previous ? -4 : sender === next ? 4 : 0)
        }
    }

    private func show(offset: Int) {
        do {
            let cast = try recipe(4, offset: offset)
            let workspace = try CharacterLabSession(portraitsOf: state.session)
            var thumbnails = [NSImage]()
            run(count: 4) { [weak self] index in
                guard let self else { return }
                try workspace.hero.apply(cast.designs[index])
                guard let image = try NSImage(data: workspace.picture()) else { throw CharacterCast.Failure.cannotFit }
                thumbnails.append(image)
                if index == 3 {
                    self.first.stringValue = String(cast.first)
                    self.sheet = cast
                    for (i, tile) in self.tiles.enumerated() {
                        tile.image = thumbnails[i]
                        let label = "Select actor \(cast.first + UInt64(i))"
                        tile.setAccessibilityLabel(label)
                        tile.toolTip = label
                    }
                    self.completion = "Choose a portrait to edit. Export starts at the first ID shown."
                }
            }
        } catch { explain(error) }
    }

    func export(to folder: URL) {
        do {
            let count = sizes[counts.indexOfSelectedItem]
            let cast = try recipe(count)
            let writer = try CharacterCastExport(cast: cast, state: state, folder: folder)
            run(count: count) { [weak self] index in
                try writer.append()
                if index == count - 1 {
                    let url = try writer.publish()
                    self?.completion = "Saved \(count) projects and portraits in \(url.lastPathComponent)."
                }
            }
        } catch { explain(error) }
    }

    // Return to AppKit between portraits. Dropping the closure releases
    // the extra renderer and any unpublished output before loading a model.
    private func run(count: Int, render: @escaping (Int) throws -> Void) {
        var index = 0
        completion = nil
        progress.doubleValue = 0
        progress.maxValue = Double(count)
        work = {
            try render(index)
            index += 1
            return index == count
        }
        redraw?()
        schedule(job)
    }

    func stop() {
        work = nil
        job = UUID()
    }

    private typealias Step = @MainActor @Sendable () -> Void
    private var checkSteps: [Step]?

    private func enqueue(_ step: @escaping Step) {
        if checkSteps != nil { checkSteps?.append(step) }
        else { DispatchQueue.main.async(execute: step) }
    }

    private func schedule(_ token: UUID) {
        enqueue { [weak self] in
            guard let self, self.job == token, let work = self.work else { return }
            do {
                let done = try autoreleasepool { try work() }
                self.progress.increment(by: 1)
                if done {
                    self.stop()
                    self.redraw?()
                    if let text = self.completion { self.report?(text, false) }
                } else { self.schedule(token) }
            } catch {
                self.stop()
                self.redraw?()
                self.explain(error)
            }
        }
    }
}

extension CharacterCastPanel {
    private enum Check: Error { case staging, cancel, page, restore, drain, preview, unavailable }

    /// Drive the real controls and renderer in the unordered editor check.
    func exercise(folder: URL?, preservesOrbit: () -> Bool, inspect: () throws -> Void) throws {
        func failure(_ line: Int = #line) -> CharacterLabAsset.Failure {
            print("failed=cast control line=\(line)")
            return .invalidCapture
        }
        // Drive only this panel’s queued work. Pumping the entire application
        // run loop here can service unrelated AppKit window-order events.
        checkSteps = []
        defer { stop(); checkSteps = nil }
        func finish() throws {
            for _ in 0..<6 {
                guard checkSteps?.isEmpty == false, let next = checkSteps?.removeFirst() else { break }
                next()
            }
            guard checkSteps?.isEmpty == true, !busy, cancel.isHidden, !save.isHidden else { throw Check.preview }
        }
        lock.performClick(nil)
        guard !preview.isEnabled, !save.isEnabled, locked == supported else { throw failure() }
        clear.performClick(nil)
        guard locked.isEmpty, preview.isEnabled else { throw failure() }
        let original = state.design
        let bytes = state.hero.renderer.logicalResourceByteCount
        let reference = try state.picture()
        let ledger = state.session.ledger.snapshot
        // A single free control can collide at adjacent IDs. The cursor
        // stays on the first unaccepted ID and never records a phantom edit.
        seed.stringValue = "130"
        first.stringValue = "1"
        try state.apply(.clearDesign)
        toggle(supported.subtracting([.warmth]))
        newPerson()
        let firstPerson = state.design
        guard firstPerson["warmth"] == -22, first.stringValue == "2" else { throw failure() }
        if state.hero.model.detailed {
            // A pigment-only change must not create a second generated
            // identity when all of the facial structure is locked.
            first.stringValue = "3"
            guard try recipe(1).designs[0] != firstPerson else { throw failure() }
            newPerson()
            guard state.design == firstPerson, first.stringValue == "3" else { throw failure() }
            first.stringValue = "2"
        }
        newPerson()
        guard state.design == firstPerson, first.stringValue == "2", let identity = state.actor else { throw failure() }
        // A drag through neutral is an intermediate sample, not Reset all.
        try state.apply(.beginEdit)
        try state.apply(.edit(.init()))
        var warm = CharacterDesign()
        warm["warmth"] = 10
        try state.apply(.edit(warm))
        try state.apply(.finishEdit)
        guard state.actor == identity else { throw failure() }
        try state.apply(.undo)
        guard state.design == firstPerson, state.actor == identity else { throw failure() }
        try state.apply(.redo)
        guard state.design == warm, state.actor == identity else { throw failure() }
        try state.apply(.undo)
        try state.apply(.undo)
        try state.apply(.undo)
        clear.performClick(nil)
        seed.stringValue = "0"
        guard state.design == original else { throw failure() }
        let region = CharacterCast.Region.allCases.firstIndex(of: .skin)!
        regions[region].performClick(nil)
        guard locked == CharacterCast.Region.skin.traits.intersection(supported) else { throw failure() }
        first.stringValue = "0"
        preview.performClick(nil)
        guard !busy, sheet == nil, state.design == original else { throw failure() }
        first.stringValue = "17"
        preview.performClick(nil)
        try finish()
        let expected = try recipe(4)
        guard sheet == expected, range.stringValue == "Export IDs 17–20", tiles.allSatisfy({ $0.image != nil && $0.isEnabled }),
              state.design == original, try state.picture() == reference else { throw failure() }
        tiles[2].performClick(nil)
        guard state.design == expected.designs[2], sheet == expected,
              state.actor == expected.actor(at: 2), state.design["skin"] == original["skin"], state.design["leftJaw.y"] == original["leftJaw.y"]
        else { throw failure() }
        try inspect()
        var handEdit = state.design
        handEdit["stature"] = 99
        try state.apply(.edit(handEdit))
        refresh()
        guard state.actor == expected.actor(at: 2), ids[2].stringValue == "✎ 19" else { throw failure() }
        try state.apply(.undo)
        refresh()
        guard state.design == expected.designs[2], ids[2].stringValue == "✓ 19" else { throw failure() }
        if let folder {
            let prior = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            export(to: folder)
            guard busy, preservesOrbit(), busy else { throw Check.unavailable }
            // The first actor is already queued. Cancel behind that render
            // and ahead of the next through the real AppKit dispatch path.
            enqueue { [weak self] in
                guard let self, self.busy else { return }
                self.cancel.sendAction(self.cancel.action, to: self.cancel.target)
            }
            try finish()
            guard progress.doubleValue == 1 else { throw Check.staging }
            guard try Set(FileManager.default.contentsOfDirectory(atPath: folder.path)) == Set(prior)
            else { throw Check.cancel }
        }
        next.performClick(nil)
        try finish()
        guard sheet?.first == 21, state.design == expected.designs[2] else { throw Check.page }
        previous.performClick(nil)
        try finish()
        let drained = state.session.ledger.snapshot
        guard sheet == expected, state.hero.renderer.logicalResourceByteCount == bytes else { throw Check.restore }
        guard drained.currentEstimatedByteCount == ledger.currentEstimatedByteCount,
              drained.liveLeaseCount == ledger.liveLeaseCount else {
            print("cast leases=\(ledger.liveLeaseCount),\(drained.liveLeaseCount) bytes=\(ledger.currentEstimatedByteCount),\(drained.currentEstimatedByteCount)")
            throw Check.drain
        }
        try state.checkRejectedRecook()
        clear.performClick(nil)
        guard sheet == nil, tiles.allSatisfy({ $0.image == nil && !$0.isEnabled }) else { throw failure() }
    }
}
