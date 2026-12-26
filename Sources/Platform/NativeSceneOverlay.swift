import AppKit
import AegisCore

/// The game supplies localized text, button actions and caption timing.
/// A menu has an explicit selection. An empty menu is a passive HUD.
public struct SceneOverlayContent: Equatable, Sendable {
    public let heading: String
    public let items: [String]
    public let selection: Int?
    public let disabledItems: Set<Int>
    public let itemIDs: [UInt64]?
    public let menuPageID: UInt64?
    public let hint: String
    public let caption: String
    public let textScale: Double
    public let highContrast: Bool
    public let readingDirection: CaptionCatalog.ReadingDirection
    public let captionDirection: CaptionCatalog.ReadingDirection

    public init?(heading: String, items: [String] = [], selection: Int? = nil,
                 hint: String = "", caption: String = "", textScale: Double = 1,
                 highContrast: Bool = false, disabledItems: Set<Int> = [],
                 itemIDs: [UInt64]? = nil, menuPageID: UInt64? = nil,
                 readingDirection: CaptionCatalog.ReadingDirection = .leftToRight,
                 captionDirection: CaptionCatalog.ReadingDirection? = nil) {
        func fits(_ string: String, _ limit: Int) -> Bool {
            string.utf8.prefix(limit + 1).count <= limit
        }
        guard items.count <= 12, disabledItems.count <= items.count,
              disabledItems.allSatisfy(items.indices.contains),
              selection.map({ items.indices.contains($0) && !disabledItems.contains($0) })
                ?? items.indices.allSatisfy(disabledItems.contains),
              itemIDs.map({ $0.count == items.count && !$0.contains(0) && Set($0).count == $0.count }) ?? true,
              menuPageID.map({ $0 != 0 && itemIDs != nil && !items.isEmpty }) ?? true,
              textScale.isFinite, (1...1.5).contains(textScale),
              !heading.isEmpty, fits(heading, 128), fits(hint, 256), fits(caption, 256),
              items.allSatisfy({ !$0.isEmpty && fits($0, 192) }) else { return nil }
        self.heading = heading
        self.items = items
        self.selection = selection
        self.disabledItems = disabledItems
        self.itemIDs = itemIDs
        self.menuPageID = menuPageID
        self.hint = hint
        self.caption = caption
        self.textScale = textScale
        self.highContrast = highContrast
        self.readingDirection = readingDirection
        self.captionDirection = captionDirection ?? readingDirection
    }
}

/// Value-owned navigation. Entering a submenu preserves the initiating selection.
/// Keyboard, controller and pointer actions use the same indices.
public struct SceneMenuNavigation: Sendable {
    private var pages: [(count: Int, selection: Int)] = []
    public init() {}
    public var selection: Int? { pages.last?.selection }
    public var depth: Int { pages.count }

    @discardableResult
    public mutating func enter(count: Int, selecting index: Int = 0) -> Bool {
        guard pages.count < 8, (1...12).contains(count), (0..<count).contains(index) else { return false }
        pages.append((count, index))
        return true
    }

    public mutating func back() { _ = pages.popLast() }
    public mutating func close() { pages.removeAll(keepingCapacity: true) }

    @discardableResult
    public mutating func select(_ index: Int) -> Bool {
        guard let page = pages.last, (0..<page.count).contains(index) else { return false }
        pages[pages.count - 1].selection = index
        return true
    }

    public mutating func move(forward: Bool) {
        guard let page = pages.last else { return }
        select((page.selection + (forward ? 1 : page.count - 1)) % page.count)
    }
}

/// Opt-in AppKit overlay for the snapshot host. The view never takes key focus
/// away from the game's action adapter. Layout changes snap without animation.
@MainActor
public final class NativeSceneOverlay {
    private let surface = OverlaySurface()
    public init() {}
    public var onActivate: ((Int) -> Void)? {
        get { surface.onActivate }
        set { surface.onActivate = newValue }
    }

