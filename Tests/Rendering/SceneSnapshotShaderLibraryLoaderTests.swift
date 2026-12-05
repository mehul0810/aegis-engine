import CryptoKit
import Foundation
@testable import AegisMetal
import Metal
import XCTest

final class SceneSnapshotShaderLibraryLoaderTests: XCTestCase {
    func testValidManifestReturnsTheOwnedBytesWhoseDigestWasChecked() throws {
        let fixture = try makeArtifactFixture()
        let expectedDigest = digest(fixture.library)
        let verifiedBytes = try SceneSnapshotShaderLibraryLoader.verifiedLibraryData(
            libraryURL: fixture.libraryURL,
            manifestURL: fixture.manifestURL,
            expectedLibrarySHA256: expectedDigest
        )

        XCTAssertEqual(verifiedBytes, fixture.library)
        try Data("replacement".utf8).write(to: fixture.libraryURL)
        XCTAssertEqual(verifiedBytes, fixture.library)
    }

    func testManifestRejectsWrongABIAndShaderIdentity() throws {
        let fixture = try makeArtifactFixture()
        let original = try JSONSerialization.jsonObject(with: Data(contentsOf: fixture.manifestURL))
            as! [String: Any]
        let invalidValues: [(String, Any)] = [
            ("schemaVersion", SceneSnapshotShaderLibraryLoader.schemaVersion + 1),
            ("shaderABI", SceneSnapshotShaderLibraryLoader.shaderABI + 1),
            ("metalTarget", "air64-apple-macos13.0"),
            ("language", "metal2.4"),
            ("sourceSHA256", String(repeating: "0", count: 64)),
            ("library", "other.metallib"),
            ("byteCount", fixture.library.count + 1),
            ("librarySHA256", String(repeating: "0", count: 64)),
        ]

        for (key, value) in invalidValues {
            var manifest = original
            manifest[key] = value
            try write(manifest, to: fixture.manifestURL)
            XCTAssertThrowsError(try SceneSnapshotShaderLibraryLoader.verifiedLibraryData(
                libraryURL: fixture.libraryURL,
                manifestURL: fixture.manifestURL,
                expectedLibrarySHA256: digest(fixture.library)
            ), "Accepted invalid \(key)")
        }

        var manifest = original
        manifest["requiredFunctions"] = ["vertex": ["unexpected"], "fragment": []]
        try write(manifest, to: fixture.manifestURL)
        XCTAssertThrowsError(try SceneSnapshotShaderLibraryLoader.verifiedLibraryData(
            libraryURL: fixture.libraryURL,
            manifestURL: fixture.manifestURL,
            expectedLibrarySHA256: digest(fixture.library)
        ))
    }

    func testRewritingManifestCannotBlessChangedLibrary() throws {
        let fixture = try makeArtifactFixture()
        let expectedDigest = digest(fixture.library)
        var changedLibrary = fixture.library
        changedLibrary[changedLibrary.count - 1] ^= 1
        try changedLibrary.write(to: fixture.libraryURL)

        let original = try JSONSerialization.jsonObject(with: Data(contentsOf: fixture.manifestURL))
            as! [String: Any]
        var rewritten = original
        rewritten["byteCount"] = changedLibrary.count
        rewritten["librarySHA256"] = digest(changedLibrary)
        try write(rewritten, to: fixture.manifestURL)

        XCTAssertThrowsError(try SceneSnapshotShaderLibraryLoader.verifiedLibraryData(
            libraryURL: fixture.libraryURL,
            manifestURL: fixture.manifestURL,
            expectedLibrarySHA256: expectedDigest
        ))
    }

    func testOwnedReaderAcceptsRegularBytesAndRejectsOverflow() throws {
        let fixture = try makeArtifactFixture()
        let ownedBytes = try SceneSnapshotShaderLibraryLoader.readOwnedRegularFile(
            fixture.libraryURL,
            maximumBytes: fixture.library.count,
            missingReason: .libraryMissing
        )
        XCTAssertEqual(ownedBytes, fixture.library)

        XCTAssertThrowsError(try SceneSnapshotShaderLibraryLoader.readOwnedRegularFile(
            fixture.libraryURL,
            maximumBytes: fixture.library.count - 1,
            missingReason: .libraryMissing
        )) {
            XCTAssertEqual($0 as? SceneSnapshotShaderLibraryFallbackReason, .invalidArtifact)
        }
    }

    func testOwnedReaderRejectsDirectoriesAndSymbolicLinks() throws {
        let fixture = try makeArtifactFixture()
        XCTAssertThrowsError(try SceneSnapshotShaderLibraryLoader.readOwnedRegularFile(
            fixture.directory,
            maximumBytes: 4096,
            missingReason: .libraryMissing
        )) {
            XCTAssertEqual($0 as? SceneSnapshotShaderLibraryFallbackReason, .invalidArtifact)
        }

        let symbolicLink = fixture.directory.appendingPathComponent("linked.metallib")
        try FileManager.default.createSymbolicLink(at: symbolicLink, withDestinationURL: fixture.libraryURL)
        XCTAssertThrowsError(try SceneSnapshotShaderLibraryLoader.readOwnedRegularFile(
            symbolicLink,
            maximumBytes: 4096,
            missingReason: .libraryMissing
        )) {
            XCTAssertEqual($0 as? SceneSnapshotShaderLibraryFallbackReason, .invalidArtifact)
        }
    }

