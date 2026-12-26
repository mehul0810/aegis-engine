import AegisCore
import CryptoKit
import Foundation
import simd

/// Offline admission of an explicitly selected, pre-baked body, face and
/// wardrobe. The consumer owns preset identities and supplied correspondence.
/// No mutation or publication occurs until the entire combination is admitted.
public enum WardrobeAssembly {
    public enum Role: Equatable, Sendable {
        case body
        case face
        case garment(slot: UInt32)
    }

    public struct Part: Sendable {
        public let id: UInt64
        public let presetID: UInt64
        public let role: Role
        public let bytes: Data

        public init(id: UInt64, presetID: UInt64, role: Role, bytes: Data) {
            self.id = id
            self.presetID = presetID
            self.role = role
            self.bytes = bytes
        }
    }

    /// One garment triangle maps to one reference triangle in winding order.
    /// The author supplies correspondence; proximity alone is not sufficient.
    public struct TrianglePair: Sendable {
        public let garment: Int
        public let reference: Int

        public init(garment: Int, reference: Int) {
            self.garment = garment
            self.reference = reference
        }
    }

    public struct Fit: Sendable {
        public let garmentID: UInt64
        public let referenceID: UInt64
        public let triangles: [TrianglePair]
        public let minimumClearanceMetres: Double
        public let maximumGapMetres: Double

        public init(garmentID: UInt64, referenceID: UInt64, triangles: [TrianglePair],
                    minimumClearanceMetres: Double, maximumGapMetres: Double) {
            self.garmentID = garmentID
            self.referenceID = referenceID
            self.triangles = triangles
            self.minimumClearanceMetres = minimumClearanceMetres
            self.maximumGapMetres = maximumGapMetres
        }
    }

    /// Declared cross-piece or split-piece seam vertex partners.
    public struct Seam: Sendable {
        public let firstPart: UInt64
        public let firstVertex: Int
        public let secondPart: UInt64
        public let secondVertex: Int
        public let maximumGapMetres: Double

        public init(firstPart: UInt64, firstVertex: Int, secondPart: UInt64, secondVertex: Int,
                    maximumGapMetres: Double) {
            self.firstPart = firstPart
            self.firstVertex = firstVertex
            self.secondPart = secondPart
            self.secondVertex = secondVertex
            self.maximumGapMetres = maximumGapMetres
        }
    }

    public struct Limits: Sendable {
        public let maximumTotalPackBytes: Int
        public let maximumVertexSamples: Int

        /// Cap aggregate bytes independently of the individual pack parser.
        /// Count posed vertices, palette joints, paired corners and seam endpoints.
        public init?(maximumTotalPackBytes: Int, maximumVertexSamples: Int) {
            guard maximumTotalPackBytes > 0, maximumVertexSamples > 0 else { return nil }
            self.maximumTotalPackBytes = maximumTotalPackBytes
            self.maximumVertexSamples = maximumVertexSamples
        }
    }

    public enum Rejection: Error, Equatable {
        case invalidSelection
        case budgetExceeded
        case invalidPack(partID: UInt64)
        case incompatibleRigOrClip(partID: UInt64)
        case invalidFit(partID: UInt64)
        case invalidSeam(index: Int)
        case invalidPose
        case fitOutsideLimits(partID: UInt64, sample: Int)
        case seamOutsideLimits(index: Int, sample: Int)
    }

    public struct AdmittedPart: Sendable {
        public let id: UInt64
        public let presetID: UInt64
        public let role: Role
        public let sha256: String
        public let asset: SkinnedMeshPack.Asset
    }

    public struct Result: Sendable {
        public let combinationID: UInt64
        public let parts: [AdmittedPart]
        public let sampleCount: Int
        public let chargedVertexSamples: Int
    }

