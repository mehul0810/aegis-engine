import AegisCore
import Foundation
import XCTest

final class CaptionLocaleSelectionTests: XCTestCase {
    private func catalog() throws -> CaptionCatalog {
        let table = """
        en\t1\tone\tOne arrival
        en\t1\tother\tArrivals
        en\t2\tother\tSettings
        es\t1\tone\tUna llegada
        es\t1\tother\tLlegadas
        ar\t1\tone\tوصول واحد
        ar\t1\tfew\tوصولات
        ar\t1\tother\tالوصول
        """
        return try XCTUnwrap(CaptionCatalog(tsv: Data(table.utf8), fallback: .en))
    }

    func testFirstAvailablePreferenceAndFallback() throws {
        let catalog = try catalog()
        XCTAssertEqual(catalog.availableLanguages, [.en, .es, .ar])
        XCTAssertEqual(catalog.language(forPreferredIdentifiers: ["ja-JP", "ES-419", "ar-EG"]), .es)
        XCTAssertEqual(catalog.language(forPreferredIdentifiers: ["ar_EG", "es-ES"]), .ar)
        XCTAssertEqual(catalog.language(forPreferredIdentifiers: ["en_US"]), .en)
        XCTAssertEqual(catalog.language(forPreferredIdentifiers: ["fr-FR", "ja-JP"]), .en)
        XCTAssertEqual(catalog.language(forPreferredIdentifiers: []), .en)
    }

    func testMalformedIdentifiersAndPreferenceBounds() throws {
        let catalog = try catalog()
        let malformed = ["ar--EG", "ar_", " ar", "ar/EG", "ar-中文", "ar-123456789",
                         "ar\u{0000}", "ar-" + String(repeating: "x", count: 65), "-ar", "a"]
        XCTAssertEqual(catalog.language(forPreferredIdentifiers: malformed + ["es-MX"]), .es)
        let maximum = CaptionCatalog.maximumPreferredIdentifiers
        XCTAssertEqual(catalog.language(forPreferredIdentifiers:
            Array(repeating: "zz", count: maximum - 1) + ["ar"]), .ar)
        XCTAssertNil(catalog.language(forPreferredIdentifiers:
            ["ar"] + Array(repeating: "zz", count: maximum)))
    }

    func testResolvedLanguageAndDirectionFollowTheText() throws {
        let catalog = try catalog()
        let arabic = try XCTUnwrap(catalog.language(forPreferredIdentifiers: ["ar-EG"]))
        let translated = try XCTUnwrap(catalog.resolvedCaption(1, language: arabic, count: 3))
        XCTAssertEqual(translated.text, "وصولات")
        XCTAssertEqual(translated.language, .ar)
        XCTAssertEqual(translated.direction, .rightToLeft)

        let fallback = try XCTUnwrap(catalog.resolvedCaption(2, language: arabic))
        XCTAssertEqual(fallback.text, "Settings")
        XCTAssertEqual(fallback.language, .en)
        XCTAssertEqual(fallback.direction, .leftToRight)
        let countFallback = try XCTUnwrap(catalog.resolvedCaption(1, language: .ja, count: 1))
        XCTAssertEqual(countFallback.text, "One arrival")
        XCTAssertEqual(countFallback.language, .en)
        XCTAssertEqual(catalog.caption(1, language: .ja, count: 1), countFallback.text)

        // Missing cardinal form uses that language's other form, never a
        // fallback-language caption when the translation pair exists.
        let missingForm = try XCTUnwrap(catalog.resolvedCaption(1, language: .ar, count: 2))
        XCTAssertEqual(missingForm.text, "الوصول")
        XCTAssertEqual(missingForm.language, .ar)
        XCTAssertNil(catalog.resolvedCaption(42, language: arabic))
    }

    func testFallbackDirectionCanBeRightToLeftAndLocaleSwapIsStateless() throws {
        let rows = "ar\t1\tother\tالوصول\nen\t2\tother\tSettings"
        let catalog = try XCTUnwrap(CaptionCatalog(tsv: Data(rows.utf8), fallback: .ar))
        XCTAssertEqual(catalog.language(forPreferredIdentifiers: ["ja-JP"]), .ar)
        for _ in 0..<3 {
            XCTAssertEqual(catalog.language(forPreferredIdentifiers: ["en-US", "ar-EG"]), .en)
            XCTAssertEqual(catalog.resolvedCaption(1, language: .en)?.direction, .rightToLeft)
            XCTAssertEqual(catalog.language(forPreferredIdentifiers: ["ar-EG", "en-US"]), .ar)
            XCTAssertNil(catalog.resolvedCaption(2, language: .ar))
        }
    }
}
