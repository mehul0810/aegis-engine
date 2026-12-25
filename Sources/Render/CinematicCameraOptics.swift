import AegisCore
import simd

/// An opt-in bounded spatial reference/preview of camera optics for
/// CPU-authored scene-linear radiance, before the display resolve and UI.
/// It consumes validated motion evidence but never accumulates old color.
public struct CinematicCameraOptics: Sendable {
    public static let maximumPixels = 262_144
    public static let maximumDimension = 1_024

    public struct Shutter: Sendable {
        public let angleDegrees: Float
        public let maximumLengthPixels: Int
        public let maximumTaps: Int

        /// 180 degrees exposes half the recorded frame displacement.
        public init?(angleDegrees: Float, maximumLengthPixels: Int, maximumTaps: Int) {
            guard (0...360).contains(angleDegrees), (1...16).contains(maximumLengthPixels),
                  (2...17).contains(maximumTaps) else { return nil }
            self.angleDegrees = angleDegrees
            self.maximumLengthPixels = maximumLengthPixels
            self.maximumTaps = maximumTaps
        }

        /// The vector points from current to previous in unjittered input pixels.
        public func displacement(_ motion: SIMD2<Float>) -> SIMD2<Float>? {
            guard motion.x.isFinite, motion.y.isFinite else { return nil }
            let vector = SIMD2<Double>(motion) * (Double(angleDegrees) / 360)
            let length = simd_length(vector)
            let scale = length > Double(maximumLengthPixels) ? Double(maximumLengthPixels) / length : 1
            return SIMD2<Float>(vector * scale)
        }
    }

    public struct Focus: Sendable {
        public let focalLengthMM, fNumber, sensorWidthMM, focusDistanceMetres: Float
        public let maximumRadiusPixels, rings: Int

        /// Thin-lens geometry in millimetres; focus and view distances are metres.
        public init?(focalLengthMM: Float, fNumber: Float, sensorWidthMM: Float,
                     focusDistanceMetres: Float, maximumRadiusPixels: Int, rings: Int) {
            guard (8...300).contains(focalLengthMM), (0.95...32).contains(fNumber),
                  (8...70).contains(sensorWidthMM), focusDistanceMetres.isFinite,
                  focusDistanceMetres > focalLengthMM / 1_000 + 0.001,
                  focusDistanceMetres <= 1_000_000, (1...8).contains(maximumRadiusPixels),
                  (1...2).contains(rings) else { return nil }
            self.focalLengthMM = focalLengthMM
            self.fNumber = fNumber
            self.sensorWidthMM = sensorWidthMM
            self.focusDistanceMetres = focusDistanceMetres
            self.maximumRadiusPixels = maximumRadiusPixels
            self.rings = rings
        }

        /// Radius of the circle of confusion projected onto the input width.
        /// Uses positive linear view depth, not normalized device depth.
        public func radius(viewDepthMetres: Float, width: Int) -> Float? {
            guard viewDepthMetres.isFinite, viewDepthMetres > 0,
                  (1...CinematicCameraOptics.maximumDimension).contains(width) else { return nil }
            let focal = Double(focalLengthMM)
            let distance = Double(viewDepthMetres) * 1_000
            let focus = Double(focusDistanceMetres) * 1_000
            let diameter = focal * focal / (Double(fNumber) * (focus - focal)) * abs((distance - focus) / distance)
            return Float(min(Double(maximumRadiusPixels), diameter * Double(width) / (2 * Double(sensorWidthMM))))
        }
    }

    /// A bounded per-pixel field tied to the completed projection frames.
    /// Nil vectors represent invalid/newly revealed/unsupported samples.
    public struct MotionField: Sendable {
        public let current, previous: TemporalHistoryFrameKey
        public let currentSequence, previousSequence: UInt64
        fileprivate let vectors: [SIMD2<Float>?]

        public init?(current: TemporalHistoryFrameKey, previous: TemporalHistoryFrameKey,
                     currentSequence: UInt64, previousSequence: UInt64, vectors: [SIMD2<Float>?]) {
            guard currentSequence > previousSequence, currentSequence - previousSequence == 1,
                  let count = CinematicCameraOptics.pixelCount(current), vectors.count == count,
                  vectors.capacity <= CinematicCameraOptics.maximumPixels,
                  vectors.allSatisfy({ value in value.map { $0.x.isFinite && $0.y.isFinite } ?? true })
            else { return nil }
            self.current = current
            self.previous = previous
            self.currentSequence = currentSequence
            self.previousSequence = previousSequence
            self.vectors = vectors
        }

