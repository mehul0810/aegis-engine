import AppKit
@testable import AegisPlatform
import XCTest

@MainActor
final class SceneMenuModelTests: XCTestCase {
    typealias Model = SceneMenuModel

    private func page(_ id: UInt64, _ items: [Model.Item], heading: String = "Menu") throws -> Model.Page {
        try XCTUnwrap(Model.Page(id: id, heading: heading, items: items))
    }

    func testDisabledSelectionWrapAndStableReplacement() throws {
        var model = Model()
        let a = Model.Item(id: 1, label: "Continue")
        let b = Model.Item(id: 2, label: "Unavailable", enabled: false)
        let c = Model.Item(id: 3, label: "Settings")
        XCTAssertTrue(model.enter(try page(1, [a, b, c])))
        XCTAssertEqual(model.selectedID, 1)
        XCTAssertFalse(model.select(2))
        model.move(forward: true)
        XCTAssertEqual(model.selectedID, 3)
        model.move(forward: true)
        XCTAssertEqual(model.selectedID, 1)
        model.move(forward: false)
        XCTAssertEqual(model.selectedID, 3)
        XCTAssertTrue(model.replaceCurrent(with: try page(1, [c, b, a])))
        XCTAssertEqual(model.selectedID, 3)
        XCTAssertEqual(model.content()?.selection, 0)
        XCTAssertTrue(model.enter(try page(2, [a])))
        XCTAssertNil(model.activation(pageID: 1, itemID: 3))
        model.back()
        XCTAssertEqual(model.selectedID, 3)
        XCTAssertNil(model.activation(pageID: 1, itemID: 2))
        XCTAssertEqual(model.activation(pageID: 1, itemID: 3), 3)
        XCTAssertFalse(model.replaceCurrent(with: try page(2, [a])))
        XCTAssertTrue(model.replaceCurrent(with: try page(1, [b])))
        XCTAssertNil(model.selectedID)
        XCTAssertEqual(model.content()?.disabledItems, [0])
        XCTAssertNil(model.activation(pageID: 1, itemID: 2))
        model.move(forward: true)
        XCTAssertNil(model.selectedID)
        XCTAssertTrue(model.replaceCurrent(with: try page(1, [b, a])))
        XCTAssertEqual(model.selectedID, 1)
        XCTAssertEqual(model.content()?.selection, 1)
    }

    func testRefreshAncestorWhileSubmenuOpenAndPreserveLocaleDirection() throws {
        var model = Model()
        let settings = Model.Item(id: 10, label: "Settings")
        let back = Model.Item(id: 20, label: "Return")
        XCTAssertTrue(model.enter(try page(1, [settings, back]), selecting: 10))
        XCTAssertTrue(model.enter(try page(2, [back])))
        let updated = try XCTUnwrap(Model.Page(id: 1, heading: "إعدادات", items: [
            .init(id: 10, label: "إعدادات", enabled: false), .init(id: 20, label: "عودة")
        ], readingDirection: .rightToLeft))
        XCTAssertTrue(model.replaceOpenPage(with: updated))
        XCTAssertEqual(model.currentPageID, 2)
        XCTAssertEqual(model.selectedID, 20)
        model.back()
        XCTAssertEqual(model.currentPageID, 1)
        XCTAssertEqual(model.selectedID, 20)
        XCTAssertNil(model.activation(pageID: 1, itemID: 10))
        let content = try XCTUnwrap(model.content(caption: "Fallback", captionDirection: .leftToRight))
        XCTAssertEqual(content.readingDirection, .rightToLeft)
        XCTAssertEqual(content.captionDirection, .leftToRight)
        XCTAssertFalse(model.replaceOpenPage(with: try page(9, [back])))
    }

    func testInvalidIDsAndBoundsPreserveState() throws {
        let row = Model.Item(id: 1, label: "Item")
        XCTAssertNil(Model.Page(id: 0, heading: "Menu", items: [row]))
        XCTAssertNil(Model.Page(id: 1, heading: "Menu", items: [row, row]))
        XCTAssertNil(Model.Page(id: 1, heading: "Menu", items: [.init(id: 0, label: "Item")]))
        XCTAssertNil(Model.Page(id: 1, heading: "Menu", items: [.init(id: 1, label: "")]))
        XCTAssertNil(SceneOverlayContent(heading: "Menu", items: ["A"], selection: 0, disabledItems: [0]))
        XCTAssertNil(SceneOverlayContent(heading: "Menu", items: ["A"], selection: 0, disabledItems: [1]))
        XCTAssertNil(SceneOverlayContent(heading: "Menu", items: ["A"], selection: 0, itemIDs: [0]))
        var model = Model()
        XCTAssertFalse(model.enter(try page(1, [row]), selecting: 2))
        for id in UInt64(1)...8 { XCTAssertTrue(model.enter(try page(id, [row]))) }
        XCTAssertFalse(model.enter(try page(9, [row])))
        XCTAssertEqual(model.currentPageID, 8)
        model.close()
        XCTAssertNil(model.content())
    }

    func testNativeDisabledButtonsAndStableIDActivationAfterReorder() throws {
        _ = NSApplication.shared
        let parent = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        let overlay = NativeSceneOverlay()
        var model = Model()
        let a = Model.Item(id: 40, label: "Same label")
        let b = Model.Item(id: 41, label: "Same label")
        let disabled = Model.Item(id: 42, label: "Disabled", enabled: false)
        XCTAssertTrue(model.enter(try page(1, [a, b, disabled])))
        overlay.present(model.content())
        overlay.install(on: parent)
        let surface = try XCTUnwrap(parent.subviews.first)
        surface.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(surface.subviews.compactMap { $0 as? NSScrollView }.first)
        let document = try XCTUnwrap(scroll.documentView)
        let rows = document.subviews.compactMap { $0 as? NSButton }
        XCTAssertEqual(rows.map(\.isEnabled), [true, true, false])
        var activated: [UInt64] = []
        overlay.onActivateItemID = { activated.append($0) }
        overlay.onActivate = { _ in XCTFail("stable handler must take precedence") }
        rows[0].performClick(nil)
        rows[2].performClick(nil)
        XCTAssertEqual(activated, [40])
        XCTAssertTrue(model.replaceCurrent(with: try page(1, [b, a, disabled])))
        overlay.present(model.content())
        rows[0].performClick(nil)
        XCTAssertEqual(activated, [40], "stale layout must not activate")
        surface.layoutSubtreeIfNeeded()
        let updated = document.subviews.compactMap { $0 as? NSButton }
        updated[0].performClick(nil)
        XCTAssertEqual(activated, [40, 41])
        XCTAssertEqual(updated.map { $0.isAccessibilitySelected() }, [false, true, false])
        XCTAssertTrue(model.enter(try page(2, [b, a, disabled]), selecting: 40))
        overlay.present(model.content())
        updated[0].performClick(nil)
        XCTAssertEqual(activated, [40, 41], "identical rows on a new page still invalidate old layout")
        surface.layoutSubtreeIfNeeded()
        overlay.detach()
        updated[0].performClick(nil)
        XCTAssertEqual(activated, [40, 41])
    }
}
