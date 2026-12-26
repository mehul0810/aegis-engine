import AppKit
@testable import AegisPlatform
import XCTest

@MainActor
final class NativeSceneOverlayTests: XCTestCase {
    private func fixture(_ content: SceneOverlayContent, size: NSSize = .init(width: 640, height: 400))
        -> (NativeSceneOverlay, NSView, NSScrollView, NSView) {
        _ = NSApplication.shared
        let overlay = NativeSceneOverlay()
        let parent = NSView(frame: NSRect(origin: .zero, size: size))
        overlay.present(content)
        overlay.install(on: parent)
        parent.layoutSubtreeIfNeeded()
        let surface = parent.subviews[0]
        surface.layoutSubtreeIfNeeded()
        let scroll = surface.subviews.compactMap { $0 as? NSScrollView }[0]
        return (overlay, parent, scroll, scroll.documentView!)
    }

    func testNavigationBoundsAndRestoringPreviousSelection() {
        var nav = SceneMenuNavigation()
        XCTAssertNil(nav.selection)
        XCTAssertFalse(nav.enter(count: 0))
        XCTAssertFalse(nav.enter(count: 13))
        XCTAssertTrue(nav.enter(count: 3, selecting: 2))
        nav.move(forward: true)
        XCTAssertEqual(nav.selection, 0)
        nav.move(forward: false)
        XCTAssertEqual(nav.selection, 2)
        XCTAssertFalse(nav.select(3))
        XCTAssertEqual(nav.selection, 2)
        XCTAssertTrue(nav.enter(count: 1))
        nav.back()
        XCTAssertEqual(nav.selection, 2)
        for _ in 1..<8 { XCTAssertTrue(nav.enter(count: 1)) }
        XCTAssertFalse(nav.enter(count: 1))
        nav.close()
        XCTAssertEqual(nav.depth, 0)
        XCTAssertNil(nav.selection)
    }

    func testHUDMirrorsWithExplicitDirectionAndIndependentFallbackCaption() throws {
        let content = try XCTUnwrap(SceneOverlayContent(heading: "إعدادات", hint: "اختر",
            caption: "English fallback", textScale: 1.5, readingDirection: .rightToLeft, captionDirection: .leftToRight))
        let (overlay, parent, scroll, document) = fixture(content)
        let labels = document.subviews.compactMap { $0 as? NSTextField }
        XCTAssertEqual(labels.map(\.alignment), [.right, .right, .left])
        let expected: [CGFloat] = [24, 21, 22.5]
        XCTAssertEqual(labels.compactMap { $0.font?.pointSize }, expected)
        XCTAssertEqual(labels.compactMap {
            ($0.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize
        }, expected)
        let directions = labels.compactMap {
            ($0.attributedStringValue.attribute(.paragraphStyle, at: 0, effectiveRange: nil)
                as? NSParagraphStyle)?.baseWritingDirection
        }
        XCTAssertEqual(directions, [.rightToLeft, .rightToLeft, .leftToRight])
        XCTAssertEqual(scroll.frame.maxX, parent.bounds.maxX - 16)
        overlay.present(SceneOverlayContent(heading: "Settings", caption: "English fallback"))
        parent.layoutSubtreeIfNeeded()
        parent.subviews[0].layoutSubtreeIfNeeded()
        XCTAssertEqual(scroll.frame.minX, 16)
    }

    func testContentBounds() {
        XCTAssertNil(SceneOverlayContent(heading: "", items: []))
        XCTAssertNil(SceneOverlayContent(heading: "Menu", items: ["a"], selection: nil))
        XCTAssertNil(SceneOverlayContent(heading: "Menu", items: ["a"], selection: 1))
        XCTAssertNil(SceneOverlayContent(heading: "HUD", textScale: .infinity))
        XCTAssertNil(SceneOverlayContent(heading: "Menu", items: Array(repeating: "a", count: 13), selection: 0))
        XCTAssertNil(SceneOverlayContent(heading: String(repeating: "é", count: 65)))
        XCTAssertNil(SceneOverlayContent(heading: "HUD", caption: String(repeating: "a", count: 257)))
        XCTAssertNil(SceneOverlayContent(heading: "Menu", items: [String(repeating: "x", count: 193)], selection: 0))
        XCTAssertNotNil(SceneOverlayContent(heading: "HUD"))
    }

    func testSelectionNativeButtonActionAndTeardown() throws {
        let content = try XCTUnwrap(SceneOverlayContent(heading: "Pause", items: ["Resume", "Options"], selection: 1,
                                                        hint: "Choose", caption: "Paused"))
        let (overlay, parent, _, document) = fixture(content)
        let buttons = document.subviews.compactMap { $0 as? NSButton }
        XCTAssertEqual(buttons.count, 2)
        XCTAssertEqual(buttons.map { $0.accessibilityLabel() }, ["Resume", "Options"])
        XCTAssertEqual(buttons.map { $0.isAccessibilitySelected() }, [false, true])
        var activated: [Int] = []
        overlay.onActivate = { activated.append($0) }
        buttons[0].performClick(nil)
        buttons[1].performClick(nil)
        XCTAssertEqual(activated, [0, 1])
        overlay.present(SceneOverlayContent(heading: "Updated", items: ["New"], selection: 0))
        buttons[1].performClick(nil)
        XCTAssertEqual(activated, [0, 1], "Stale button must not activate changed content")
        overlay.detach()
        XCTAssertTrue(parent.subviews.isEmpty)
        buttons[0].performClick(nil)
        XCTAssertEqual(activated, [0, 1])
    }

    func testResizeLongLabelsHighContrastAndOffscreenDrawing() throws {
        let long = String(repeating: "long localized menu item ", count: 7)
        let content = try XCTUnwrap(SceneOverlayContent(heading: "Settings", items: [long, "Continue"], selection: 0,
            hint: "Keyboard or controller", caption: "Captions remain visible", textScale: 1.5, highContrast: true))
        let (overlay, parent, scroll, document) = fixture(content)
        let buttons = document.subviews.compactMap { $0 as? NSButton }
        XCTAssertEqual(buttons.count, 2)
        XCTAssertGreaterThan(buttons[0].frame.height, buttons[1].frame.height)
        XCTAssertLessThanOrEqual(scroll.frame.maxX, parent.bounds.maxX)
        XCTAssertLessThanOrEqual(scroll.frame.maxY, parent.bounds.maxY)
        XCTAssertEqual(scroll.layer?.backgroundColor, NSColor.black.cgColor)
        parent.setFrameSize(NSSize(width: 320, height: 200))
        parent.layoutSubtreeIfNeeded()
        parent.subviews[0].layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(scroll.frame.maxX, 320)
        XCTAssertLessThanOrEqual(scroll.frame.maxY, 200)
        XCTAssertGreaterThan(document.bounds.height, scroll.contentView.bounds.height)
        for _ in 0..<32 { if !overlay.scroll(forward: false) { break } }
        XCTAssertEqual(scroll.contentView.bounds.minY, 0)
        XCTAssertTrue(overlay.scroll(forward: true))
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 0)
        for _ in 0..<32 { if !overlay.scroll(forward: true) { break } }
        XCTAssertFalse(overlay.scroll(forward: true))
        XCTAssertTrue(overlay.scroll(forward: false))
        XCTAssertEqual(buttons[0].isAccessibilitySelected(), true)
        let bitmap = try XCTUnwrap(parent.bitmapImageRepForCachingDisplay(in: parent.bounds))
        parent.cacheDisplay(in: parent.bounds, to: bitmap)
        XCTAssertEqual(bitmap.size, NSSize(width: 320, height: 200))
        XCTAssertGreaterThanOrEqual(bitmap.pixelsWide, 320)
        XCTAssertGreaterThanOrEqual(bitmap.pixelsHigh, 200)
    }

