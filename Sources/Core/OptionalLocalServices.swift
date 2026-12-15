/// A consumer supplies the adapter and handles consent and any service failures.
public protocol LocalAchievementService {
    var identity: LocalPeerIdentity { get }
    func unlock(_ achievement: UInt32) throws
}

extension LocalPeerIdentity {
    public enum ServiceFailure: Error, Equatable { case invalidAchievement, wrongIdentity }

    /// False means no service is installed. The local game can always continue.
    public func unlock(_ achievement: UInt32, using service: (any LocalAchievementService)?) throws -> Bool {
        guard achievement != 0 else { throw ServiceFailure.invalidAchievement }
        guard let service else { return false }
        guard service.identity === self else { throw ServiceFailure.wrongIdentity }
        try service.unlock(achievement)
        return true
    }
}

/// One optional numeric override. Package data stays immutable and caller-owned.
public struct LocalDataOverlay {
    public enum Failure: Error, Equatable { case malformed, unsupportedVersion, denied }
    public let key: UInt32
    public let base: UInt32
    private let allowed: ClosedRange<UInt32>
    private var overrideValue: UInt32?
    public var value: UInt32 { overrideValue ?? base }

    public init?(key: UInt32, base: UInt32, allowed: ClosedRange<UInt32>) {
        guard key != 0, allowed.contains(base) else { return nil }
        self.key = key
        self.base = base
        self.allowed = allowed
    }

    /// V1 has a version, one permission byte (numeric override only), a
    /// big-endian key and a big-endian value. No paths or executable payloads.
    public mutating func install(_ manifest: [UInt8], authorizedKey: UInt32?) throws {
        guard manifest.count == 10 else { throw Failure.malformed }
        guard manifest[0] == 1 else { throw Failure.unsupportedVersion }
        let requested = manifest[2...5].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard manifest[1] == 1, requested == key, authorizedKey == key else { throw Failure.denied }
        let candidate = manifest[6...9].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard allowed.contains(candidate) else { throw Failure.malformed }
        overrideValue = candidate
    }

    public mutating func remove() { overrideValue = nil }
}
