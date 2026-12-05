import AppKit
import PinnedSceneGame

@MainActor
final class ObjectiveOverlayView: NSView {
    private static let preferredWidth: CGFloat = 320
    private static let panelColor = NSColor(srgbRed: 16.0 / 255, green: 24.0 / 255, blue: 32.0 / 255, alpha: 1)
    private static let primaryTextColor = NSColor.white
    private static let secondaryTextColor = NSColor(srgbRed: 229.0 / 255, green: 234.0 / 255, blue: 240.0 / 255, alpha: 1)

    private let heading = NSTextField(labelWithString: "Objective")
    private let status = NSTextField(labelWithString: "In progress")
    private let detail = NSTextField(labelWithString: "")
    private let controls = [
        NSTextField(labelWithString: ""),
        NSTextField(labelWithString: ""),
        NSTextField(labelWithString: ""),
        NSTextField(labelWithString: "")
    ]
    private let stack = NSStackView()
    private var semanticLabel: String?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        wantsLayer = true
        layer?.backgroundColor = Self.panelColor.cgColor
        layer?.cornerRadius = 12
        layer?.borderWidth = 1
        layer?.borderColor = NSColor(srgbRed: 104.0 / 255, green: 121.0 / 255, blue: 139.0 / 255, alpha: 1).cgColor

        heading.font = .boldSystemFont(ofSize: 14)
        status.font = .boldSystemFont(ofSize: 15)
        detail.font = .systemFont(ofSize: 13)
        controls.forEach { $0.font = .systemFont(ofSize: 12) }
        [heading, status].forEach { $0.textColor = Self.primaryTextColor }
        detail.textColor = Self.secondaryTextColor
        controls.forEach { $0.textColor = Self.primaryTextColor }
        ([heading, status, detail] + controls).forEach { label in
            label.maximumNumberOfLines = 0
            label.lineBreakMode = .byWordWrapping
            label.cell?.wraps = true
            label.cell?.isScrollable = false
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.distribution = .fill
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        [heading, status, detail].forEach(stack.addArrangedSubview)
        controls.forEach(stack.addArrangedSubview)
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 13),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -13)
        ])

    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { semanticLabel }
    override func accessibilityChildren() -> [Any]? { [heading, status, detail] + controls }

    func apply(_ content: PanelChallengeOverlayContent) {
        heading.stringValue = content.headline
        status.stringValue = content.status
        detail.stringValue = content.detail
        for (label, hint) in zip(controls, content.controls) {
            label.stringValue = hint
        }
        semanticLabel = content.accessibilityLabel
    }

    func pin(to host: NSView) {
        translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(self)
        let preferred = widthAnchor.constraint(equalToConstant: Self.preferredWidth)
        preferred.priority = .defaultHigh
        let minimum = widthAnchor.constraint(greaterThanOrEqualToConstant: 220)
        minimum.priority = .defaultLow
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 18),
            topAnchor.constraint(equalTo: host.topAnchor, constant: 18),
            widthAnchor.constraint(lessThanOrEqualTo: host.widthAnchor, constant: -36),
            preferred,
            minimum
        ])
    }

    var minimumTextContrastRatio: Double {
        min(Self.contrast(Self.primaryTextColor, against: Self.panelColor),
            Self.contrast(Self.secondaryTextColor, against: Self.panelColor))
    }

    private static func contrast(_ foreground: NSColor, against background: NSColor) -> Double {
        func luminance(_ color: NSColor) -> Double {
            guard let rgb = color.usingColorSpace(.sRGB) else { return 0 }
            let red = Self.linearChannel(Double(rgb.redComponent))
            let green = Self.linearChannel(Double(rgb.greenComponent))
            let blue = Self.linearChannel(Double(rgb.blueComponent))
            return 0.2126 * red + 0.7152 * green + 0.0722 * blue
        }
        let foregroundLuminance = luminance(foreground)
        let backgroundLuminance = luminance(background)
        return (max(foregroundLuminance, backgroundLuminance) + 0.05)
            / (min(foregroundLuminance, backgroundLuminance) + 0.05)
    }

    private static func linearChannel(_ component: Double) -> Double {
        if component <= 0.04045 { return component / 12.92 }
        return pow((component + 0.055) / 1.055, 2.4)
    }
}