    /// Prefer stable game-owned row IDs for dynamic menus. Legacy index
    /// activation remains available when no matching ID handler is installed.
    public var onActivateItemID: ((UInt64) -> Void)? {
        get { surface.onActivateItemID }
        set { surface.onActivateItemID = newValue }
    }

    public func present(_ content: SceneOverlayContent?) {
        guard content != surface.content else { return }
        surface.content = content
        surface.isHidden = content == nil
        surface.needsLayout = true
    }

    /// Page through overflow without moving the logical menu selection.
    /// Bind to keyboard or controller actions independently of next/previous item.
    @discardableResult
    public func scroll(forward: Bool) -> Bool {
        surface.layoutSubtreeIfNeeded()
        let clip = surface.scroll.contentView
        guard !surface.isHidden, !surface.scroll.isHidden, clip.bounds.height > 0 else { return false }
        let limit = max(0, surface.document.bounds.height - clip.bounds.height)
        let delta = max(1, clip.bounds.height - 40) * (forward ? 1 : -1)
        let y = max(0, min(limit, clip.bounds.minY + delta))
        guard y != clip.bounds.minY else { return false }
        clip.scroll(to: NSPoint(x: 0, y: y))
        surface.scroll.reflectScrolledClipView(clip)
        return true
    }

    func install(on parent: NSView) {
        surface.removeFromSuperview()
        surface.frame = parent.bounds
        surface.autoresizingMask = [.width, .height]
        surface.isHidden = surface.content == nil
        parent.addSubview(surface)
    }

    func detach() {
        surface.removeFromSuperview()
        present(nil)
        onActivate = nil
        onActivateItemID = nil
    }
}

@MainActor
private final class OverlayDocument: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class OverlayButton: NSButton {
    override var acceptsFirstResponder: Bool { false }
    override var needsPanelToBecomeKey: Bool { false }
    var label = NSAttributedString()
    var fill = NSColor.black
    override func draw(_ dirtyRect: NSRect) {
        fill.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
        label.draw(with: bounds.insetBy(dx: 12, dy: 9), options: [.usesLineFragmentOrigin, .usesFontLeading])
    }
}

@MainActor
private final class OverlaySurface: NSView {
    override var isFlipped: Bool { true }
    let scroll = NSScrollView()
    let document = OverlayDocument()
    var content: SceneOverlayContent?
    var onActivate: ((Int) -> Void)?
    var onActivateItemID: ((UInt64) -> Void)?
    private var laidOut: SceneOverlayContent?
    private var lastSize: NSSize = .zero

    init() {
        super.init(frame: .zero)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.documentView = document
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 14
        scroll.layer?.masksToBounds = true
        addSubview(scroll)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard content.map({ !$0.items.isEmpty }) == true || document.bounds.height > scroll.contentView.bounds.height else { return nil }
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }

    @objc private func activate(_ sender: NSButton) {
        guard sender.superview === document, let content, content == laidOut,
              content.items.indices.contains(sender.tag), !content.disabledItems.contains(sender.tag),
              sender.isEnabled else { return }
        if let ids = content.itemIDs, let onActivateItemID {
            onActivateItemID(ids[sender.tag])
        } else {
            onActivate?(sender.tag)
        }
    }

