import CryptoKit
import Foundation
@testable import AegisMetal
import Metal
import XCTest

final class SceneSnapshotShaderLibraryLoaderTests: XCTestCase {
    func testShippedSourcesMatchTheExecutableAndRejectSubstitution() throws {
        let sources = MetalShaderResources.Source.allCases
        let bundle = try MetalShaderResources.require()
        for source in sources {
            let text = try source.load()
            XCTAssertFalse(text.isEmpty)
            XCTAssertLessThanOrEqual(text.utf8.count, MetalShaderResources.Source.maximumBytes)
        }
        for directory in ["Geometry", "PostProcessing"] {
            let urls = try XCTUnwrap(bundle.urls(forResourcesWithExtension: "metal", subdirectory: directory))
            let expected = sources.filter { $0.directory == directory }.map { $0.rawValue + ".metal" }
            XCTAssertEqual(Set(urls.map { ($0 as URL).lastPathComponent }), Set(expected))
        }
        let fixture = try makeArtifactFixture()
        let url = fixture.directory.appendingPathComponent("Street.metal")
        let source = MetalShaderResources.Source.street
        let original = try source.load()
        let replacement = try MetalShaderResources.Source.streetMotion.load()
        for damaged in [Data(), Data([0xff]), Data(repeating: 0x20, count: 262_145),
                        Data(replacement.utf8), Data((original + "\n// stale revision").utf8)] {
            try damaged.write(to: url)
            XCTAssertThrowsError(try source.read(url)) { error in
                XCTAssertTrue(error is MetalShaderResources.InvalidSource)
                XCTAssertFalse(error.localizedDescription.contains(url.path))
            }
        }
        try Data(original.utf8).write(to: url)
        XCTAssertEqual(try source.read(url), original)
        let link = fixture.directory.appendingPathComponent("alias.metal")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        XCTAssertThrowsError(try source.read(link))
    }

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

    func testConsumerBundleSuppliesArtifactsAndKeepsSourceFallbackInEngineBundle() throws {
        let fixture = try makeConsumerBundleFixture()
        let resources = SceneSnapshotShaderLibraryLoader.artifactURLs(in: fixture.bundle)

        XCTAssertEqual(resources.libraryURL, fixture.libraryURL)
        XCTAssertEqual(resources.manifestURL, fixture.manifestURL)
        XCTAssertNotEqual(SceneSnapshotShaderLibraryLoader.sourceURL(), fixture.sourceDecoyURL)
        XCTAssertEqual(SceneSnapshotShaderLibraryLoader.sourceURL()?.lastPathComponent, "Street.metal")
    }

    func testMissingEngineBundleRejectsSourceAndNeverUsesConsumerDecoy() throws {
        XCTAssertNil(SceneSnapshotShaderLibraryLoader.sourceURL(in: nil))
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        XCTAssertThrowsError(try SceneSnapshotShaderLibraryLoader.load(device: device, bundle: nil)) { error in
            XCTAssertTrue(error is MetalShaderResources.Unavailable)
            XCTAssertEqual(error.localizedDescription,
                           "Missing or invalid AegisEngine_AegisMetal.bundle. Restore the matching Metal resources.")
        }
        let fixture = try makeConsumerBundleFixture()
        try FileManager.default.removeItem(at: fixture.libraryURL)
        XCTAssertThrowsError(try SceneSnapshotShaderLibraryLoader.load(
            device: device, bundle: nil, shaderLibraryBundle: fixture.bundle, mode: .bundledWithSourceFallback
        )) { error in
            XCTAssertEqual(error as? SceneSnapshotShaderLibraryError, .sourceUnavailable)
        }
    }