/// Finds the native host view after NativeStreetApp creates its window, then pins the
/// sample-owned panel over that view without changing the shared host or input mapping.
@MainActor
final class ObjectiveOverlayController: NSObject {
    private let title: String
    private let panel = ObjectiveOverlayView()
    private var currentContent: PanelChallengeOverlayContent
    private weak var attachedView: NSView?
    private var timer: Timer?

    init(windowTitle: String, initial: PanelChallengeState) {
        title = windowTitle
        currentContent = initial.overlayContent
        super.init()
        panel.apply(currentContent)
    }

    func update(_ state: PanelChallengeState) {
        let content = state.overlayContent
        guard content != currentContent else { return }
        currentContent = content
        panel.apply(content)
    }

    func start() {
        attachIfNeeded()
        timer = Timer.scheduledTimer(timeInterval: 0.1, target: self,
                                     selector: #selector(attachIfNeeded), userInfo: nil, repeats: true)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    @objc private func attachIfNeeded() {
        guard let host = NSApplication.shared.windows.first(where: { $0.title == title })?.contentView,
              attachedView !== host else { return }
        panel.removeFromSuperview()
        attachedView = host
        panel.pin(to: host)
        host.layoutSubtreeIfNeeded()
    }
}

struct ObjectiveOverlayLayoutReport: Encodable {
    struct Frame: Encodable {
        let width: Double
        let height: Double
        let leftMargin: Double
        let topMargin: Double
        let rightMargin: Double
    }

    let frames: [Frame]
    let minimumTextContrastRatio: Double
    let accessibilityElement: Bool
    let accessibilityGroup: Bool
    let accessibilityRole: String?
    let accessibilityLabel: String?
    let accessibilityChildren: Int
}

@MainActor
func objectiveOverlayLayoutCheck() throws -> ObjectiveOverlayLayoutReport {
    let content = PanelChallengeState().overlayContent
    let widths: [CGFloat] = [640, 1000, 360]
    var frames: [ObjectiveOverlayLayoutReport.Frame] = []
    var contrastRatio = 0.0
    var accessibilityGroup = false
    var accessLabel: String?
    var accessRole: String?
    var childCount = 0

    for width in widths {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 400))
        let panel = ObjectiveOverlayView(frame: .zero)
        panel.apply(content)
        panel.pin(to: host)
        host.layoutSubtreeIfNeeded()
        let frame = panel.frame
        let left = frame.minX
        let top = host.bounds.maxY - frame.maxY
        let right = host.bounds.maxX - frame.maxX
        guard frame.width > 0, frame.height > 0, left >= 17.9, top >= 17.9,
              right >= 17.9, frame.maxY <= host.bounds.maxY,
              panel.isAccessibilityElement(), panel.accessibilityLabel() == content.accessibilityLabel,
              panel.accessibilityRole() == .group,
              panel.accessibilityChildren()?.count == 7,
              panel.minimumTextContrastRatio >= 4.5 else {
            throw SceneError("Objective overlay layout, contrast, or accessibility check failed at width \(width)")
        }
        contrastRatio = panel.minimumTextContrastRatio
        accessibilityGroup = panel.accessibilityRole() == .group
        accessLabel = panel.accessibilityLabel()
        accessRole = String(describing: panel.accessibilityRole())
        childCount = panel.accessibilityChildren()?.count ?? 0
        frames.append(.init(width: Double(frame.width), height: Double(frame.height),
                            leftMargin: Double(left), topMargin: Double(top), rightMargin: Double(right)))
    }

    return ObjectiveOverlayLayoutReport(frames: frames, minimumTextContrastRatio: contrastRatio,
                                        accessibilityElement: true, accessibilityGroup: accessibilityGroup,
                                        accessibilityRole: accessRole,
                                        accessibilityLabel: accessLabel, accessibilityChildren: childCount)
}
