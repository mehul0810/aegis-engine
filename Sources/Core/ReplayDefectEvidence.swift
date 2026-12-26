import CryptoKit
import Foundation

/// Bounded opt-in observation envelope around an existing ReplaySession.
/// Stores scoped pixel digests, not images, and numeric trace codes, not
/// arbitrary strings, logs or payloads.
public struct ReplayDefectEvidence: Sendable {
    public enum Failure: Error, Equatable { case bounds, malformed }
    public enum CaptureMode: UInt8, Sendable { case headlessReadback = 1, displayedReadback = 2 }
    public enum PixelFormat: UInt8, Sendable { case rgba8SRGB = 1, rgba8Linear = 2 }
    public enum TracePhase: UInt8, Sendable { case simulation = 1, presentation = 2 }

    public struct Region: Equatable, Sendable {
        public let outputWidth, outputHeight, x, y, width, height: UInt16
        public init?(outputWidth: UInt16, outputHeight: UInt16, x: UInt16, y: UInt16,
                     width: UInt16, height: UInt16) {
            guard (1...16_384).contains(outputWidth), (1...16_384).contains(outputHeight),
                  width > 0, height > 0, x <= outputWidth, y <= outputHeight,
                  width <= outputWidth - x, height <= outputHeight - y,
                  Int(width) * Int(height) <= 262_144 else { return nil }
            self.outputWidth = outputWidth; self.outputHeight = outputHeight
            self.x = x; self.y = y; self.width = width; self.height = height
        }
    }

    public struct Capture: Equatable, Sendable {
        public let frame: UInt32
        public let scope: UInt16
        public let mode: CaptureMode
        public let format: PixelFormat
        public let region: Region
        public let digest: [UInt8]

        /// Hash tightly packed, caller-authorized RGBA8 bytes in the declared
        /// crop's row order. The envelope retains neither pixels nor file paths.
        public init?(frame: UInt32, scope: UInt16, mode: CaptureMode, format: PixelFormat,
                     region: Region, pixels: Data) {
            guard pixels.count == Int(region.width) * Int(region.height) * 4 else { return nil }
            self.init(frame: frame, scope: scope, mode: mode, format: format,
                      region: region, digest: Array(SHA256.hash(data: pixels)))
        }

        fileprivate init?(frame: UInt32, scope: UInt16, mode: CaptureMode, format: PixelFormat,
                          region: Region, digest: [UInt8]) {
            guard frame > 0, scope > 0, digest.count == 32 else { return nil }
            self.frame = frame; self.scope = scope; self.mode = mode; self.format = format
            self.region = region; self.digest = digest
        }
    }

    /// Stable consumer-defined numeric codes. Do not encode personal data
    /// or private content into code/ordinal fields.
    public struct Trace: Equatable, Sendable {
        public let frame, tick: UInt32
        public let ordinal, subsystem, code: UInt16
        public let phase: TracePhase
        public init(frame: UInt32, tick: UInt32, ordinal: UInt16, subsystem: UInt16,
                    code: UInt16, phase: TracePhase) {
            self.frame = frame; self.tick = tick; self.ordinal = ordinal
            self.subsystem = subsystem; self.code = code; self.phase = phase
        }
    }

    public struct Divergence: Encodable, Equatable, Sendable {
        public enum Family: String, Encodable, Equatable, Sendable { case state, trace, image }
        public enum Kind: String, Encodable, Equatable, Sendable { case changed, missing, unexpected, incompatible }
        public let frame, tick: UInt32
        public let family: Family
        public let kind: Kind
        public let stateSubsystem: String?
        public let numericScope: UInt16?
        public let traceOrdinal: UInt16?
    }

    public struct Report: Encodable, Sendable {
        public let schemaVersion = 1
        public let status: String
        public let first: Divergence?
    }

    public static let maximumCaptures = 256
    public static let maximumTraceEvents = 4096
    public static let maximumEncodedBytes = 3 * 1024 * 1024
    private static let magic = Array("AEGDEF01".utf8)
    public let session: ReplaySession
    public let captures: [Capture]
    public let traces: [Trace]

    public init(session: ReplaySession, captures: [Capture], traces: [Trace]) throws {
        guard !captures.isEmpty || !traces.isEmpty else { throw Failure.malformed }
        try Self.validate(captures: captures, traces: traces, timeline: session.timeline, complete: true)
        self.session = session
        self.captures = captures.withUnsafeBufferPointer { Array($0) }
        self.traces = traces.withUnsafeBufferPointer { Array($0) }
    }