    override func layout() {
        super.layout()
        guard let content, bounds.width >= 160, bounds.height >= 96 else {
            scroll.isHidden = true
            return
        }
        scroll.isHidden = false
        guard content != laidOut || bounds.size != lastSize else { return }
        let preserveScroll = laidOut.map {
            $0.heading == content.heading && $0.items == content.items && $0.selection == content.selection
                && $0.itemIDs == content.itemIDs && $0.menuPageID == content.menuPageID
        } ?? false
        let previousScrollY = scroll.contentView.bounds.minY
        lastSize = bounds.size
        laidOut = content
        document.subviews.forEach { $0.removeFromSuperview() }
        let scale = CGFloat(content.textScale)
        let menu = !content.items.isEmpty
        let width = min(bounds.width - 32, (menu ? 430 : 350) * scale)
        let inner = width - 40
        let ink = NSColor(srgbRed: 0.035, green: 0.065, blue: 0.11, alpha: 1)
        let accent = NSColor(srgbRed: 0.46, green: 0.94, blue: 0.88, alpha: 1)
        let selected = content.highContrast ? NSColor.white : accent
        scroll.layer?.backgroundColor = (content.highContrast ? NSColor.black : ink).cgColor
        var top: CGFloat = 16
        func style(_ direction: CaptionCatalog.ReadingDirection) -> NSParagraphStyle {
            let paragraph = NSMutableParagraphStyle()
            paragraph.baseWritingDirection = direction == .rightToLeft ? .rightToLeft : .leftToRight
            paragraph.alignment = direction == .rightToLeft ? .right : .left
            paragraph.lineBreakMode = .byWordWrapping
            return paragraph
        }
        func text(_ value: String, size: CGFloat, weight: NSFont.Weight, color: NSColor,
                  direction: CaptionCatalog.ReadingDirection) {
            guard !value.isEmpty else { return }
            let label = NSTextField(wrappingLabelWithString: value)
            // Attributed text alone leaves the control's font at the AppKit default.
            let font = NSFont.systemFont(ofSize: size * scale, weight: weight)
            label.font = font
            label.attributedStringValue = NSAttributedString(string: value, attributes: [
                .font: font,
                .foregroundColor: color, .paragraphStyle: style(direction)
            ])
            label.alignment = direction == .rightToLeft ? .right : .left
            label.maximumNumberOfLines = 0
            label.lineBreakMode = .byWordWrapping
            label.preferredMaxLayoutWidth = inner
            let height = ceil(label.intrinsicContentSize.height)
            label.frame = NSRect(x: 20, y: top, width: inner, height: height)
            document.addSubview(label)
            top += height + 8
        }
        text(content.heading, size: menu ? 23 : 16, weight: .bold, color: .white, direction: content.readingDirection)
        text(content.hint, size: 14, weight: .medium, color: selected, direction: content.readingDirection)
        var focus = NSRect.zero
        for (index, title) in content.items.enumerated() {
            let current = index == content.selection
            let enabled = !content.disabledItems.contains(index)
            let row = OverlayButton()
            row.isBordered = false
            row.tag = index
            row.target = self
            row.action = #selector(activate(_:))
            row.isEnabled = enabled
            row.setAccessibilityLabel(title)
            row.setAccessibilitySelected(current)
            row.fill = current ? selected : NSColor(white: 0.16, alpha: 1)
            row.label = NSAttributedString(string: (current ? "›  " : "") + title, attributes: [
                .font: NSFont.systemFont(ofSize: 16 * scale, weight: .semibold),
                .paragraphStyle: style(content.readingDirection),
                .foregroundColor: current ? ink : (enabled ? NSColor.white : NSColor(white: 0.72, alpha: 1))
            ])
            let height = row.label.boundingRect(with: NSSize(width: inner - 24, height: 100_000),
                                                options: [.usesLineFragmentOrigin, .usesFontLeading]).height
            row.frame = NSRect(x: 20, y: top, width: inner, height: ceil(height) + 18)
            document.addSubview(row)
            if current { focus = row.frame }
            top = row.frame.maxY + 6
        }
        if !content.caption.isEmpty { top += 4 }
        text(content.caption, size: 15, weight: .regular, color: .white, direction: content.captionDirection)
        let height = min(bounds.height - 32, top + 10)
        scroll.frame = NSRect(x: menu ? floor((bounds.width - width) / 2) :
                                (content.readingDirection == .rightToLeft ? bounds.width - width - 16 : 16),
                              y: menu ? floor((bounds.height - height) / 2) : 16,
                              width: width, height: height)
        document.frame = NSRect(x: 0, y: 0, width: width, height: top + 10)
        if preserveScroll {
            let limit = max(0, document.bounds.height - scroll.contentView.bounds.height)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, min(limit, previousScrollY))))
            scroll.reflectScrolledClipView(scroll.contentView)
        } else {
            document.scrollToVisible(menu ? focus.insetBy(dx: 0, dy: -6) : NSRect(x: 0, y: 0, width: 1, height: 1))
        }
    }
}
