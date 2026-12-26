/// A cut-aligned edit list driven by an absolute played PCM frame.
/// IDs name resources in the caller's catalog. No handles or callbacks are retained.
public struct CinematicTimeline: Sendable {
    public struct Shot: Equatable, Sendable {
        public let frames: UInt64
        public let camera: UInt32
        public let animation, audio, dialogue: UInt32?

        public init(frames: UInt64, camera: UInt32, animation: UInt32? = nil,
                    audio: UInt32? = nil, dialogue: UInt32? = nil) {
            self.frames = frames
            self.camera = camera
            self.animation = animation
            self.audio = audio
            self.dialogue = dialogue
        }
    }

    public struct Marker: Equatable, Sendable {
        public let frame: UInt64
        public let id: UInt32

        public init(frame: UInt64, id: UInt32) {
            self.frame = frame
            self.id = id
        }
    }

    public struct Sample: Equatable, Sendable {
        public let index: Int
        public let shot: Shot
        public let localFrame: UInt64
    }

    private let shots: [Shot]
    // The transaction layer validates all declared bindings before playback.
    // This remains module-internal so games cannot mutate the authored edit.
    var authoredShots: [Shot] { shots }
    private let ends: [UInt64]
    private let markers: [Marker]
    private var nextMarker = 0
    var consumedMarkerCount: Int { nextMarker }
    public let sampleRate: Int
    public let duration: UInt64
    public private(set) var frame: UInt64 = 0
    public var paused = false
    public var interrupted = false

    public var logicalBytes: Int {
        shots.count * (MemoryLayout<Shot>.stride + MemoryLayout<UInt64>.stride)
            + markers.count * MemoryLayout<Marker>.stride
    }

    public init?(sampleRate: Int, shots: [Shot], markers: [Marker] = []) {
        guard (8000...192000).contains(sampleRate), (1...256).contains(shots.count),
              markers.count <= 256 else { return nil }
        let limit = UInt64(sampleRate) * 600
        var total: UInt64 = 0
        var ends = [UInt64]()
        for shot in shots {
            guard shot.frames > 0, shot.frames <= limit - total else { return nil }
            total += shot.frames
            ends.append(total)
        }
        var previous: UInt64 = 0
        var ids = Set<UInt32>()
        for marker in markers {
            guard marker.frame > previous, marker.frame <= total, ids.insert(marker.id).inserted else { return nil }
            previous = marker.frame
        }
        self.sampleRate = sampleRate
        self.shots = shots
        self.ends = ends
        self.markers = markers
        duration = total
    }

    /// Pause retains the still. Interruption and completion release all active bindings.
    public var sample: Sample? {
        guard !interrupted, frame < duration else { return nil }
        var low = 0, high = ends.count
        while low < high {
            let mid = (low + high) / 2
            if frame < ends[mid] { high = mid } else { low = mid + 1 }
        }
        return Sample(index: low, shot: shots[low], localFrame: frame - (low == 0 ? 0 : ends[low - 1]))
    }

    /// Deliver each crossed marker once per run. A rejected update returns nil
    /// without changing the cursor. An accepted update may return an empty slice.
    public mutating func advance(to target: UInt64) -> ArraySlice<Marker>? {
        guard !paused, !interrupted, target >= frame, target <= duration else { return nil }
        let start = nextMarker
        move(to: target)
        return markers[start..<nextMarker]
    }

    /// Scrubbing never fires or rearms markers, even when paused.
    public mutating func seek(to target: UInt64) -> Bool {
        guard !interrupted, target <= duration else { return false }
        move(to: target)
        return true
    }

    private mutating func move(to target: UInt64) {
        frame = target
        while nextMarker < markers.count, markers[nextMarker].frame <= target { nextMarker += 1 }
    }

    /// Restore a committed marker high-water count, which may be ahead
    /// of the cursor after a backward scrub.
    mutating func restore(frame target: UInt64, consumedMarkers: Int, paused: Bool) -> Bool {
        guard target <= duration, (0...markers.count).contains(consumedMarkers),
              consumedMarkers == markers.count || markers[consumedMarkers].frame > target
        else { return false }
        frame = target
        nextMarker = consumedMarkers
        self.paused = paused
        interrupted = true
        return true
    }

    /// Both controls preserve the owner's pause and interruption flags.
    public mutating func skip() { move(to: duration) }
    public mutating func restart() { frame = 0; nextMarker = 0 }
}
