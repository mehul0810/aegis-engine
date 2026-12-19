import Foundation
import simd

/// One moving contact transfers moisture from a wet receiver to dry receivers.
/// Positions are in local metres. The caller supplies actual contact events and
/// clears the history on a teleport or local-origin change.
public struct SurfaceTransfer: Sendable {
    public struct Mark: Sendable, Equatable {
        public let center: SIMD2<Float>
        public let heading: Float
        public let contactID: UInt64?
        public fileprivate(set) var strength: Float
    }
    public static let capacity = 8
    public private(set) var marks: [Mark] = []
    public private(set) var moisture: Float = 0
    public init() {}

    mutating func discardMarks(for contactIDs: Set<UInt64>) {
        marks.removeAll { $0.contactID.map(contactIDs.contains) ?? false }
    }

    /// Half lives of two seconds on the moving contact and eight on the floor.
    @discardableResult
    public mutating func advance(seconds: Float) -> Bool {
        guard seconds.isFinite, seconds >= 0 else { return false }
        moisture *= exp2(-seconds / 2)
        let decay = exp2(-seconds / 8)
        for i in marks.indices { marks[i].strength *= decay }
        marks.removeAll { $0.strength < 0.01 }
        return true
    }

    @discardableResult
    public mutating func touch(at center: SIMD2<Float>, heading: Float, wetness: Float) -> Bool {
        touch(at: center, heading: heading, wetness: wetness, contactID: nil)
    }

    mutating func touch(at center: SIMD2<Float>, heading: Float, wetness: Float, contactID: UInt64?) -> Bool {
        guard center.x.isFinite, center.y.isFinite, heading.isFinite, (0...1).contains(wetness) else {
            return false
        }
        let excess = max(0, moisture - wetness)
        if excess >= 0.01 {
            if marks.count == Self.capacity { marks.removeFirst() }
            marks.append(Mark(center: center, heading: heading, contactID: contactID, strength: excess))
        }
        moisture = max(wetness, moisture - 0.25 * excess)
        return true
    }
}