        /// Use the existing sampled geometry decision and projected, unjittered
        /// vectors. A caller must not reinterpret arbitrary color history as motion.
        public static func vector(current: SceneTemporalSample, previous: SceneTemporalSample?,
                                  eligibility: TemporalHistorySampleDecision,
                                  invalidation: TemporalHistoryResetReason? = nil) -> SIMD2<Float>? {
            guard eligibility == .eligibleBySampledGeometry else { return nil }
            return current.motion(from: previous, invalidation: invalidation)
        }
    }

    public enum MotionStatus: Equatable, Sendable {
        case disabled, reducedMotion, historyUnavailable, fieldUnavailable, sampled
    }

    public struct Result: Sendable {
        public let radiance: [SIMD3<Float>]
        public let history: TemporalHistoryFrameDecision
        public let motionStatus: MotionStatus
        /// Counts are sampled centers with a nonzero discrete off-center contribution.
        public let motionPixels, focusPixels: Int
        public let maximumMotionLength, maximumFocusRadius: Float
    }

    public let shutter: Shutter?
    public let focus: Focus?
    public let absoluteDepthToleranceMetres, relativeDepthTolerance: Float

    public init?(shutter: Shutter? = nil, focus: Focus? = nil,
                 absoluteDepthToleranceMetres: Float, relativeDepthTolerance: Float) {
        guard (0...0.5).contains(absoluteDepthToleranceMetres), (0...0.1).contains(relativeDepthTolerance)
        else { return nil }
        self.shutter = shutter
        self.focus = focus
        self.absoluteDepthToleranceMetres = absoluteDepthToleranceMetres
        self.relativeDepthTolerance = relativeDepthTolerance
    }

    private static func pixelCount(_ key: TemporalHistoryFrameKey) -> Int? {
        guard (1...maximumDimension).contains(key.width), (1...maximumDimension).contains(key.height),
              key.width <= maximumPixels / key.height else { return nil }
        return key.width * key.height
    }