    func testPassiveHUDOnlyCapturesPointerWhenContentOverflows() throws {
        let small = try XCTUnwrap(SceneOverlayContent(heading: "HUD"))
        let (_, parent, scroll, _) = fixture(small, size: .init(width: 320, height: 200))
        let surface = parent.subviews[0]
        let point = NSPoint(x: scroll.frame.midX, y: scroll.frame.midY)
        XCTAssertNil(surface.hitTest(point))
        let long = try XCTUnwrap(SceneOverlayContent(heading: "HUD", hint: String(repeating: "information ", count: 20),
                                                      caption: String(repeating: "caption ", count: 25), textScale: 1.5))
        let (overflow, overflowingParent, overflowingScroll, document) = fixture(long, size: .init(width: 320, height: 200))
        let overflowingSurface = overflowingParent.subviews[0]
        XCTAssertGreaterThan(document.bounds.height, overflowingScroll.contentView.bounds.height)
        let overflowPoint = NSPoint(x: overflowingScroll.frame.midX, y: overflowingScroll.frame.midY)
        XCTAssertNotNil(overflowingSurface.hitTest(overflowPoint))
        XCTAssertTrue(overflow.scroll(forward: true))
    }

    func testCaptionUpdatesPreserveManualScrollAndSelectionChangesRevealRow() throws {
        let items = (0..<12).map { "Item \($0)" }
        let initial = try XCTUnwrap(SceneOverlayContent(heading: "Menu", items: items, selection: 0))
        let (overlay, parent, scroll, document) = fixture(initial, size: .init(width: 320, height: 200))
        XCTAssertTrue(overlay.scroll(forward: true))
        let offset = scroll.contentView.bounds.minY
        overlay.present(SceneOverlayContent(heading: "Menu", items: items, selection: 0, caption: "Updated"))
        parent.subviews[0].layoutSubtreeIfNeeded()
        XCTAssertEqual(scroll.contentView.bounds.minY, offset, accuracy: 0.5)
        overlay.present(SceneOverlayContent(heading: "Menu", items: items, selection: 11, caption: "Updated"))
        parent.subviews[0].layoutSubtreeIfNeeded()
        let last = try XCTUnwrap(document.subviews.compactMap { $0 as? NSButton }.last)
        XCTAssertTrue(scroll.contentView.bounds.intersects(last.frame))
    }
}