    func testConsumerBundleMissingLibraryFallsBackToEngineSourceNotConsumerDecoy() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device is available for consumer fallback ownership validation.")
        }
        let fixture = try makeConsumerBundleFixture()
        try FileManager.default.removeItem(at: fixture.libraryURL)

        let result = try SceneSnapshotShaderLibraryLoader.load(
            device: device,
            shaderLibraryBundle: fixture.bundle,
            mode: .bundledWithSourceFallback
        )

        XCTAssertEqual(result.selection, .sourceFallback(.libraryMissing))
        assertSnapshotFunctions(in: result.library)
    }

    func testMissingConsumerResourcesHaveStableFallbackReasonsWithoutMetal() throws {
        let fixture = try makeArtifactFixture()
        let missingLibrary = fixture.directory.appendingPathComponent("absent.metallib")
        let missingManifest = fixture.directory.appendingPathComponent("absent.json")

        XCTAssertThrowsError(try SceneSnapshotShaderLibraryLoader.verifiedLibraryData(
            libraryURL: missingLibrary, manifestURL: fixture.manifestURL
        )) {
            XCTAssertEqual($0 as? SceneSnapshotShaderLibraryFallbackReason, .libraryMissing)
        }

        XCTAssertThrowsError(try SceneSnapshotShaderLibraryLoader.verifiedLibraryData(
            libraryURL: fixture.libraryURL, manifestURL: missingManifest
        )) {
            XCTAssertEqual($0 as? SceneSnapshotShaderLibraryFallbackReason, .manifestMissing)
        }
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
        )) {
            XCTAssertEqual($0 as? SceneSnapshotShaderLibraryFallbackReason, .digestMismatch)
        }
    }

    func testABI4MismatchIsClassifiedBeforeLibraryInstantiation() throws {
        let fixture = try makeArtifactFixture()
        let original = try JSONSerialization.jsonObject(with: Data(contentsOf: fixture.manifestURL))
            as! [String: Any]
        var incompatible = original
        incompatible["shaderABI"] = SceneSnapshotShaderLibraryLoader.shaderABI - 1
        try write(incompatible, to: fixture.manifestURL)

        XCTAssertThrowsError(try SceneSnapshotShaderLibraryLoader.verifiedLibraryData(
            libraryURL: fixture.libraryURL,
            manifestURL: fixture.manifestURL,
            expectedLibrarySHA256: digest(fixture.library)
        )) {
            XCTAssertEqual($0 as? SceneSnapshotShaderLibraryFallbackReason, .incompatibleArtifact)
        }
    }

    func testOwnedReaderAcceptsRegularBytesAndRejectsOverflow() throws {
        let fixture = try makeArtifactFixture()
        let ownedBytes = try MetalShaderResources.readOwnedRegularFile(
            fixture.libraryURL,
            maximumBytes: fixture.library.count,
            missingReason: .libraryMissing
        )
        XCTAssertEqual(ownedBytes, fixture.library)

        XCTAssertThrowsError(try MetalShaderResources.readOwnedRegularFile(
            fixture.libraryURL,
            maximumBytes: fixture.library.count - 1,
            missingReason: .libraryMissing
        )) {
            XCTAssertEqual($0 as? SceneSnapshotShaderLibraryFallbackReason, .invalidArtifact)
        }
    }

    func testOwnedReaderRejectsDirectoriesAndSymbolicLinks() throws {
        let fixture = try makeArtifactFixture()
        XCTAssertThrowsError(try MetalShaderResources.readOwnedRegularFile(
            fixture.directory,
            maximumBytes: 4096,
            missingReason: .libraryMissing
        )) {
            XCTAssertEqual($0 as? SceneSnapshotShaderLibraryFallbackReason, .invalidArtifact)
        }

        let symbolicLink = fixture.directory.appendingPathComponent("linked.metallib")
        try FileManager.default.createSymbolicLink(at: symbolicLink, withDestinationURL: fixture.libraryURL)
        XCTAssertThrowsError(try MetalShaderResources.readOwnedRegularFile(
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
        let consumer = try makeConsumerBundleFixture()
        let result = try SceneSnapshotShaderLibraryLoader.load(
            device: device,
            shaderLibraryBundle: consumer.bundle,
            mode: .source
        )
        XCTAssertEqual(result.selection, .source)
        assertSnapshotFunctions(in: result.library)
    }

    func testBundleResourceLookupRunsInStagedMode() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device is available for shader-library bundle validation.")
        }
        XCTAssertThrowsError(try SceneSnapshotShaderLibraryLoader.load(
            device: device, mode: .bundledWithSourceFallback, requireArtifact: true
        )) { XCTAssertEqual($0 as? SceneSnapshotShaderLibraryError, .sourceUnavailable) }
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

    private func makeConsumerBundleFixture() throws
        -> (directory: URL, bundle: Bundle, libraryURL: URL, manifestURL: URL, sourceDecoyURL: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("aegis-snapshot-consumer-\(UUID().uuidString).bundle", isDirectory: true)
        let precompiled = directory.appendingPathComponent("Geometry/Precompiled", isDirectory: true)
        let geometry = directory.appendingPathComponent("Geometry", isDirectory: true)
        try FileManager.default.createDirectory(at: precompiled, withIntermediateDirectories: true)
        let library = Data("MTLBconsumer-fixture".utf8)
        let libraryURL = precompiled.appendingPathComponent(SceneSnapshotShaderLibraryLoader.libraryName)
        let manifestURL = precompiled.appendingPathComponent(SceneSnapshotShaderLibraryLoader.manifestName)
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
        let sourceDecoyURL = geometry.appendingPathComponent("Street.metal")
        try Data("consumer-owned source must not be used as fallback".utf8).write(to: sourceDecoyURL)
        let info: [String: String] = [
            "CFBundleIdentifier": "org.aegisengine.tests.consumer-resources",
            "CFBundlePackageType": "BNDL",
            "CFBundleVersion": "1",
        ]
        let infoData = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try infoData.write(to: directory.appendingPathComponent("Info.plist"))
        guard let bundle = Bundle(url: directory) else {
            throw NSError(domain: "SceneSnapshotShaderLibraryLoaderTests", code: 1)
        }
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return (directory, bundle, libraryURL, manifestURL, sourceDecoyURL)
    }

    private func write(_ object: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try data.write(to: url)
    }

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