    public struct CaptureRequest: Sendable {
        public let frame: UInt32
        public let scope: UInt16
        public let mode: CaptureMode
        public let format: PixelFormat
        public let region: Region

        public init(frame: UInt32, scope: UInt16, mode: CaptureMode, format: PixelFormat, region: Region) {
            self.frame = frame
            self.scope = scope
            self.mode = mode
            self.format = format
            self.region = region
        }
    }

    public enum RecordingFailure: Error, Equatable { case readback, readbackBudget, cancelled }
    public static let maximumTotalReadbackBytes = maximumCaptures * 262_144 * 4

    /// Synchronous, off the render thread. The caller owns readback and resource cleanup.
    /// A disabled recording returns nil. Failed recordings never return partial evidence.
    public static func record(enabled: Bool, session: ReplaySession, requests: [CaptureRequest],
                              traces: [Trace],
                              maximumReadbackBytes: Int = maximumTotalReadbackBytes,
                              cancelled: () -> Bool = { false },
                              readback: (CaptureRequest) -> Data?) throws -> Self? {
        guard enabled else { return nil }
        try validateSchedule(requests, timeline: session.timeline) { ($0.frame, $0.scope) }
        try validateTraces(traces, timeline: session.timeline, complete: true)
        guard (0...maximumTotalReadbackBytes).contains(maximumReadbackBytes) else {
            throw RecordingFailure.readbackBudget
        }
        // Freeze the cumulative readback/hash cost before the first GPU
        // callback, not just the retained digest count.
        var remaining = maximumReadbackBytes
        for request in requests {
            let bytes = Int(request.region.width) * Int(request.region.height) * 4
            guard bytes <= remaining else { throw RecordingFailure.readbackBudget }
            remaining -= bytes
        }
        guard !cancelled() else { throw RecordingFailure.cancelled }
        let captures = try requests.map { request in
            guard !cancelled() else { throw RecordingFailure.cancelled }
            guard let pixels = readback(request),
                  let capture = Capture(frame: request.frame, scope: request.scope, mode: request.mode,
                                        format: request.format, region: request.region, pixels: pixels)
            else { throw RecordingFailure.readback }
            guard !cancelled() else { throw RecordingFailure.cancelled }
            return capture
        }
        guard !cancelled() else { throw RecordingFailure.cancelled }
        return try Self(session: session, captures: captures, traces: traces)
    }

    private static func validateSchedule<T>(_ items: [T], timeline: ReplayTimeline,
                                            key: (T) -> (UInt32, UInt16)) throws {
        guard items.count <= maximumCaptures else { throw Failure.bounds }
        var prior: (UInt32, UInt16)?
        for item in items {
            let current = key(item)
            guard current.0 > 0, current.0 <= UInt32(timeline.frames.count), current.1 > 0,
                  prior.map({ $0 < current }) ?? true else { throw Failure.malformed }
            prior = current
        }
    }

    private static func validate(captures: [Capture], traces: [Trace], timeline: ReplayTimeline,
                                 complete: Bool) throws {
        try validateSchedule(captures, timeline: timeline) { ($0.frame, $0.scope) }
        try validateTraces(traces, timeline: timeline, complete: complete)
    }

    private static func validateTraces(_ traces: [Trace], timeline: ReplayTimeline, complete: Bool) throws {
        guard traces.count <= maximumTraceEvents else { throw Failure.bounds }
        var previousTrace: Trace?
        for trace in traces {
            guard trace.frame > 0, trace.frame <= UInt32(timeline.frames.count), trace.subsystem != 0,
                  trace.code != 0, trace.ordinal < UInt16(maximumTraceEvents) else { throw Failure.malformed }
            let frame = Int(trace.frame) - 1
            let previousTick = frame == 0 ? 0 : timeline.frames[frame - 1].lastTick
            let endTick = timeline.frames[frame].lastTick
            switch trace.phase {
            case .simulation:
                guard trace.tick > previousTick, trace.tick <= endTick else { throw Failure.malformed }
            case .presentation:
                guard trace.tick == endTick else { throw Failure.malformed }
            }
            if let prior = previousTrace, prior.frame == trace.frame {
                guard prior.ordinal < trace.ordinal, prior.tick <= trace.tick,
                      prior.phase.rawValue <= trace.phase.rawValue,
                      !complete || trace.ordinal == prior.ordinal + 1 else { throw Failure.malformed }
            } else {
                guard previousTrace.map({ $0.frame < trace.frame }) ?? true,
                      !complete || trace.ordinal == 0 else { throw Failure.malformed }
            }
            previousTrace = trace
        }
    }

