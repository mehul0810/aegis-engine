import AegisCore
import AegisMetal
import Metal
import simd
import XCTest

final class PortraitRibbonTests: XCTestCase {
    private let id = SceneRenderIdentifier(rawValue: 1)!
    private let other = SceneRenderIdentifier(rawValue: 2)!
    private let rig = Skeleton(id: 74, joints: [.init(id: 0, parentIndex: nil, restLocal: .init()!)],
                               maximumJoints: 1)!
    private let w = 96, h = 64

    // One pixel at the strand plane is one millimetre. Vary the projection
    // without changing the rig, the light, or the stored pigment.
    private func strip(_ width: Float, slope: Float = 0, depth: Float = 0,
                       tile: [UInt8]? = nil, paired: Bool = true, tilted: Bool = false) throws -> SkinBinding {
        let image = try tile.map { try XCTUnwrap(SceneMesh.BaseColor(width: $0.count/4, height: 1, rgba: $0)) }
        let material = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 1),
            linearColor: depth == 0 ? .zero : .one, baseColor: image,
            metallicRoughness: .init(metallic: 0, roughness: 1)))
        var vertices = [SceneMesh.Vertex]()
        for y: Float in [-24, 24] {
            for sign: Float in [-1, 1] {
                let x = y*slope + sign*width/2
                vertices.append(.init(position: [x/1000,y/1000,tilted && y < 0 ? 0.30 : depth], normal: [0,0,1], uv: .zero))
            }
        }
        let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: paired ? [0,1,2,2,1,3] : [0,1,3,0,3,2],
            materials: [material], submeshes: [.init(indexRange: 0..<6, material: material.handle)!],
            trianglePolicy: .fineDetail))
        let influence = try XCTUnwrap(SkinBinding.Influences(jointIndices: .zero, weights: [1,0,0,0]))
        return try XCTUnwrap(SkinBinding(skeleton: rig, mesh: mesh, influences: Array(repeating: influence, count: 4)))
    }

    private func make(_ part: SkinBinding, filtered: Bool = true, textured: Bool = false,
                      includeCover: Bool = false, unknown: Bool = false,
                      bytes: Int = 1 << 20, glass: Bool = false) throws -> SceneSnapshotRenderer {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        var parts = [(id, part)]
        if includeCover { parts.append((other, try strip(16, depth: 0.02))) }
        let budget = try XCTUnwrap(SceneSnapshotRendererBudget(maximumMeshes: parts.count,
            maximumInstances: parts.count, maximumResourceBytes: bytes, maximumTextures: 2,
            maximumDrawCalls: parts.count, maximumRainStreaks: 0, allowsGlazing: glass))
        return try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb, staticMeshes: [],
            parts: parts, portrait: textured ? [id: .fiber] : [:], rig: nil,
            filteredRibbons: filtered ? [unknown ? other : id] : [], budget: budget)
    }

    private func row(_ renderer: SceneSnapshotRenderer, phase: Double, cover: Bool = false,
                     flip: Bool = false, sideways: Bool = false, checkDepth: Bool = false,
                     discardColor: Bool = false, discardDepth: Bool = false) throws -> [UInt8] {
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let rotation = simd_quatf(angle: sideways ? .pi / 2 : 0, axis: [0,1,0])
        let orientation = try XCTUnwrap(SceneRenderOrientation(xyzw: rotation.vector))
        let body = try XCTUnwrap(SceneRenderPose(position: origin, orientation: orientation,
                                                  scale: [flip ? -1 : 1,1,1]))
        let items = (cover ? [id,other] : [id]).map {
            SceneRenderInstance(identifier: $0, entityIdentifier: $0, meshIdentifier: $0,
                                previousPose: body, currentPose: body)
        }
        let camera = SceneCameraPose(position: try XCTUnwrap(WorldPosition(meters: [-phase/1000,0,0.4])),
                                     orientation: .identity)
        let lens = try XCTUnwrap(ScenePerspectiveProjection(verticalFieldOfViewRadians: 2*atan(Float(0.08)),
            aspectRatio: Float(w)/Float(h), nearPlaneMeters: 0.05, farPlaneMeters: 2))
        let key = try XCTUnwrap(SceneRenderDirectionalLight(directionTowardLight: [1,0,0.3],
                                                            linearColor: .one, intensity: 2))
        let view = try XCTUnwrap(SceneRenderView(identifier: id, previousCameraPose: camera,
            currentCameraPose: camera, projection: lens, worldOrigin: origin,
            maximumAxisOffsetMeters: 2, directionalLight: key))
        let budget = try XCTUnwrap(SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: items.count,
                                                               maximumLogicalBytes: 16384))
        let snap = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 1,
            views: [view], instances: items, budget: budget))
        func target(_ format: MTLPixelFormat) throws -> any MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
            d.storageMode = format == .depth32Float && !checkDepth ? .private : .shared
            d.usage = .renderTarget
            return try XCTUnwrap(renderer.device.makeTexture(descriptor: d))
        }
        let color = try target(.bgra8Unorm_srgb)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = discardColor ? .dontCare : .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 1, green: 1, blue: 1, alpha: 0.25)
        pass.colorAttachments[0].storeAction = .store
        let depth = try target(.depth32Float)
        pass.depthAttachment.texture = depth
        pass.depthAttachment.storeAction = checkDepth ? .store : .dontCare
        pass.depthAttachment.loadAction = discardDepth ? .dontCare : .clear
        pass.depthAttachment.clearDepth = 1
        let frame = try renderer.beginFrame()
        defer { frame.abandon() }
        let result = try renderer.encode(snapshot: snap, viewIdentifier: id, pass: pass, frame: frame,
                                         multipartPose: rig.restPose)
        XCTAssertEqual(result.drawCalls, items.count)
        try frame.submit()
        try frame.waitUntilCompleted()
        XCTAssertEqual(frame.status, .completed)
        var bytes = [UInt8](repeating: 0, count: w*4)
        color.getBytes(&bytes, bytesPerRow: w*4, from: MTLRegionMake2D(0,h/2,w,1), mipmapLevel: 0)
        if checkDepth {
            var z = [Float](repeating: 0, count: w)
            depth.getBytes(&z, bytesPerRow: w*4, from: MTLRegionMake2D(0,h/2,w,1), mipmapLevel: 0)
            XCTAssertTrue(z.allSatisfy { $0 == 1 })
        }
        return bytes
    }

    func testCoverageRetainsThinLinesAcrossPixelPhases() throws {
        func darkness(_ c: UInt8) -> Double {
            let s = Double(c)/255
            return 1 - (s <= 0.04045 ? s/12.92 : pow((s+0.055)/1.055,2.4))
        }
        for slope: Float in [0, 0.65, 8] {
            let part = try strip(0.3, slope: slope)
            let old = try make(part, filtered: false)
            let filtered = try make(part)
            XCTAssertEqual(old.logicalResourceByteCount, filtered.logicalResourceByteCount)
            var direct = [Double](), area = [Double]()
            for i in 0..<16 {
                let phase = Double(i)/16
                let a = try row(old, phase: phase)
                let b = try row(filtered, phase: phase)
                let center = Double(w)/2 + phase - Double(slope)/2
                for x in 0..<w {
                    XCTAssertEqual(b[4*x+3], 64)
                    if abs(Double(x)+0.5-center) > 2.5 { XCTAssertEqual(b[x*4], 255) }
                }
                direct.append((0..<w).map { darkness(a[4*$0]) }.reduce(0,+))
                area.append((0..<w).map { darkness(b[4*$0]) }.reduce(0,+))
            }
            let solid = try row(make(strip(8), filtered: false), phase: 0)[w*2]
            let desired = 0.3 * darkness(solid)
            XCTAssertGreaterThan(desired, 0.15)
            XCTAssertEqual(area.reduce(0,+)/16, desired, accuracy: 0.15*desired)
            XCTAssertLessThan(area.max()! - area.min()!, 0.5*(direct.max()! - direct.min()!))
        }
    }

    func testCoverageStaysCenteredWhenTheTipRecedes() throws {
        let tilted = try strip(0.3, tilted: true)
        let line = try row(make(tilted), phase: 0)
        XCTAssertLessThan(line[2*w], 245)
        for x in 0..<(w/2) {
            XCTAssertEqual(Int(line[4*x]), Int(line[4*(w-1-x)]), accuracy: 2)
        }
    }

    func testCoreOcclusionMirroringAndRecovery() throws {
        let wide = try strip(8)
        let old = try row(make(wide, filtered: false), phase: 0)
        let value = try row(make(wide), phase: 0)
        XCTAssertEqual(Int(old[2*w]), Int(value[2*w]), accuracy: 2)
        let thin = try strip(0.3)
        let renderer = try make(thin)
        for discard in [true, false] {
            XCTAssertThrowsError(try row(renderer, phase: 0, discardColor: discard, discardDepth: !discard)) {
                XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidRenderTarget)
            }
        }
        let first = try row(renderer, phase: 0.48, checkDepth: true)
        XCTAssertLessThan(first[w*2], 245)
        XCTAssertEqual(first, try row(renderer, phase: 0.48, flip: true))
        let edge = try row(renderer, phase: 0, sideways: true)
        XCTAssertTrue((0..<w).allSatisfy { edge[4*$0] == 255 })
        let covered = try make(thin, includeCover: true)
        XCTAssertThrowsError(try row(covered, phase: 0)) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidPose)
        }
        let blocked = try row(covered, phase: 0.48, cover: true)
        let reference = try row(make(thin, filtered: false, includeCover: true), phase: 0.48, cover: true)
        XCTAssertEqual(blocked, reference)
        XCTAssertEqual(first, try row(renderer, phase: 0.48))
    }

    func testCoverageRejectsUnsupportedPartsAndPreservesOrdinaryCards() throws {
        let malformed = try strip(1, paired: false)
        let alpha = try strip(1, tile: [24,15,8,127])
        let varying = try strip(1, tile: [24,15,8,255,25,15,8,255])
        let valid = try strip(0.3, tile: [24,15,8,255])
        for attempt in [
            { try self.make(malformed) }, { try self.make(alpha, textured: true) },
            { try self.make(varying, textured: true) }, { try self.make(valid, textured: true, unknown: true) },
            { try self.make(valid, textured: true, glass: true) }
        ] {
            XCTAssertThrowsError(try attempt()) {
                XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidBudget)
            }
        }
        _ = try make(alpha, filtered: false, textured: true)
        let accepted = try make(valid, textured: true)
        XCTAssertThrowsError(try make(valid, textured: true, bytes: accepted.logicalResourceByteCount-1))
        XCTAssertLessThan(try row(accepted, phase: 0.5)[w*2], 245)
    }
}
