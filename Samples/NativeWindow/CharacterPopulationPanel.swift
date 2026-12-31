import AppKit

/// Values for a new cast. Never changes the selected actor behind an edit.
@MainActor
final class CharacterPopulationPanel: NSView, NSTextFieldDelegate {
    private typealias Region = CharacterPopulation.Region
    private let regions = NSPopUpButton()
    private let presets = NSPopUpButton()
    private let family = NSTextField()
    private let youngest = NSTextField()
    private let oldest = NSTextField()
    private let defaults = NSButton(title: "Reset", target: nil, action: nil)
    private var rows = [(slider: NSSlider, value: NSTextField)]()
    var changed: (() -> Void)?
    override var isFlipped: Bool { true }

    init() {
        super.init(frame: NSRect(x: 0, y: 136, width: 364, height: 412))
        func place(_ cell: NSControl, _ name: String, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat) {
            cell.frame = NSRect(x: x, y: y, width: w, height: 26)
            cell.target = self
            cell.action = #selector(update(_:))
            cell.setAccessibilityLabel(name)
            addSubview(cell)
        }
        func text(_ title: String, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ height: CGFloat = 20) {
            let label = NSTextField(wrappingLabelWithString: title)
            label.frame = NSRect(x: x, y: y, width: w, height: height)
            label.font = .systemFont(ofSize: 12, weight: height == 20 ? .medium : .regular)
            if height > 20 { label.textColor = .secondaryLabelColor }
            addSubview(label)
        }
        func field(_ item: NSTextField, _ title: String, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat) {
            item.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            item.bezelStyle = .roundedBezel
            item.delegate = self
            place(item, title, x, y, w)
        }
        text("Adult ages", 18, 6, 110)
        presets.addItems(withTitles: ["All adults", "18–29", "30–49", "50–64", "65–80", "Custom"])
        place(presets, "Age range", 14, 28, 157)
        field(youngest, "Youngest age", 183, 29, 66)
        text("to", 259, 34, 24)
        field(oldest, "Oldest age", 282, 29, 64)
        text("Family ID", 18, 67, 212)
        family.placeholderString = "Blank for unrelated people"
        field(family, "Optional family ID", 18, 89, 328)
        text("Clear this field for unrelated people. For relatives, use the same family ID and world seed.",
             18, 123, 328, 51)
        text("Regional style", 18, 179, 185)
        regions.addItems(withTitles: Region.allCases.map(\.label))
        place(regions, "Regional style", 14, 200, 220)
        place(defaults, "Reset population", 237, 200, 113)
        for (i, title) in ["Exposure", "Fabric hue", "Cut length"].enumerated() {
            let y = 236 + CGFloat(i) * 34
            text(title, 18, y+5, 97)
            let slider = NSSlider()
            slider.minValue = -100
            slider.maxValue = 100
            slider.altIncrementValue = 1
            place(slider, title, 117, y, 170)
            let value = NSTextField(labelWithString: "0")
            value.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            value.frame = NSRect(x: 291, y: y+5, width: 52, height: 22)
            value.alignment = .right
            addSubview(value)
            rows.append((slider, value))
        }
        text("A region nudges the range of looks. It does not set ancestry. Choose New person or preview a group in Cast. Locked values take priority.",
             18, 349, 328, 61)
        reset()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("No storyboard") }

    private var region: Region { Region.allCases[regions.indexOfSelectedItem] }
    private static let ranges = [(18, 80), (18, 29), (30, 49), (50, 64), (65, 80), (20, 65)]

    func recipe() throws -> CharacterPopulation {
        let id = CharacterCast.number(family.stringValue)
        guard let low = Int(youngest.stringValue), let high = Int(oldest.stringValue),
              id != nil || family.stringValue.isEmpty else { throw CharacterCast.Failure.invalidPopulation }
        return try CharacterPopulation(youngest: low, oldest: high, family: id, region: region,
            exposure: rows[0].slider.integerValue, palette: rows[1].slider.integerValue,
            length: rows[2].slider.integerValue)
    }

    private func reset() {
        family.stringValue = ""
        presets.selectItem(at: Self.ranges.count - 1)
        regions.selectItem(at: 0)
        update(presets)
        update(regions)
    }

    func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSTextField !== family { presets.selectItem(at: Self.ranges.count - 1) }
        changed?()
    }

    func exercise(inspect: () throws -> Void) throws {
        let failure = CharacterLabAsset.Failure.invalidCapture
        guard try recipe() == CharacterPopulation() else { throw failure }
        presets.selectItem(at: 4)
        presets.sendAction(presets.action, to: self)
        family.stringValue = "702"
        regions.selectItem(at: 2)
        regions.sendAction(regions.action, to: self)
        guard try recipe() == CharacterPopulation(youngest: 65, oldest: 80, family: 702, region: .highlands)
        else { throw failure }
        try inspect()
        rows[1].slider.integerValue = -26
        rows[1].slider.sendAction(rows[1].slider.action, to: self)
        guard try recipe() == CharacterPopulation(youngest: 65, oldest: 80, family: 702, region: .custom,
                                                  exposure: 12, palette: -26, length: 37)
        else { throw failure }
        youngest.stringValue = "81"
        guard (try? recipe()) == nil else { throw failure }
        defaults.performClick(nil)
        family.stringValue = "0"
        guard (try? recipe()) == nil else { throw failure }
        defaults.performClick(nil)
        guard try recipe() == CharacterPopulation() else { throw failure }
    }

    @objc private func update(_ sender: NSControl) {
        if sender === defaults { reset(); return }
        if sender === presets, Self.ranges.indices.contains(presets.indexOfSelectedItem) {
            let range = Self.ranges[presets.indexOfSelectedItem]
            youngest.stringValue = String(range.0)
            oldest.stringValue = String(range.1)
        } else if sender === regions {
            for (i,row) in rows.enumerated() { row.slider.integerValue = region.defaults[i] }
        } else if let slider = sender as? NSSlider {
            slider.doubleValue = slider.doubleValue.rounded()
            regions.selectItem(at: Region.allCases.count - 1)
        }
        for row in rows { row.value.stringValue = String(row.slider.integerValue) }
        changed?()
    }
}