    private func captureDifference(actual: [Capture]) -> Divergence? {
        var i = 0, j = 0
        while i < captures.count || j < actual.count {
            let expected = i < captures.count ? captures[i] : nil
            let found = j < actual.count ? actual[j] : nil
            let capture: Capture
            let kind: Divergence.Kind
            if let expected, let found, (expected.frame, expected.scope) == (found.frame, found.scope) {
                if expected == found { i += 1; j += 1; continue }
                capture = expected
                kind = expected.mode == found.mode && expected.region == found.region && expected.format == found.format
                    ? .changed : .incompatible
            } else if let expected, found.map({ (expected.frame, expected.scope) < ($0.frame, $0.scope) }) ?? true {
                capture = expected; kind = .missing
            } else if let found { capture = found; kind = .unexpected }
            else { return nil }
            return .init(frame: capture.frame, tick: session.timeline.frames[Int(capture.frame) - 1].lastTick,
                family: .image, kind: kind, stateSubsystem: nil, numericScope: capture.scope, traceOrdinal: nil)
        }
        return nil
    }

    private func traceDifference(actual: [Trace]) -> Divergence? {
        var i = 0, j = 0
        while i < traces.count || j < actual.count {
            let expected = i < traces.count ? traces[i] : nil
            let found = j < actual.count ? actual[j] : nil
            let trace: Trace
            let kind: Divergence.Kind
            if let expected, let found, (expected.frame, expected.ordinal) == (found.frame, found.ordinal) {
                if expected == found { i += 1; j += 1; continue }
                trace = expected.tick <= found.tick ? expected : found; kind = .changed
            } else if let expected, found.map({ (expected.frame, expected.ordinal) < ($0.frame, $0.ordinal) }) ?? true {
                trace = expected; kind = .missing
            } else if let found { trace = found; kind = .unexpected }
            else { return nil }
            return .init(frame: trace.frame, tick: trace.tick, family: .trace, kind: kind,
                         stateSubsystem: nil, numericScope: trace.subsystem, traceOrdinal: trace.ordinal)
        }
        return nil
    }

    /// Compare against a rerun of this exact session and capture schedule.
    /// Reports the earliest frame/tick, then state before trace before image.
    /// Raw checkpoint values and pixel digests are not included in reports.
    public func compare(actualCheckpoints: [ReplayStateCheckpoint], actualCaptures: [Capture],
                        actualTraces: [Trace]) throws -> Report {
        try Self.validate(captures: actualCaptures, traces: actualTraces, timeline: session.timeline, complete: false)
        let state = try session.compare(actual: actualCheckpoints)
        var differences = [Divergence]()
        if let first = state.first, let frame = state.frame {
            let kind: Divergence.Kind
            switch first.kind {
            case .stateChanged: kind = .changed
            case .missingFromActual: kind = .missing
            case .unexpectedInActual: kind = .unexpected
            }
            differences.append(.init(frame: UInt32(frame), tick: first.tick, family: .state, kind: kind,
                stateSubsystem: first.subsystem, numericScope: nil, traceOrdinal: nil))
        }
        if let trace = traceDifference(actual: actualTraces) { differences.append(trace) }
        if let capture = captureDifference(actual: actualCaptures) { differences.append(capture) }
        // Append order breaks equal frame/tick ties.
        let first = differences.enumerated().min {
            ($0.element.frame, $0.element.tick, $0.offset) < ($1.element.frame, $1.element.tick, $1.offset)
        }?.element
        return .init(status: first == nil ? "matched" : "diverged", first: first)
    }

