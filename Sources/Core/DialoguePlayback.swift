/// Game-owned, locale-specific cues. Localizations sharing a revision must
/// retain the same node order, choice order and PCM timing.
public struct DialoguePlayback: Sendable {
    public struct Line: Sendable {
        public let caption: String
        public let frames: UInt64
        public let choices: [Int]

        public init?(caption: String, frames: UInt64, choices: [Int] = []) {
            guard !caption.isEmpty, caption.utf8.prefix(257).count <= 256,
                  frames > 0, choices.count <= 12, Set(choices).count == choices.count else { return nil }
            self.caption = caption
            self.frames = frames
            self.choices = choices
        }
    }

    public struct Cursor: Codable, Equatable, Sendable {
        public let revision: UInt64
        public let sampleRate: Int
        public let node: Int
        public let frame: UInt64
        public let interrupted: Bool
    }

    private let lines: [Line]
    public private(set) var cursor: Cursor
    public var line: Line { lines[cursor.node] }
    public var caption: String? {
        cursor.interrupted || cursor.frame == line.frames ? nil : line.caption
    }

    public init?(revision: UInt64, lines: [Line], sampleRate: Int, restoring saved: Cursor? = nil) {
        guard revision != 0, (1...256).contains(lines.count), (8000...192000).contains(sampleRate),
              lines.allSatisfy({ $0.frames <= UInt64(sampleRate) * 600 &&
                  $0.choices.allSatisfy(lines.indices.contains) }) else { return nil }
        let start = saved ?? Cursor(revision: revision, sampleRate: sampleRate, node: 0, frame: 0, interrupted: false)
        guard start.revision == revision, start.sampleRate == sampleRate, lines.indices.contains(start.node),
              start.frame <= lines[start.node].frames else { return nil }
        self.lines = lines
        cursor = start
    }

    /// Absolute played frame within this line. Seeking backwards is explicit.
    public mutating func seek(to frame: UInt64) -> Bool {
        guard !cursor.interrupted, frame <= line.frames else { return false }
        cursor = Cursor(revision: cursor.revision, sampleRate: cursor.sampleRate, node: cursor.node, frame: frame, interrupted: false)
        return true
    }

    public mutating func setInterrupted(_ value: Bool) {
        cursor = Cursor(revision: cursor.revision, sampleRate: cursor.sampleRate, node: cursor.node, frame: cursor.frame, interrupted: value)
    }

    public mutating func choose(_ index: Int) -> Bool {
        guard !cursor.interrupted, cursor.frame == line.frames, line.choices.indices.contains(index)
        else { return false }
        cursor = Cursor(revision: cursor.revision, sampleRate: cursor.sampleRate, node: line.choices[index], frame: 0, interrupted: false)
        return true
    }
}