    /// Spatial motion filter then spatial focus filter, both reading the
    /// original depth field. No color from the previous frame is read.
    /// Reduced motion independently disables shutter blur. Missing depth is
    /// a sharp fallback; a locally invalid velocity stays sharp for motion.
    /// The caller supplies matching input radiance/depth, completed frame keys
    /// and, when available, same-frame surface IDs for motion neighbor checks.
    public func process(radiance: [SIMD3<Float>], linearDepthMetres: [Float?],
                        surfaces: [TemporalSurfaceIdentifier?]?, current: TemporalHistoryFrameKey,
                        previous: TemporalHistoryFrameKey?, currentSequence: UInt64,
                        previousSequence: UInt64?, motion: MotionField?,
                        invalidation: TemporalHistoryResetReason? = nil,
                        reducedMotion: Bool, maximumWorkingBytes: Int) -> Result? {
        guard let count = Self.pixelCount(current), radiance.count == count,
              radiance.capacity <= Self.maximumPixels, linearDepthMetres.count == count,
              linearDepthMetres.capacity <= Self.maximumPixels,
              surfaces.map({ $0.count == count && $0.capacity <= Self.maximumPixels }) ?? true,
              radiance.allSatisfy({ rgb in rgb.indices.allSatisfy { (0...65_504).contains(rgb[$0]) } }),
              linearDepthMetres.allSatisfy({ value in value.map { $0.isFinite && $0 > 0 } ?? true })
        else { return nil }

        let skipped: TemporalHistoryResetReason?
        if previous != nil {
            if let previousSequence, currentSequence > previousSequence, currentSequence - previousSequence == 1 {
                skipped = nil
            } else { skipped = .skippedFrame }
        } else { skipped = nil }
        let history = TemporalHistoryContract.frameDecision(previous: previous, current: current,
                                                              invalidation: invalidation ?? skipped)
        let motionStatus: MotionStatus
        if (shutter?.angleDegrees ?? 0) == 0 { motionStatus = .disabled }
        else if reducedMotion { motionStatus = .reducedMotion }
        else if history != .framesCompatible { motionStatus = .historyUnavailable }
        else if motion?.current != current || motion?.previous != previous
                    || motion?.currentSequence != currentSequence || motion?.previousSequence != previousSequence
                    || surfaces == nil { motionStatus = .fieldUnavailable }
        else { motionStatus = .sampled }
        let motionAllowed = motionStatus == .sampled
        let arrays = (motionAllowed ? 1 : 0) + (focus == nil ? 0 : 1)
        guard maximumWorkingBytes >= arrays * count * MemoryLayout<SIMD3<Float>>.stride else { return nil }

        let width = current.width, height = current.height
        var motionPixels = 0, focusPixels = 0
        var longest: Float = 0, largest: Float = 0

        func neighbor(_ center: Int, _ x: Int, _ y: Int, sameSurface: Bool) -> Int? {
            guard (0..<width).contains(x), (0..<height).contains(y),
                  let depth = linearDepthMetres[center] else { return nil }
            let index = y * width + x
            guard index != center, let otherDepth = linearDepthMetres[index],
                  abs(Double(depth) - Double(otherDepth)) <= Double(absoluteDepthToleranceMetres)
                    + Double(min(depth, otherDepth)) * Double(relativeDepthTolerance) else { return nil }
            if sameSurface {
                guard let a = surfaces?[center], let b = surfaces?[index],
                      a.instance == b.instance, a.generation == b.generation else { return nil }
            }
            return index
        }

        func average(_ sum: SIMD3<Float>, _ count: Int) -> SIMD3<Float> {
            let value = sum / Float(count)
            return SIMD3(min(65_504, value.x), min(65_504, value.y), min(65_504, value.z))
        }

        var blurred = radiance
        if motionAllowed, let shutter, let motion, let surfaces {
            // Allocate only the one new output array; all taps read the original input.
            for index in 0..<count {
                guard surfaces[index] != nil, linearDepthMetres[index] != nil,
                      let vector = motion.vectors[index], let displacement = shutter.displacement(vector)
                else { continue }
                let length = simd_length(displacement)
                guard length >= 0.5 else { continue }
                longest = max(longest, length)
                let taps = min(shutter.maximumTaps, Int(ceil(length)) + 1)
                let x = index % width, y = index / width
                var sum = radiance[index], admitted = 1, priorIndex = index
                for t in 1..<taps {
                    let offset = displacement * (Float(t) / Float(taps - 1))
                    guard let candidate = neighbor(index, x + Int(offset.x.rounded()), y + Int(offset.y.rounded()),
                                                  sameSurface: true), candidate != priorIndex else { continue }
                    priorIndex = candidate
                    sum += radiance[candidate]
                    admitted += 1
                }
                if admitted > 1 {
                    blurred[index] = average(sum, admitted)
                    motionPixels += 1
                }
            }
        }

        if let focus {
            let source = blurred
            // Center plus eight deterministic disk directions per ring (9/17 taps).
            let diagonal: Float = 0.70710678
            let directions: [SIMD2<Float>] = [[1,0], [-1,0], [0,1], [0,-1],
                [diagonal,diagonal], [-diagonal,diagonal], [diagonal,-diagonal], [-diagonal,-diagonal]]
            for index in 0..<count {
                guard let depth = linearDepthMetres[index], let radius = focus.radius(viewDepthMetres: depth, width: width),
                      radius >= 0.5 else { continue }
                largest = max(largest, radius)
                let x = index % width, y = index / width
                var sum = source[index], admitted = 1
                for ring in 1...focus.rings {
                    for direction in directions {
                        let offset = direction * (radius * Float(ring) / Float(focus.rings))
                        if let candidate = neighbor(index, x + Int(offset.x.rounded()), y + Int(offset.y.rounded()),
                                                    sameSurface: false) {
                            sum += source[candidate]
                            admitted += 1
                        }
                    }
                }
                if admitted > 1 {
                    blurred[index] = average(sum, admitted)
                    focusPixels += 1
                }
            }
        }
        return Result(radiance: blurred, history: history, motionStatus: motionStatus,
                      motionPixels: motionPixels, focusPixels: focusPixels,
                      maximumMotionLength: longest, maximumFocusRadius: largest)
    }
}
