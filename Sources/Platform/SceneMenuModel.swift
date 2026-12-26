import AegisCore

/// Stable-ID menu state for the existing native overlay. A game owns actions,
/// localized labels and input mapping; keyboard/controller and pointer paths
/// resolve to the same enabled item identifier. No renderer/input ownership.
public struct SceneMenuModel: Sendable {
    public struct Item: Equatable, Sendable {
        public let id: UInt64
        public let label: String
        public let enabled: Bool

        public init(id: UInt64, label: String, enabled: Bool = true) {
            self.id = id
            self.label = label
            self.enabled = enabled
        }
    }

    public struct Page: Sendable {
        public let id: UInt64
        public let heading: String
        public let items: [Item]
        public let readingDirection: CaptionCatalog.ReadingDirection

        public init?(id: UInt64, heading: String, items: [Item],
                     readingDirection: CaptionCatalog.ReadingDirection = .leftToRight) {
            guard id != 0, (1...12).contains(items.count) else { return nil }
            let ids = items.map(\.id)
            guard !ids.contains(0), Set(ids).count == ids.count,
                  SceneOverlayContent(heading: heading, items: items.map(\.label),
                                      selection: items.firstIndex(where: { $0.enabled }),
                                      disabledItems: Self.disabledIndices(items), itemIDs: ids, menuPageID: id) != nil
            else { return nil }
            self.id = id
            self.heading = heading
            self.items = items
            self.readingDirection = readingDirection
        }

        fileprivate static func disabledIndices(_ items: [Item]) -> Set<Int> {
            Set(items.indices.filter { !items[$0].enabled })
        }
    }

    private struct Entry: Sendable {
        var page: Page
        var selection: UInt64?
    }

    private var stack: [Entry] = []
    public init() {}
    public var depth: Int { stack.count }
    public var selectedID: UInt64? { stack.last?.selection }
    public var currentPageID: UInt64? { stack.last?.page.id }

    /// Explicit selection must exist and be enabled. Otherwise select the
    /// first enabled row or keep an all-disabled menu with no selection.
    @discardableResult
    public mutating func enter(_ page: Page, selecting id: UInt64? = nil) -> Bool {
        guard stack.count < 8, !stack.contains(where: { $0.page.id == page.id }) else { return false }
        if let id, !page.items.contains(where: { $0.id == id && $0.enabled }) { return false }
        stack.append(Entry(page: page, selection: id ?? page.items.first(where: { $0.enabled })?.id))
        return true
    }

    /// A relabel, reorder or availability update must keep the current page
    /// identity. Preserve focus by action ID, not by the old row index.
    @discardableResult
    public mutating func replaceCurrent(with page: Page) -> Bool {
        guard stack.last?.page.id == page.id else { return false }
        return replaceOpenPage(with: page)
    }

    /// Refresh an already open ancestor while a submenu is visible, for
    /// example when a controller disconnects or the locale changes. The
    /// current submenu stays focused; returning cannot reactivate a stale row.
    @discardableResult
    public mutating func replaceOpenPage(with page: Page) -> Bool {
        guard let index = stack.firstIndex(where: { $0.page.id == page.id }) else { return false }
        let selection = stack[index].selection
        let preserved = page.items.first(where: { $0.enabled && $0.id == selection })?.id
        stack[index] = Entry(page: page, selection: preserved ?? page.items.first(where: { $0.enabled })?.id)
        return true
    }

    public mutating func back() { _ = stack.popLast() }
    public mutating func close() { stack.removeAll(keepingCapacity: true) }

    @discardableResult
    public mutating func select(_ id: UInt64) -> Bool {
        guard let page = stack.last?.page, page.items.contains(where: { $0.id == id && $0.enabled })
        else { return false }
        stack[stack.count - 1].selection = id
        return true
    }

    public mutating func move(forward: Bool) {
        guard let current = stack.last,
              let selected = current.page.items.firstIndex(where: { $0.id == current.selection }) else { return }
        let count = current.page.items.count
        // A page has at most 12 entries. Disabled rows are never focused.
        for offset in 1...count {
            let index = (selected + (forward ? offset : count - offset)) % count
            if current.page.items[index].enabled {
                _ = select(current.page.items[index].id)
                return
            }
        }
    }

    /// Revalidate a pointer activation against the currently visible page.
    /// Stable IDs may be reused in different pages, so the caller also supplies
    /// the page ID associated with the presented content.
    public func activation(pageID: UInt64, itemID: UInt64) -> UInt64? {
        guard let page = stack.last?.page, page.id == pageID,
              page.items.contains(where: { $0.id == itemID && $0.enabled }) else { return nil }
        return itemID
    }

    /// Both dynamic and static rows render through the existing AppKit overlay.
    public func content(hint: String = "", caption: String = "", textScale: Double = 1,
                        highContrast: Bool = false,
                        captionDirection: CaptionCatalog.ReadingDirection? = nil) -> SceneOverlayContent? {
        guard let current = stack.last else { return nil }
        let rows = current.page.items
        return SceneOverlayContent(heading: current.page.heading, items: rows.map(\.label),
            selection: rows.firstIndex(where: { $0.id == current.selection }),
            hint: hint, caption: caption, textScale: textScale, highContrast: highContrast,
            disabledItems: Page.disabledIndices(rows), itemIDs: rows.map(\.id), menuPageID: current.page.id,
            readingDirection: current.page.readingDirection, captionDirection: captionDirection)
    }
}
