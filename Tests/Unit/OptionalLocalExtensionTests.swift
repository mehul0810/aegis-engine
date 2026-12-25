import AegisCore
import XCTest

final class OptionalLocalExtensionTests: XCTestCase {
    private final class MockService: LocalAchievementService {
        enum Failure: Error { case offline }
        let identity: LocalPeerIdentity
        var failOn: UInt32?
        var calls = [UInt32]()
        var accepted = [UInt32]()
        var onCall: (() -> Void)?
        init(_ identity: LocalPeerIdentity) { self.identity = identity }

        func unlock(_ achievement: UInt32) throws {
            calls.append(achievement)
            onCall?()
            if failOn == achievement { throw Failure.offline }
            accepted.append(achievement)
        }
    }

    func testOfflineOutboxAndIdentityIsolationThenDeterministicRetry() throws {
        let identity = try XCTUnwrap(LocalPeerIdentity(id: 1))
        let sameLabel = try XCTUnwrap(LocalPeerIdentity(id: 1))
        XCTAssertNil(LocalAchievementOutbox(identity: identity, capacity: 0))
        XCTAssertNil(LocalAchievementOutbox(identity: identity, capacity: 257))
        let outbox = try XCTUnwrap(LocalAchievementOutbox(identity: identity, capacity: 3))
        XCTAssertThrowsError(try outbox.record(0))
        XCTAssertEqual(try outbox.record(20), .queued)
        XCTAssertEqual(try outbox.record(10), .queued)
        XCTAssertEqual(try outbox.record(20), .alreadyPending)
        XCTAssertEqual(try outbox.record(30), .queued)
        XCTAssertThrowsError(try outbox.record(40)) { XCTAssertEqual($0 as? LocalAchievementOutbox.Failure, .full) }
        XCTAssertThrowsError(try outbox.flush(using: nil, maximumDeliveries: 0))
        let offline = try outbox.flush(using: nil, maximumDeliveries: 3)
        XCTAssertEqual(offline.stopReason, .offline)
        XCTAssertEqual(offline.pendingCount, 3)
        let wrong = MockService(sameLabel)
        XCTAssertEqual(try outbox.flush(using: wrong, maximumDeliveries: 3).stopReason, .wrongIdentity)
        XCTAssertTrue(wrong.calls.isEmpty)

        let service = MockService(identity)
        service.failOn = 10
        let first = try outbox.flush(using: service, maximumDeliveries: 3)
        XCTAssertEqual(first.acknowledged, [20])
        XCTAssertEqual(first.pendingCount, 2)
        XCTAssertEqual(first.stopReason, .adapterFailure)
        XCTAssertEqual(service.calls, [20, 10])
        XCTAssertEqual(outbox.acknowledgedCount, 1)
        XCTAssertEqual(try outbox.record(20), .alreadyAcknowledged)
        XCTAssertEqual(try outbox.record(10), .alreadyPending)

        service.failOn = nil
        let next = try outbox.flush(using: service, maximumDeliveries: 1)
        XCTAssertEqual(next.acknowledged, [10])
        XCTAssertEqual(next.stopReason, .batchLimit)
        XCTAssertEqual(next.pendingCount, 1)
        let final = try outbox.flush(using: service, maximumDeliveries: 1)
        XCTAssertEqual(final.stopReason, .empty)
        XCTAssertEqual(final.acknowledged, [30])
        XCTAssertEqual(service.accepted, [20, 10, 30])
        XCTAssertEqual(outbox.acknowledgedCount, 3)
        XCTAssertEqual(outbox.pendingCount, 0)
        XCTAssertEqual(try outbox.flush(using: nil, maximumDeliveries: 1).stopReason, .empty)
        XCTAssertThrowsError(try outbox.record(40)) // acknowledged IDs still count
    }

    func testAdapterCannotReenterAndMutateOutbox() throws {
        let identity = try XCTUnwrap(LocalPeerIdentity(id: 1))
        let outbox = try XCTUnwrap(LocalAchievementOutbox(identity: identity, capacity: 2))
        let service = MockService(identity)
        _ = try outbox.record(10)
        service.onCall = {
            do {
                _ = try outbox.record(20)
                XCTFail("Reentrant recording must fail")
            } catch {
                XCTAssertEqual(error as? LocalAchievementOutbox.Failure, .busy)
            }
            do {
                _ = try outbox.flush(using: nil, maximumDeliveries: 1)
                XCTFail("Reentrant flushing must fail")
            } catch {
                XCTAssertEqual(error as? LocalAchievementOutbox.Failure, .busy)
            }
        }
        let report = try outbox.flush(using: service, maximumDeliveries: 1)
        XCTAssertEqual(report.acknowledged, [10])
        XCTAssertEqual(outbox.pendingCount, 0)
        XCTAssertEqual(outbox.acknowledgedCount, 1)
        XCTAssertEqual(try outbox.record(20), .queued)
    }

    private func manifest(id: UInt64 = 1, revision: UInt32 = 1, version: UInt8 = 2,
                          permission: UInt8 = 1, entries: [(UInt32, UInt32)]) -> [UInt8] {
        var bytes = [version, permission]
        withUnsafeBytes(of: UInt16(entries.count).bigEndian) { bytes.append(contentsOf: $0) }
        withUnsafeBytes(of: id.bigEndian) { bytes.append(contentsOf: $0) }
        withUnsafeBytes(of: revision.bigEndian) { bytes.append(contentsOf: $0) }
        for (key, value) in entries {
            withUnsafeBytes(of: key.bigEndian) { bytes.append(contentsOf: $0) }
            withUnsafeBytes(of: value.bigEndian) { bytes.append(contentsOf: $0) }
        }
        return bytes
    }