    /// Require exactly one body and face, one or more unique garment slots,
    /// full declared garment-triangle coverage, and at least one face/body
    /// seam. Check rest plus caller-declared times on the same exact clip.
    /// The result is returned atomically; any refusal leaves the previous
    /// consumer-owned combination unchanged.
    public static func admit(combinationID: UInt64, parts: [Part], fits: [Fit], seams: [Seam],
                             sampleTimes: [Double], limits: Limits, layerFits: [Fit] = [],
                             packLimits: SkinnedMeshPack.Limits = .lab) throws -> Result {
        guard (3...16).contains(parts.count), (2...64).contains(sampleTimes.count),
              (1...4096).contains(seams.count), fits.count <= 14, layerFits.count <= 14 else { throw Rejection.invalidSelection }
        let ordered = parts.sorted { $0.id < $1.id }
        var seen = Set<UInt64>(), slots = Set<UInt32>()
        var bodyID: UInt64?, faceID: UInt64?
        var garmentIDs = Set<UInt64>()
        var bytesLeft = limits.maximumTotalPackBytes
        for part in ordered {
            guard seen.insert(part.id).inserted else { throw Rejection.invalidSelection }
            guard part.bytes.count <= bytesLeft, part.bytes.count <= packLimits.maximumBytes else {
                throw Rejection.budgetExceeded
            }
            bytesLeft -= part.bytes.count
            switch part.role {
            case .body:
                guard bodyID == nil else { throw Rejection.invalidSelection }
                bodyID = part.id
            case .face:
                guard faceID == nil else { throw Rejection.invalidSelection }
                faceID = part.id
            case .garment(let slot):
                guard slots.insert(slot).inserted else { throw Rejection.invalidSelection }
                garmentIDs.insert(part.id)
            }
        }
        guard let bodyID, let faceID, !garmentIDs.isEmpty, fits.count == garmentIDs.count else {
            throw Rejection.invalidSelection
        }

        // Bound authored fit table size before any pack is decoded.
        var unitsPerSample = 0
        let perSampleLimit = limits.maximumVertexSamples / (sampleTimes.count + 1)
        func charge(_ count: Int, times: Int = 1) throws {
            guard count >= 0, count <= (perSampleLimit - unitsPerSample) / times else {
                throw Rejection.budgetExceeded
            }
            unitsPerSample += count * times
        }
        var fitted = Set<UInt64>()
        for fit in fits {
            guard garmentIDs.contains(fit.garmentID), fitted.insert(fit.garmentID).inserted,
                  fit.referenceID == bodyID || fit.referenceID == faceID,
                  !fit.triangles.isEmpty, fit.minimumClearanceMetres.isFinite,
                  fit.maximumGapMetres.isFinite, fit.minimumClearanceMetres >= 0,
                  fit.maximumGapMetres >= fit.minimumClearanceMetres else {
                throw Rejection.invalidFit(partID: fit.garmentID)
            }
            try charge(fit.triangles.count, times: 6)
        }
        // Keep body/face coverage mandatory. An optional outer garment may
        // additionally name one inner garment with the same strict authored
        // correspondence. Reject a cyclic layer ordering before decoding.
        var innerByOuter: [UInt64: UInt64] = [:]
        for fit in layerFits {
            guard garmentIDs.contains(fit.garmentID), garmentIDs.contains(fit.referenceID),
                  fit.garmentID != fit.referenceID, innerByOuter[fit.garmentID] == nil,
                  !fit.triangles.isEmpty, fit.minimumClearanceMetres.isFinite,
                  fit.maximumGapMetres.isFinite, fit.minimumClearanceMetres >= 0,
                  fit.maximumGapMetres >= fit.minimumClearanceMetres else {
                throw Rejection.invalidFit(partID: fit.garmentID)
            }
            innerByOuter[fit.garmentID] = fit.referenceID
            try charge(fit.triangles.count, times: 6)
        }
        for outer in innerByOuter.keys.sorted() {
            var visited: Set<UInt64> = [outer]
            var current = outer
            while let inner = innerByOuter[current] {
                guard visited.insert(inner).inserted else { throw Rejection.invalidFit(partID: outer) }
                current = inner
            }
        }
        let allFits = fits + layerFits
        try charge(seams.count, times: 2)

        var admitted: [AdmittedPart] = []
        admitted.reserveCapacity(ordered.count)
        for part in ordered {
            let asset: SkinnedMeshPack.Asset
            do { asset = try SkinnedMeshPack.decode(part.bytes, limits: packLimits) }
            catch { throw Rejection.invalidPack(partID: part.id) }
            try charge(asset.binding.mesh.vertices.count)
            admitted.append(.init(id: part.id, presetID: part.presetID, role: part.role,
                                  sha256: SHA256.hash(data: part.bytes).map { String(format: "%02x", $0) }.joined(),
                                  asset: asset))
        }
        let indices = Dictionary(uniqueKeysWithValues: admitted.enumerated().map { ($1.id, $0) })
        guard let bodyIndex = indices[bodyID] else { throw Rejection.invalidSelection }
        let body = admitted[bodyIndex].asset
        let rig = body.binding.skeleton
        for part in admitted {
            guard part.asset.binding.skeleton.id == rig.id, part.asset.binding.skeleton.joints == rig.joints,
                  sameClip(part.asset.clip, body.clip) else { throw Rejection.incompatibleRigOrClip(partID: part.id) }
        }

        try charge(rig.joints.count)
        guard sampleTimes.first == 0, sampleTimes.last == body.clip.durationSeconds else {
            throw Rejection.invalidPose
        }
        var previous = -Double.infinity
        for time in sampleTimes {
            guard time > previous, (0...body.clip.durationSeconds).contains(time) else { throw Rejection.invalidPose }
            previous = time
        }
        // Reject partial, duplicate, inconsistent vertex correspondences
        // before sampling. A split garment can share a reference vertex
        // across seams; one garment vertex cannot map to different sources.
        for fit in allFits {
            guard let gi = indices[fit.garmentID], let ri = indices[fit.referenceID] else {
                throw Rejection.invalidFit(partID: fit.garmentID)
            }
            let g = admitted[gi].asset.binding.mesh.indices
            let r = admitted[ri].asset.binding.mesh.indices
            guard fit.triangles.count == g.count / 3 else { throw Rejection.invalidFit(partID: fit.garmentID) }
            var seenG = Set<Int>(), seenR = Set<Int>(), vertexMap = [UInt16: UInt16]()
            for pair in fit.triangles {
                guard (0..<(g.count / 3)).contains(pair.garment),
                      (0..<(r.count / 3)).contains(pair.reference),
                      seenG.insert(pair.garment).inserted, seenR.insert(pair.reference).inserted else {
                    throw Rejection.invalidFit(partID: fit.garmentID)
                }
                for corner in 0..<3 {
                    let gv = g[3 * pair.garment + corner], rv = r[3 * pair.reference + corner]
                    if let existing = vertexMap[gv], existing != rv { throw Rejection.invalidFit(partID: fit.garmentID) }
                    vertexMap[gv] = rv
                }
            }
        }

        var joinedFace = false
        for (index, seam) in seams.enumerated() {
            guard let a = indices[seam.firstPart], let b = indices[seam.secondPart],
                  seam.maximumGapMetres.isFinite, seam.maximumGapMetres >= 0,
                  admitted[a].asset.binding.mesh.vertices.indices.contains(seam.firstVertex),
                  admitted[b].asset.binding.mesh.vertices.indices.contains(seam.secondVertex),
                  a != b || seam.firstVertex != seam.secondVertex else { throw Rejection.invalidSeam(index: index) }
            if (seam.firstPart == bodyID && seam.secondPart == faceID)
                || (seam.firstPart == faceID && seam.secondPart == bodyID) { joinedFace = true }
        }
        guard joinedFace else { throw Rejection.invalidSelection }

        for sample in 0...sampleTimes.count {
            let pose = sample == 0 ? rig.restPose : body.clip.sample(at: sampleTimes[sample - 1])
            guard let pose, let palette = rig.skinningMatrices(for: pose) else { throw Rejection.invalidPose }
            let posed = try admitted.map { part in
                guard let positions = part.asset.binding.linearPositions(palette: palette)
                else { throw Rejection.invalidPose }
                return positions
            }

            for fit in allFits {
                guard let gi = indices[fit.garmentID], let ri = indices[fit.referenceID] else {
                    throw Rejection.invalidFit(partID: fit.garmentID)
                }
                let g = admitted[gi].asset.binding.mesh.indices, r = admitted[ri].asset.binding.mesh.indices
                for pair in fit.triangles {
                    let a = Int(r[pair.reference * 3]), b = Int(r[pair.reference * 3 + 1]), c = Int(r[pair.reference * 3 + 2])
                    let aa = Int(g[pair.garment * 3]), bb = Int(g[pair.garment * 3 + 1]), cc = Int(g[pair.garment * 3 + 2])
                    let normal = simd_cross(posed[ri][b] - posed[ri][a], posed[ri][c] - posed[ri][a])
                    let garmentNormal = simd_cross(posed[gi][bb] - posed[gi][aa], posed[gi][cc] - posed[gi][aa])
                    let length = simd_length(normal)
                    guard length.isFinite, length > 0, simd_dot(normal, garmentNormal) > 0 else {
                        throw Rejection.fitOutsideLimits(partID: fit.garmentID, sample: sample)
                    }
                    let unit = normal / length
                    for (gv, rv) in [(aa,a), (bb,b), (cc,c)] {
                        let offset = posed[gi][gv] - posed[ri][rv]
                        guard simd_dot(offset, unit) >= fit.minimumClearanceMetres,
                              simd_length(offset) <= fit.maximumGapMetres else {
                            throw Rejection.fitOutsideLimits(partID: fit.garmentID, sample: sample)
                        }
                    }
                }
            }
            for (index, seam) in seams.enumerated() {
                guard let a = indices[seam.firstPart], let b = indices[seam.secondPart] else {
                    throw Rejection.invalidSeam(index: index)
                }
                guard simd_distance(posed[a][seam.firstVertex], posed[b][seam.secondVertex]) <= seam.maximumGapMetres else {
                    throw Rejection.seamOutsideLimits(index: index, sample: sample)
                }
            }
        }
        return .init(combinationID: combinationID, parts: admitted, sampleCount: sampleTimes.count + 1,
                     chargedVertexSamples: unitsPerSample * (sampleTimes.count + 1))
    }

    private static func sameClip(_ lhs: SkeletalClip, _ rhs: SkeletalClip) -> Bool {
        guard lhs.durationSeconds == rhs.durationSeconds, lhs.keyframeCount == rhs.keyframeCount,
              lhs.tracks.count == rhs.tracks.count else { return false }
        let a = lhs.tracks.sorted { $0.jointIndex < $1.jointIndex }
        let b = rhs.tracks.sorted { $0.jointIndex < $1.jointIndex }
        return zip(a, b).allSatisfy { x, y in
            x.jointIndex == y.jointIndex && x.keyframes.count == y.keyframes.count
                && zip(x.keyframes, y.keyframes).allSatisfy { p, q in
                    p.timeSeconds == q.timeSeconds && p.transform == q.transform
                }
        }
    }
}
