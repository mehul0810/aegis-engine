import AegisCore
@testable import AegisPlatform
import AppKit
import XCTest

@MainActor
final class CaptionCatalogTests: XCTestCase {
    private let text = """
    en\t1\tone\tOne stop
    en\t1\tother\tPlatform 12
    es\t1\tother\tAndén 12
    ja\t1\tother\tホーム 12
    ar\t1\tother\tالرصيف 12 A
    en\t2\tone\tArrival
    en\t2\tother\tArrivals
    """

    func testLocalizedPluralForms() throws {
        let rows = text + "\nes\t1\tone\tUna parada\nes\t1\tmany\tMillones"
        let catalog = try XCTUnwrap(CaptionCatalog(tsv: Data(rows.utf8), fallback: .en))
        XCTAssertEqual(catalog.caption(1, language: .ja, count: 1), "ホーム 12")
        XCTAssertEqual(catalog.caption(1, language: .es, count: 1), "Una parada")
        XCTAssertEqual(catalog.caption(1, language: .es, count: 0), "Andén 12")
        XCTAssertEqual(catalog.caption(1, language: .es, count: 2_000_000), "Millones")
    }

    func testIncompleteTablesAndFallback() throws {
        for invalid in ["", "en\t1\tone\tMissing", "en\t1\tother\t", "en\t1\tother\tA\tB",
                        "en\t01\tother\tA", "en\t1\tother\t\u{202e}A",
                        "en\t1\tother\t" + String(repeating: "é", count: 129),
                        text + "\n" + text, (1...257).map { "en\t\($0)\tother\tA" }.joined(separator: "\n")] {
            XCTAssertNil(CaptionCatalog(tsv: Data(invalid.utf8), fallback: .en))
        }
        XCTAssertNil(CaptionCatalog(tsv: Data([0xff]), fallback: .en))
        XCTAssertNil(CaptionCatalog(tsv: Data(repeating: 10, count: 262145), fallback: .en))
        let extra = ["zero","one","two","few","many","other"].map { "ar\t3\t\($0)\t\($0)" }
        let catalog = try XCTUnwrap(CaptionCatalog(tsv: Data(([text] + extra).joined(separator: "\n").utf8), fallback: .en))
        XCTAssertEqual(catalog.caption(2, language: .ja, count: 1), "Arrival")
        XCTAssertEqual(catalog.caption(2, language: .ar, count: 2), "Arrivals")
        XCTAssertNil(catalog.caption(42, language: .ja))
        let counts: [UInt32] = [0,1,2,3,11,100,103]
        XCTAssertEqual(counts.compactMap { catalog.caption(3, language: .ar, count: $0) },
                       ["zero","one","two","few","many","other","few"])
    }

    func testLocaleSwapResizeAndPaging() throws {
        _ = NSApplication.shared
        let catalog = try XCTUnwrap(CaptionCatalog(tsv: Data(text.utf8), fallback: .en))
        let overlay = NativeSceneOverlay()
        let parent = NSView(frame: .init(x: 0, y: 0, width: 640, height: 400))
        overlay.install(on: parent)
        defer { overlay.detach() }
        let surface = try XCTUnwrap(parent.subviews.first)
        let languages: [CaptionCatalog.Language] = [.en,.es,.ja,.ar]
        let labels = ["Platform 12", "Andén 12", "ホーム 12", "الرصيف 12 A"]
        var times = [Double]()
        for i in 0..<84 {
            let start = DispatchTime.now().uptimeNanoseconds
            let label = try XCTUnwrap(catalog.caption(1, language: languages[i%4]))
            let content = try XCTUnwrap(SceneOverlayContent(heading: "12", items: [label], selection: 0,
                caption: label, textScale: 1.5, highContrast: true))
            overlay.present(content)
            surface.layoutSubtreeIfNeeded()
            if i >= 4 { times.append(Double(DispatchTime.now().uptimeNanoseconds-start)/1e6) }
            let scroll = try XCTUnwrap(surface.subviews.compactMap { $0 as? NSScrollView }.first)
            let doc = try XCTUnwrap(scroll.documentView)
            let button = try XCTUnwrap(doc.subviews.compactMap { $0 as? NSButton }.first)
            XCTAssertEqual(button.accessibilityLabel(), labels[i%4])
            XCTAssertTrue(button.isAccessibilitySelected())
            XCTAssertFalse(button.acceptsFirstResponder)
            let caption = try XCTUnwrap(doc.subviews.compactMap { $0 as? NSTextField }.last)
            XCTAssertEqual(caption.stringValue, labels[i%4])
            XCTAssertTrue(doc.bounds.contains(caption.frame))
            XCTAssertGreaterThan(caption.frame.height, 0)
            XCTAssertEqual(scroll.layer?.backgroundColor, NSColor.black.cgColor)
        }
        print("Caption swap AppKit layout p95 ms \(times.sorted()[75])")
        if ProcessInfo.processInfo.environment["AEGIS_TEST_CAPTION_COST"] == "1" {
            XCTAssertLessThan(times.sorted()[75], 10)
        }
        parent.setFrameSize(NSSize(width: 320, height: 200))
        let long = String(repeating: "الرصيف 12 A ", count: 12)
        overlay.present(try XCTUnwrap(SceneOverlayContent(heading: "12", caption: long, textScale: 1.5)))
        parent.layoutSubtreeIfNeeded()
        surface.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(surface.subviews.compactMap { $0 as? NSScrollView }.first)
        XCTAssertTrue(parent.bounds.contains(scroll.frame))
        XCTAssertTrue(overlay.scroll(forward: true))
        XCTAssertTrue(overlay.scroll(forward: false))
    }
}
