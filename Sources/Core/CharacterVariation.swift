/// Bounded, repeatable adjustments to an authored character. An actor's
/// controls depend on its stable ID, the seed and the caller's calibration.
/// Store the resulting offsets for edited actors. Different inputs can collide.
public struct CharacterVariation: Sendable {
    public struct Control: Sendable {
        fileprivate let key: String
        fileprivate let stream: UInt64
        fileprivate let group: UInt32
        fileprivate let centers: [Int]
        fileprivate let spread: Int

        /// Controls in a group share the same column of their authored centers.
        /// Spread adds an independent signed offset on either side of that center.
        public init?(key: String, group: UInt32, centers: [Int], spread: Int) {
            let bytes = Array(key.utf8.prefix(49))
            guard (1...48).contains(bytes.count), bytes.allSatisfy({ byte in
                switch byte {
                case 65...90, 97...122, 48...57, 45, 46, 95: true
                default: false
                }
            }), group > 0, (1...32).contains(centers.count), (0...100).contains(spread),
                  centers.allSatisfy({ (spread - 100 ... 100 - spread).contains($0) }) else { return nil }
            self.key = String(decoding: bytes, as: UTF8.self)
            // Stable FNV-1a stream label. Swift's randomized hashValue would
            // change the same character on the next launch.
            stream = bytes.reduce(UInt64(0xcbf29ce484222325)) { ($0 ^ UInt64($1)) &* 0x100000001b3 }
            self.group = group
            // Keep only the validated elements, even when the caller reserved
            // a larger array while authoring the profile.
            self.centers = centers.withUnsafeBufferPointer { Array($0) }
            self.spread = spread
        }
    }

    private let controls: [Control]

    public init?(controls: [Control], version: UInt8 = 1) {
        guard version == 1, (1...128).contains(controls.count) else { return nil }
        var keys = Set<String>()
        var sizes = [UInt32: Int]()
        for control in controls {
            guard keys.insert(control.key).inserted,
                  (sizes[control.group] ?? control.centers.count) == control.centers.count else { return nil }
            sizes[control.group] = control.centers.count
        }
        self.controls = controls.withUnsafeBufferPointer { Array($0) }
    }

    /// Returns signed values in −100...100. Each block of N consecutive
    /// IDs starting at 1, N+1, ... uses each of a group's N columns once.
    /// No list of actors, mutable random state or traversal order is needed.
    public func offsets(seed: UInt64, actorID: UInt64) -> [String: Int]? {
        guard actorID != 0 else { return nil }
        let variation = Self.mix(Self.mix(seed ^ 0xd1b54a32d192ed03) &+ actorID)
        let base = Self.mix(seed)
        var columns = [UInt32: Int]()
        var result = Dictionary<String, Int>(minimumCapacity: controls.count)
        for control in controls {
            let column: Int
            if let cached = columns[control.group] {
                column = cached
            } else {
                let count = UInt64(control.centers.count)
                let block = (actorID - 1) / count
                let salt = Self.mix(Self.mix(base &+ UInt64(control.group)) ^ block)
                // Trace this position backwards through a Fisher-Yates shuffle.
                // At most 31 swaps per group, with no temporary deck.
                var position = (actorID - 1) % count
                for i in 1..<count {
                    let j = Self.mix(salt &+ i) % (i + 1)
                    if position == i { position = j }
                    else if position == j { position = i }
                }
                column = Int(position)
                columns[control.group] = column
            }
            let width = UInt64(2 * control.spread + 1)
            let delta = Int(Self.mix(variation ^ control.stream) % width) - control.spread
            result[control.key] = control.centers[column] + delta
        }
        return result
    }

    // SplitMix64 with wrapping arithmetic is part of the V1 mapping.
    private static func mix(_ input: UInt64) -> UInt64 {
        var x = input &+ 0x9e3779b97f4a7c15
        x = (x ^ (x >> 30)) &* 0xbf58476d1ce4e5b9
        x = (x ^ (x >> 27)) &* 0x94d049bb133111eb
        return x ^ (x >> 31)
    }
}
