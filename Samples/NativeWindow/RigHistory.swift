import AegisCore
import AegisMetal
import Foundation
import simd

/// Three sparse comparisons. Retain one completed frame and no slot pointers.
struct RigHistory {
    struct Report: Encodable {
        var pairs = 0, movingVertices = 0, reveals = 0, retained = 0, naiveGhosts = 0, fallbackGhosts = 0
        var jitterError: Float = 0
        var minimumShiftedPixels = Int.max
        var passed: Bool {
            pairs == 3 && movingVertices >= 100 && jitterError <= 0.002 && minimumShiftedPixels >= 20
                && retained > 0 && reveals >= 20 && naiveGhosts >= 20 && fallbackGhosts == 0
        }
    }
    private struct Capture {
        let vertices: SkinnedVertexHistory
        let reference: [SIMD2<Float>]
        let color, background: Data
    }
    private var previous: Capture?
    private(set) var report = Report()

    static func shift(_ tick: Int) -> SIMD2<Float>? {
        switch tick {
        case 72,264,360: [-0.25,0.25]
        case 96,288,384: [0.25,-0.25]
        default: nil
        }
    }

    mutating func measure(points: [SIMD4<Float>], view: BoxSceneSnapshot, shift: SIMD2<Float>,
                          color: Data, empty: Data, shifted: Data, shiftedEmpty: Data) throws {
        let width = 640, height = 360
        guard let instance = SceneRenderIdentifier(rawValue: 1), let origin = WorldPosition(meters: .zero),
              let key = TemporalHistoryFrameKey(view: instance, width: width, height: height,
                                                 worldOrigin: origin, cameraCutEpoch: 0),
              [color,empty,shifted,shiftedEmpty].allSatisfy({ $0.count == width*height*4 })
        else { throw RenderError.resources }
        let projection = StreetRenderer.skinReferenceProjection(view, aspect: Float(width)/Float(height))
        guard let vertices = SkinnedVertexHistory(frame: key, generation: 1, points: points,
                                                   projection: projection, jitter: shift)
        else { throw RenderError.resources }
        // Independent double-precision camera coordinates for the lab's fixed
        // 60-degree vertical lens. The identity-placed mesh fills only part of the view.
        let eye = SIMD3<Double>(view.eye), back = simd_normalize(eye-SIMD3<Double>(view.target))
        let right = simd_normalize(simd_cross(SIMD3<Double>(0,1,0),back)), up = simd_cross(back,right)
        let reference = points.map { p -> SIMD2<Float> in
            let v = SIMD3<Double>(Double(p.x),Double(p.y),Double(p.z)) - eye
            let scale = -180 * sqrt(3.0) / simd_dot(v,back)
            return [Float(320 + scale*simd_dot(v,right)), Float(180 - scale*simd_dot(v,up))]
        }
        func differs(_ a: Data, _ b: Data, _ p: Int) -> Bool {
            for k in 0..<3 where abs(Int(a[p+k])-Int(b[p+k])) > 3 { return true }
            return false
        }
        var shiftedPixels = 0
        for p in stride(from: 0, to: color.count, by: 4) {
            if differs(color,shifted,p) && (differs(color,empty,p) || differs(shifted,shiftedEmpty,p)) {
                shiftedPixels += 1
            }
        }
        report.minimumShiftedPixels = min(report.minimumShiftedPixels,shiftedPixels)
        guard let prior = previous else {
            previous = Capture(vertices: vertices, reference: reference, color: color, background: empty)
            return
        }
        guard let vectors = vertices.motion(from: prior.vertices),
              vertices.motion(from: prior.vertices, invalidation: .cameraCut) == nil else { throw RenderError.resources }
        for (i,vector) in vectors.enumerated() {
            guard let vector else { continue }
            let expected = prior.reference[i]-reference[i]
            report.jitterError = max(report.jitterError,simd_distance(vector,expected))
            if simd_length(vector) > 0.25 { report.movingVertices += 1 }
        }
        // Only static background pixels whose exact empty-stage color is
        // unchanged can serve as the reveal oracle. Never blend the live image.
        let background = TemporalSurfaceIdentifier(instance: instance,generation: 1,primitive: 0)
        for p in stride(from: 0, to: color.count, by: 4) {
            guard (0..<3).allSatisfy({ color[p+$0] == empty[p+$0] && empty[p+$0] == prior.background[p+$0] })
            else { continue }
            let index = p/4
            let center = SIMD2<Float>(Float(index%width)+0.5,Float(index/width)+0.5)
            let covered = differs(prior.color,prior.background,p)
            let decision = TemporalHistoryContract.sampleDecision(currentSurface: background,
                previousSurface: covered ? nil : background,
                reprojectedPreviousPixel: center, sampledPreviousPixelCenter: center, projectedPreviousDepth: 1,
                sampledPreviousDepth: 1, width: width, height: height)
            let retain = decision == .eligibleBySampledGeometry
            if retain { report.retained += 1 }
            if covered { report.reveals += 1 }
            var naiveError = 0, resolvedError = 0
            for k in 0..<3 {
                let current = Int(color[p+k]), expected = Int(empty[p+k])
                let blend = (Int(prior.color[p+k])+current)/2
                naiveError = max(naiveError,abs(blend-expected))
                resolvedError = max(resolvedError,abs((retain ? blend : current)-expected))
            }
            if naiveError > 3 { report.naiveGhosts += 1 }
            if resolvedError > 3 { report.fallbackGhosts += 1 }
        }
        previous = nil
        report.pairs += 1
    }
}
