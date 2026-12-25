import AegisCore
import AegisMetal
import Metal
import XCTest

final class SceneTraceOpacityTests: XCTestCase {
    private typealias ID = SceneRenderIdentifier
    private func id(_ n: Int) -> ID { ID(rawValue: UInt64(n))! }

    private func layer(_ n: Int, _ z: Float, _ emission: SIMD3<Float>, slope: Float = 0, glass: Bool = false) throws -> SceneRenderMesh {
        func vertex(_ x: Float, _ y: Float) -> SceneMesh.Vertex {
            .init(position: [x,y,z + slope*x], normal: [0,0,1])
        }
        let mesh = try XCTUnwrap(SceneMesh(vertices: [
            vertex(-8,-8), vertex(8,-8), vertex(8,8), vertex(-8,8)
        ], indices: [0,1,2,0,2,3], linearColor: [1,1,1],
           metallicRoughness: glass ? .init(metallic: 0, roughness: 0.09) : nil, emissiveFactor: emission))
        return SceneRenderMesh(identifier: id(n), mesh: mesh)
    }

    private func draw(_ meshes: [SceneRenderMesh], _ opacity: [ID: Float], reflections: Bool = false) throws -> [SIMD4<Float16>] {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let renderer = try SceneTraceRenderer(device: device, meshes: meshes, width: 17, height: 17,
                                              opacity: opacity)
        let origin = WorldPosition(meters: .zero)!
        let camera = SceneCameraPose(position: origin, orientation: .identity)
        let projection = ScenePerspectiveProjection(verticalFieldOfViewRadians: 1, aspectRatio: 1,
                                                    nearPlaneMeters: 0.1, farPlaneMeters: 20)!
        let view = SceneRenderView(identifier: id(1), previousCameraPose: camera, currentCameraPose: camera,
            projection: projection, worldOrigin: origin, maximumAxisOffsetMeters: 32)!
        let pose = SceneRenderPose(position: origin, orientation: .identity)!
        let instances = meshes.map {
            SceneRenderInstance(identifier: $0.identifier, entityIdentifier: $0.identifier,
                                meshIdentifier: $0.identifier, previousPose: pose, currentPose: pose)
        }
        let budget = SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 12, maximumLogicalBytes: 65536)!
        let scene = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 1,
            views: [view], instances: instances, budget: budget))
        return try renderer.render(scene, viewID: id(1), cameraCutEpoch: 0, seed: 1,
                                   diffuse: false, reflections: reflections).pixels
    }

    func testCrossingLayersSortPerRayAndOpaqueBackgroundStopsTraversal() throws {
        let layers = try [layer(4,-3,[1,0,0], slope: 0.25), layer(2,-3.1,[0,1,0]),
                          layer(3,-5,[0,0,1]), layer(1,-6,[1,1,1])]
        let alpha: [ID: Float] = [id(4):0.5, id(2):0.25, id(1):0.75]
        let pixels = try draw(layers, alpha)
        XCTAssertEqual(pixels, try draw(Array(layers.reversed()), alpha))
        XCTAssertEqual(pixels[8*17+1], [0.375,0.25,0.375,1])
        XCTAssertEqual(pixels[8*17+15], [0.5,0.125,0.375,1])
        // A ray through the shared diagonal counts each sheet only once.
        XCTAssertEqual(pixels[8*17+8], [0.5,0.125,0.375,1])
    }

    func testSmoothTransparentTriangleReflectsOffCameraEmitter() throws {
        let layers = try [layer(1,-1,.zero, glass: true), layer(2,-2,[0,0,1]), layer(3,1,[1,0,0])]
        let control = try draw(layers, [id(1):0.25])[8*17+8]
        let glass = try draw(layers, [id(1):0.25], reflections: true)[8*17+8]
        XCTAssertEqual(control, [0,0,0.75,1])
        XCTAssertEqual(Float(glass.x), 0.25*2*0.04/1.04, accuracy: 0.001)
        XCTAssertEqual(glass.z, control.z)
        let nearlyClear = try draw(layers, [id(1):0.0001], reflections: true)[8*17+8]
        XCTAssertLessThan(Float(nearlyClear.x), 0.00001)
        // Compare identical coverage through the same half-float conversion.
        // The transmitted component is 0.9999, not a fully clear 1.0.
        let transmitted = try draw(layers, [id(1):0.0001])[8*17+8]
        XCTAssertEqual(nearlyClear.z, transmitted.z)
        XCTAssertTrue(nearlyClear.z == Float16(1).nextDown || nearlyClear.z == 1)
    }

    func testThinGapDoesNotSkipOpaqueWall() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal device unavailable") }
        let layers = try [layer(1,-1,[1,0,0]), layer(2,-1.0000005,[0,1,0]), layer(3,-2,[0,0,1])]
        XCTAssertEqual(try draw(layers, [id(1):0.5])[8*17+8], [0.5,0.5,0,1])
    }

    func testNinthLayerBlocksOverflowAndZeroOpacityDoesNotSpendDepth() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal device unavailable") }
        let backdrop = try layer(10,-11,[0,0,1])
        let layers = try (1...9).map { try layer($0,-Float($0),.zero) } + [backdrop]
        var coverage = Dictionary(uniqueKeysWithValues: (1...9).map { (id($0),Float(0.5)) })
        XCTAssertEqual(try draw(layers, coverage)[8*17+8], [0,0,0,1])
        coverage[id(1)] = 0
        XCTAssertEqual(try draw(layers, coverage)[8*17+8].z, Float16(1.0/256.0))
    }

    func testOpacityRequiresRegisteredMeshAndFiniteUnitCoverage() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal device unavailable") }
        let layers = try [layer(1,-2,[1,0,0]), layer(2,-3,[0,0,1])]
        for value: Float in [-0.01,1.01,.nan,.infinity] {
            XCTAssertThrowsError(try draw(layers, [id(1):value]))
        }
        XCTAssertThrowsError(try draw(layers, [id(3):0]))
        XCTAssertEqual(try draw(layers, [id(1):0]), try draw([layers[1]], [:]))
        XCTAssertEqual(try draw(layers, [id(1):1]), try draw(layers, [:]))
    }
}