    func testMissingArtifactReportsSafeFallbackReasons() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device is available for shader-library fallback validation.")
        }
        let sourceURL = SceneSnapshotShaderLibraryLoader.sourceURL()
        let fixture = try makeArtifactFixture()

        let missingLibrary = try SceneSnapshotShaderLibraryLoader.load(
            device: device,
            libraryURL: nil,
            manifestURL: fixture.manifestURL,
            sourceURL: sourceURL,
            mode: .bundledWithSourceFallback
        )
        XCTAssertEqual(missingLibrary.selection, .sourceFallback(.libraryMissing))
        assertSnapshotFunctions(in: missingLibrary.library)

        let missingManifest = try SceneSnapshotShaderLibraryLoader.load(
            device: device,
            libraryURL: fixture.libraryURL,
            manifestURL: nil,
            sourceURL: sourceURL,
            mode: .bundledWithSourceFallback
        )
        XCTAssertEqual(missingManifest.selection, .sourceFallback(.manifestMissing))
        assertSnapshotFunctions(in: missingManifest.library)
    }

    func testIncompatibleArtifactReportsFallbackClassification() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device is available for shader-library fallback validation.")
        }
        let fixture = try makeArtifactFixture()
        var manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: fixture.manifestURL))
            as! [String: Any]
        manifest["shaderABI"] = SceneSnapshotShaderLibraryLoader.shaderABI - 1
        try write(manifest, to: fixture.manifestURL)

        let result = try SceneSnapshotShaderLibraryLoader.load(
            device: device,
            libraryURL: fixture.libraryURL,
            manifestURL: fixture.manifestURL,
            sourceURL: SceneSnapshotShaderLibraryLoader.sourceURL(),
            mode: .bundledWithSourceFallback
        )
        XCTAssertEqual(result.selection, .sourceFallback(.incompatibleArtifact))
        assertSnapshotFunctions(in: result.library)
    }

    func testDigestMismatchReportsFallbackClassification() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device is available for shader-library fallback validation.")
        }
        let fixture = try makeArtifactFixture()
        let result = try SceneSnapshotShaderLibraryLoader.load(
            device: device,
            libraryURL: fixture.libraryURL,
            manifestURL: fixture.manifestURL,
            sourceURL: SceneSnapshotShaderLibraryLoader.sourceURL(),
            mode: .bundledWithSourceFallback
        )
        XCTAssertEqual(result.selection, .sourceFallback(.digestMismatch))
        assertSnapshotFunctions(in: result.library)
    }

    func testSourceModeKeepsCurrentLibrarySelectionDefault() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device is available for shader-library selection validation.")
        }
        let result = try SceneSnapshotShaderLibraryLoader.load(
            device: device,
            libraryURL: nil,
            manifestURL: nil,
            sourceURL: SceneSnapshotShaderLibraryLoader.sourceURL()
        )
        XCTAssertEqual(result.selection, .source)
        assertSnapshotFunctions(in: result.library)
    }

    func testBundleResourceLookupRunsInStagedMode() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device is available for shader-library bundle validation.")
        }
        let result = try SceneSnapshotShaderLibraryLoader.load(
            device: device,
            mode: .bundledWithSourceFallback
        )
        XCTAssertEqual(result.selection, .sourceFallback(.libraryMissing))
        assertSnapshotFunctions(in: result.library)
    }

    private func assertSnapshotFunctions(in library: any MTLLibrary, file: StaticString = #filePath,
                                         line: UInt = #line) {
        for name in SceneSnapshotShaderLibraryLoader.requiredFunctions["vertex"] ?? [] {
            XCTAssertEqual(library.makeFunction(name: name)?.functionType, .vertex, file: file, line: line)
        }
        for name in SceneSnapshotShaderLibraryLoader.requiredFunctions["fragment"] ?? [] {
            XCTAssertEqual(library.makeFunction(name: name)?.functionType, .fragment, file: file, line: line)
        }
    }

    private func makeArtifactFixture() throws -> (directory: URL, libraryURL: URL, manifestURL: URL, library: Data) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("aegis-snapshot-library-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }

        let library = Data("MTLBfixture".utf8)
        let libraryURL = directory.appendingPathComponent(SceneSnapshotShaderLibraryLoader.libraryName)
        let manifestURL = directory.appendingPathComponent(SceneSnapshotShaderLibraryLoader.manifestName)
        try library.write(to: libraryURL)
        try write([
            "schemaVersion": SceneSnapshotShaderLibraryLoader.schemaVersion,
            "shaderABI": SceneSnapshotShaderLibraryLoader.shaderABI,
            "metalTarget": SceneSnapshotShaderLibraryLoader.metalTarget,
            "language": SceneSnapshotShaderLibraryLoader.language,
            "sourceSHA256": SceneSnapshotShaderLibraryLoader.sourceSHA256,
            "requiredFunctions": SceneSnapshotShaderLibraryLoader.requiredFunctions,
            "library": SceneSnapshotShaderLibraryLoader.libraryName,
            "byteCount": library.count,
            "librarySHA256": digest(library),
        ], to: manifestURL)
        return (directory, libraryURL, manifestURL, library)
    }

    private func write(_ object: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try data.write(to: url)
    }

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