    func testAtomicDataExtensionReplacementAndStaleRemoval() throws {
        var overlay1 = try XCTUnwrap(LocalDataOverlay(key: 1, base: 10, allowed: 0...20))
        let overlay2 = try XCTUnwrap(LocalDataOverlay(key: 2, base: 15, allowed: 5...25))
        try overlay1.install([1,1,0,0,0,1,0,0,0,20], authorizedKey: 1)
        var extensionSet = try XCTUnwrap(LocalDataExtension(defaults: [overlay1, overlay2]))
        XCTAssertEqual(extensionSet.value(for: 1), 10)
        XCTAssertEqual(overlay1.value, 20) // input copy not modified
        XCTAssertNil(extensionSet.active)
        XCTAssertNil(extensionSet.value(for: 3))
        XCTAssertNil(LocalDataExtension(defaults: [overlay1, overlay1]))
        let valid = manifest(entries: [(1, 12), (2, 18)])
        try extensionSet.install(valid, authorizedKeys: [1, 2])
        let old = try XCTUnwrap(extensionSet.active)
        XCTAssertEqual(old.overrideCount, 2)
        XCTAssertEqual(extensionSet.value(for: 1), 12)
        XCTAssertEqual(extensionSet.value(for: 2), 18)

        // The first entry could succeed in staging, but late denial or an
        // invalid value cannot partially overwrite the installed extension.
        XCTAssertThrowsError(try extensionSet.install(manifest(entries: [(1, 19), (2, 26)]),
            authorizedKeys: [1, 2])) { XCTAssertEqual($0 as? LocalDataExtension.Failure, .malformed) }
        XCTAssertThrowsError(try extensionSet.install(manifest(entries: [(1, 19), (2, 21)]),
            authorizedKeys: [1])) { XCTAssertEqual($0 as? LocalDataExtension.Failure, .denied) }
        XCTAssertEqual(extensionSet.active, old)
        XCTAssertEqual(extensionSet.value(for: 1), 12)
        XCTAssertEqual(extensionSet.value(for: 2), 18)

        // Explicit replacement restores omitted keys and supersedes a stale
        // receipt even when ID and revision are unchanged.
        try extensionSet.install(manifest(entries: [(1, 13), (2, 19)]), authorizedKeys: [1, 2])
        XCTAssertFalse(extensionSet.remove(old))
        let replacement = try XCTUnwrap(extensionSet.active)
        XCTAssertGreaterThan(replacement.installation, old.installation)
        try extensionSet.install(manifest(id: 2, revision: 9, entries: [(2, 20)]), authorizedKeys: [2])
        XCTAssertFalse(extensionSet.remove(replacement))
        XCTAssertEqual(extensionSet.value(for: 1), 10)
        XCTAssertEqual(extensionSet.value(for: 2), 20)
        let current = try XCTUnwrap(extensionSet.active)
        XCTAssertTrue(extensionSet.remove(current))
        XCTAssertFalse(extensionSet.remove(current))
        XCTAssertNil(extensionSet.active)
        XCTAssertEqual(extensionSet.value(for: 1), 10)
        XCTAssertEqual(extensionSet.value(for: 2), 15)
        XCTAssertEqual(overlay1.value, 20)
    }

    func testMalformedManifestAndPermissionsPreserveDefaults() throws {
        let one = try XCTUnwrap(LocalDataOverlay(key: 1, base: 10, allowed: 1...20))
        let two = try XCTUnwrap(LocalDataOverlay(key: 2, base: 11, allowed: 1...20))
        var extensionSet = try XCTUnwrap(LocalDataExtension(defaults: [one, two]))
        let valid = manifest(entries: [(1, 19)])
        let invalid = [
            [], valid + [0], Array(valid.dropLast()), manifest(id: 0, entries: [(1, 19)]),
            manifest(revision: 0, entries: [(1, 19)]), manifest(entries: []),
            manifest(entries: [(1, 19), (1, 20)]), manifest(entries: [(2, 3), (1, 4)]),
            manifest(entries: [(0, 19)]), manifest(entries: [(3, 19)]),
            manifest(version: 3, entries: [(1, 19)]), manifest(permission: 2, entries: [(1, 19)]),
            [UInt8](repeating: 0, count: LocalDataExtension.maximumManifestBytes + 1)
        ]
        for bytes in invalid {
            XCTAssertThrowsError(try extensionSet.install(bytes, authorizedKeys: [1, 2]))
            XCTAssertNil(extensionSet.active)
            XCTAssertEqual(extensionSet.value(for: 1), 10)
        }
        XCTAssertThrowsError(try extensionSet.install(valid, authorizedKeys: []))
        XCTAssertThrowsError(try extensionSet.install(valid, authorizedKeys: [0, 1]))
        XCTAssertThrowsError(try extensionSet.install(valid, authorizedKeys: Set((1...65).map { UInt32($0) })))
        XCTAssertThrowsError(try extensionSet.install(manifest(version: 3, entries: [(1, 19)]),
            authorizedKeys: [1])) { XCTAssertEqual($0 as? LocalDataExtension.Failure, .unsupportedVersion) }
        try extensionSet.install(valid, authorizedKeys: [1])
        XCTAssertEqual(extensionSet.value(for: 1), 19)
    }
}