    /// Binary envelope: original session bytes + bounded fixed records + SHA256.
    public func encoded() throws -> Data {
        let inner = try session.encoded()
        var result = Data(Self.magic)
        func put(_ value: UInt64, _ width: Int) {
            for i in (0..<width).reversed() { result.append(UInt8(truncatingIfNeeded: value >> (8 * i))) }
        }
        put(UInt64(inner.count), 4); put(UInt64(captures.count), 2); put(UInt64(traces.count), 2)
        result.append(inner)
        for capture in captures {
            put(UInt64(capture.frame), 4); put(UInt64(capture.scope), 2)
            result.append(capture.mode.rawValue); result.append(capture.format.rawValue)
            for field in [capture.region.outputWidth, capture.region.outputHeight, capture.region.x,
                          capture.region.y, capture.region.width, capture.region.height] { put(UInt64(field), 2) }
            result.append(contentsOf: capture.digest)
        }
        for trace in traces {
            put(UInt64(trace.frame), 4); put(UInt64(trace.tick), 4); put(UInt64(trace.ordinal), 2)
            put(UInt64(trace.subsystem), 2); put(UInt64(trace.code), 2); result.append(trace.phase.rawValue)
        }
        guard result.count <= Self.maximumEncodedBytes - 32 else { throw Failure.bounds }
        result.append(contentsOf: SHA256.hash(data: result))
        return result
    }

    public init(data: Data, expectedEngineID: [UInt8], expectedAssetID: [UInt8]) throws {
        guard (48...Self.maximumEncodedBytes).contains(data.count),
              SHA256.hash(data: data.dropLast(32)).elementsEqual(data.suffix(32)) else { throw Failure.malformed }
        var cursor = Cursor(bytes: Array(data.dropLast(32)))
        guard cursor.take(8) == Self.magic, let innerLength = cursor.integer(4),
              innerLength <= UInt64(ReplaySession.maximumEncodedBytes),
              let captureCount = cursor.integer(2), captureCount <= UInt64(Self.maximumCaptures),
              let traceCount = cursor.integer(2), traceCount <= UInt64(Self.maximumTraceEvents),
              let inner = cursor.take(Int(innerLength)) else { throw Failure.malformed }
        let session = try ReplaySession(data: Data(inner), expectedEngineID: expectedEngineID,
                                        expectedAssetID: expectedAssetID)
        var captures = [Capture](); captures.reserveCapacity(Int(captureCount))
        for _ in 0..<Int(captureCount) {
            guard let frame = cursor.integer(4), let scope = cursor.integer(2),
                  let modeValue = cursor.integer(1), let mode = CaptureMode(rawValue: UInt8(modeValue)),
                  let formatValue = cursor.integer(1), let format = PixelFormat(rawValue: UInt8(formatValue)),
                  let ow = cursor.integer(2), let oh = cursor.integer(2), let x = cursor.integer(2),
                  let y = cursor.integer(2), let w = cursor.integer(2), let h = cursor.integer(2),
                  let region = Region(outputWidth: UInt16(ow), outputHeight: UInt16(oh), x: UInt16(x),
                                      y: UInt16(y), width: UInt16(w), height: UInt16(h)),
                  let digest = cursor.take(32),
                  let capture = Capture(frame: UInt32(frame), scope: UInt16(scope), mode: mode,
                                        format: format, region: region, digest: digest) else { throw Failure.malformed }
            captures.append(capture)
        }
        var traces = [Trace](); traces.reserveCapacity(Int(traceCount))
        for _ in 0..<Int(traceCount) {
            guard let frame = cursor.integer(4), let tick = cursor.integer(4),
                  let ordinal = cursor.integer(2), let subsystem = cursor.integer(2),
                  let code = cursor.integer(2), let phaseValue = cursor.integer(1),
                  let phase = TracePhase(rawValue: UInt8(phaseValue)) else { throw Failure.malformed }
            traces.append(.init(frame: UInt32(frame), tick: UInt32(tick), ordinal: UInt16(ordinal),
                                subsystem: UInt16(subsystem), code: UInt16(code), phase: phase))
        }
        guard cursor.offset == cursor.bytes.count else { throw Failure.malformed }
        try self.init(session: session, captures: captures, traces: traces)
    }

    private struct Cursor {
        let bytes: [UInt8]
        var offset = 0
        mutating func take(_ count: Int) -> [UInt8]? {
            guard count >= 0, count <= bytes.count - offset else { return nil }
            defer { offset += count }
            return Array(bytes[offset..<offset + count])
        }
        mutating func integer(_ count: Int) -> UInt64? {
            take(count)?.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        }
    }
}
