import Foundation
import Metal
import ObjectiveC

/// Accounts for graph-owned scene target heaps that may remain live across resize or for
/// multiple views. Share one budget across target sets whose residency should be bounded together.
/// The reservation is retained by the color and depth textures, the heap, and the target set, so
/// caller-retained Metal resources keep their heap charge until those resources release.
public final class SceneSnapshotRenderTargetResidencyBudget: @unchecked Sendable {
    public static let defaultMaximumBytes = 256 * 1_024 * 1_024
    public static let maximumBytes = 1_073_741_824

    public let maximumByteCount: Int

    private let lock = NSLock()
    private var currentBytes = 0
    private var peakBytes = 0

    /// Current bytes reserved by live target generations.
    public var reservedByteCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return currentBytes
    }

    /// Highest reservation observed during this budget's lifetime.
    public var peakReservedByteCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return peakBytes
    }

    public init(maximumByteCount: Int = SceneSnapshotRenderTargetResidencyBudget.defaultMaximumBytes) throws {
        guard (0...SceneSnapshotRenderTargetResidencyBudget.maximumBytes).contains(maximumByteCount) else {
            throw SceneSnapshotRenderTargetError.invalidResidencyBudget
        }
        self.maximumByteCount = maximumByteCount
    }

    func reserve(_ byteCount: Int) throws -> Reservation {
        guard byteCount > 0 else { throw SceneSnapshotRenderTargetError.allocationFailed }
        lock.lock()
        defer { lock.unlock() }
        let (nextBytes, overflow) = currentBytes.addingReportingOverflow(byteCount)
        guard !overflow, nextBytes <= maximumByteCount else {
            throw SceneSnapshotRenderTargetError.residencyBudgetExceeded(limit: maximumByteCount)
        }
        currentBytes = nextBytes
        peakBytes = max(peakBytes, currentBytes)
        return Reservation(owner: self, byteCount: byteCount)
    }

    fileprivate func resize(_ reservation: Reservation, to byteCount: Int) throws {
        guard byteCount > 0 else { throw SceneSnapshotRenderTargetError.allocationFailed }
        lock.lock()
        defer { lock.unlock() }
        if byteCount > reservation.byteCount {
            let increase = byteCount - reservation.byteCount
            let (nextBytes, overflow) = currentBytes.addingReportingOverflow(increase)
            guard !overflow, nextBytes <= maximumByteCount else {
                throw SceneSnapshotRenderTargetError.residencyBudgetExceeded(limit: maximumByteCount)
            }
            currentBytes = nextBytes
            peakBytes = max(peakBytes, currentBytes)
        } else {
            currentBytes -= reservation.byteCount - byteCount
        }
        reservation.byteCount = byteCount
    }

    fileprivate func release(_ reservation: Reservation) {
        lock.lock()
        defer { lock.unlock() }
        precondition(reservation.byteCount <= currentBytes, "Scene target reservation accounting underflow")
        currentBytes -= reservation.byteCount
    }

    final class Reservation {
        private let owner: SceneSnapshotRenderTargetResidencyBudget
        fileprivate var byteCount: Int

        fileprivate init(owner: SceneSnapshotRenderTargetResidencyBudget, byteCount: Int) {
            self.owner = owner
            self.byteCount = byteCount
        }

        func resize(to byteCount: Int) throws {
            try owner.resize(self, to: byteCount)
        }

        func retain(on texture: any MTLTexture) {
            retain(on: texture as AnyObject)
        }

        func retain(on heap: any MTLHeap) {
            retain(on: heap as AnyObject)
        }

        private func retain(on object: AnyObject) {
            let key = Unmanaged.passUnretained(SceneTargetResidencyAssociationKey.shared).toOpaque()
            objc_setAssociatedObject(object, key, self, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }

        deinit {
            owner.release(self)
        }
    }
}

private final class SceneTargetResidencyAssociationKey: NSObject, @unchecked Sendable {
    static let shared = SceneTargetResidencyAssociationKey()
}
