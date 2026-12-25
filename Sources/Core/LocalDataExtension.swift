/// One optional, data-only extension over engine-owned immutable numeric
/// package defaults. Uses the existing LocalDataOverlay authorization and
/// value-range checks for each entry, with all-or-nothing replacement.
/// No file access, dynamic loading, permissions grant or executable payload.
public struct LocalDataExtension {
    public static let maximumKeys = 64
    public static let wireVersion: UInt8 = 2
    private static let headerBytes = 16
    private static let entryBytes = 8
    public static let maximumManifestBytes = headerBytes + maximumKeys * entryBytes

    public enum Failure: Error, Equatable {
        case malformed, unsupportedVersion, denied, generationExhausted
    }

    public struct Active: Equatable, Sendable {
        public let id: UInt64
        public let revision: UInt32
        public let overrideCount: Int
        /// Distinguishes successive installations of even an identical ID/revision.
        public let installation: UInt64
    }

    private let defaults: [UInt32: LocalDataOverlay]
    private var overlays: [UInt32: LocalDataOverlay]
    private var installation: UInt64 = 0
    public private(set) var active: Active?

    /// Each slot includes its immutable base and independently allowed value
    /// range. Discard any incoming active override; the set starts clean.
    public init?(defaults: [LocalDataOverlay]) {
        guard (1...Self.maximumKeys).contains(defaults.count),
              Set(defaults.map(\.key)).count == defaults.count else { return nil }
        var slots = [UInt32: LocalDataOverlay]()
        for var overlay in defaults {
            overlay.remove()
            slots[overlay.key] = overlay
        }
        self.defaults = slots
        overlays = slots
    }

    public func value(for key: UInt32) -> UInt32? { overlays[key]?.value }

    /// Version 2: version, permission (1 numeric overrides only), count
    /// UInt16, nonzero extension ID UInt64, nonzero revision UInt32, followed
    /// by ordered unique UInt32 key/value pairs (all big endian).
    ///
    /// Authorized keys come independently from the trusted host's policy.
    /// The manifest does not grant access and cannot authorize itself.
    /// Replacement starts from immutable defaults: omitted keys are restored.
    /// A malformed, unsupported or denied entry leaves prior state intact.
    public mutating func install(_ bytes: [UInt8], authorizedKeys: Set<UInt32>) throws {
        guard (Self.headerBytes...Self.maximumManifestBytes).contains(bytes.count) else {
            throw Failure.malformed
        }
        guard bytes[0] == Self.wireVersion else { throw Failure.unsupportedVersion }
        guard bytes[1] == 1, authorizedKeys.count <= Self.maximumKeys,
              !authorizedKeys.contains(0) else { throw Failure.denied }
        func integer(_ start: Int, _ length: Int) -> UInt64 {
            bytes[start..<(start + length)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        }
        let count = Int(integer(2, 2))
        let id = integer(4, 8)
        let revision = UInt32(integer(12, 4))
        guard (1...Self.maximumKeys).contains(count), count <= defaults.count,
              bytes.count == Self.headerBytes + count * Self.entryBytes,
              id != 0, revision != 0 else { throw Failure.malformed }

        var staged = defaults
        var previous: UInt32 = 0
        for index in 0..<count {
            let offset = Self.headerBytes + Self.entryBytes * index
            let key = UInt32(integer(offset, 4))
            guard key > previous else { throw Failure.malformed }
            previous = key
            guard authorizedKeys.contains(key), var overlay = staged[key] else { throw Failure.denied }
            // Delegate value permissions and range admission to the existing
            // single-key v1 contract. No replacement is visible until done.
            var entry: [UInt8] = [1, 1]
            entry.append(contentsOf: bytes[offset..<(offset + Self.entryBytes)])
            do {
                try overlay.install(entry, authorizedKey: key)
            } catch LocalDataOverlay.Failure.denied { throw Failure.denied }
            catch { throw Failure.malformed }
            staged[key] = overlay
        }
        guard installation < UInt64.max else { throw Failure.generationExhausted }
        overlays = staged
        installation += 1
        active = Active(id: id, revision: revision, overrideCount: count, installation: installation)
    }

    /// A stale removal from a previous installation cannot remove a newer
    /// extension from this value. This restores immutable package defaults without mutation
    /// of any package resource. A host may pass the current active receipt.
    @discardableResult
    public mutating func remove(_ expected: Active) -> Bool {
        guard active == expected else { return false }
        overlays = defaults
        active = nil
        return true
    }
}
