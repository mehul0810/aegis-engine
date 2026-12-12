import AegisCore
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
    private let sharedBudget: ResourceResidencyBudget?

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

    public convenience init(maximumByteCount: Int = SceneSnapshotRenderTargetResidencyBudget.defaultMaximumBytes) throws {
        try self.init(maximumByteCount: maximumByteCount, sharedBudget: nil)
    }

    /// Optionally share the heap estimate with other resource owners. This counts
    /// device-reported heap bytes, not physical memory or driver overhead.
    public init(maximumByteCount: Int, sharedBudget: ResourceResidencyBudget?) throws {
        guard (0...SceneSnapshotRenderTargetResidencyBudget.maximumBytes).contains(maximumByteCount) else {
            throw SceneSnapshotRenderTargetError.invalidResidencyBudget
        }
        self.maximumByteCount = maximumByteCount
        self.sharedBudget = sharedBudget
    }

    func reserve(_ byteCount: Int) throws -> Reservation {
        guard byteCount > 0 else { throw SceneSnapshotRenderTargetError.allocationFailed }
        lock.lock()
        defer { lock.unlock() }
        let (nextBytes, overflow) = currentBytes.addingReportingOverflow(byteCount)
        guard !overflow, nextBytes <= maximumByteCount else {
            throw SceneSnapshotRenderTargetError.residencyBudgetExceeded(limit: maximumByteCount)
        }
        let lease: ResourceResidencyLease?
        do {
            lease = try sharedBudget?.admit(ResourceResidencyEstimate(logicalByteCount: 0,
                                                                       estimatedByteCount: byteCount)!, to: .resident)
        } catch {
            throw SceneSnapshotRenderTargetError.sharedResidencyBudgetExceeded
        }
        currentBytes = nextBytes
        peakBytes = max(peakBytes, currentBytes)
        return Reservation(owner: self, byteCount: byteCount, lease: lease)
    }

    fileprivate func resize(_ reservation: Reservation, to byteCount: Int) throws {
        guard byteCount > 0 else { throw SceneSnapshotRenderTargetError.allocationFailed }
        lock.lock()
        defer { lock.unlock() }
        let (base, underflow) = currentBytes.subtractingReportingOverflow(reservation.byteCount)
        let (nextBytes, overflow) = base.addingReportingOverflow(byteCount)
        guard !underflow, !overflow, nextBytes <= maximumByteCount else {
            throw SceneSnapshotRenderTargetError.residencyBudgetExceeded(limit: maximumByteCount)
        }
        if let lease = reservation.lease, let sharedBudget {
            do {
                guard try sharedBudget.transition(lease, to: .resident,
                                                 estimate: ResourceResidencyEstimate(logicalByteCount: 0,
                                                                                    estimatedByteCount: byteCount)!) else {
                    throw SceneSnapshotRenderTargetError.sharedResidencyBudgetExceeded
                }
            } catch {
                throw SceneSnapshotRenderTargetError.sharedResidencyBudgetExceeded
            }
        }
        currentBytes = nextBytes
        peakBytes = max(peakBytes, currentBytes)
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
        fileprivate let lease: ResourceResidencyLease?

        fileprivate init(owner: SceneSnapshotRenderTargetResidencyBudget, byteCount: Int,
                         lease: ResourceResidencyLease?) {
            self.owner = owner
            self.byteCount = byteCount
            self.lease = lease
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
