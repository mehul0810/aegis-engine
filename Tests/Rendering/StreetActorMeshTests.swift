import AegisCore
import AegisMetal
@testable import AegisPlatform
import Metal
import XCTest

final class StreetActorMeshTests: XCTestCase {
    private static func marker(_ color: SIMD3<Float>, rotated: Bool = false) throws -> SceneMesh {
        let points: [SIMD3<Float>] = [[0.6, 0.4, 0], [1.6, 0.4, 0], [1, 2.2, 0]]
        let vertices = points.map { p in
            SceneMesh.Vertex(position: rotated ? [0, p.y, -p.x] : p,
                             normal: rotated ? [1, 0, 0] : [0, 0, 1])
        }
        return try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: color))
    }

    private static func table(rotated: Bool = false, blue: Bool = false) throws -> SceneMeshResourceTable {
        let car = try marker([1, 0, 0], rotated: rotated)
        let person = try marker(blue ? [0, 0, 1] : [0, 1, 0])
        let table = try XCTUnwrap(SceneMeshResourceTable([
            .init(handle: .init(rawValue: 12), mesh: car), .init(handle: .init(rawValue: 7), mesh: person)
        ]))
        return try XCTUnwrap(table.bindingStreetActors(vehicle: .init(rawValue: 12), pedestrian: .init(rawValue: 7)))
    }

    func testRejectsUnknownHandlesAndIncompatibleModesBeforeUpload() async throws {
        let table = try Self.table()
        XCTAssertNil(table.bindingStreetActors(vehicle: .init(rawValue: 13), pedestrian: .init(rawValue: 7)))
        XCTAssertNil(table.bindingStreetActors(vehicle: .init(rawValue: 12), pedestrian: .init(rawValue: 9)))
        let distant = StreetLayout(footprint: Bounds([-20, 2980], [20, 3020]), buildings: [],
                                   playerStart: [1, 3007], carStart: [1, 3002], goal: [1, 2990])
        XCTAssertThrowsError(try StreetRenderer(device: nil, color: .bgra8Unorm_srgb,
                                                 layout: distant, meshTable: table)) {
            guard case RenderError.badCommand = $0 else { return XCTFail("Unexpected error \($0)") }
        }
        XCTAssertThrowsError(try StreetRenderer(device: nil, color: .bgra8Unorm_srgb,
                                                 enableMotionDiagnostics: true, meshTable: table)) {
            guard case RenderError.badCommand = $0 else { return XCTFail("Unexpected error \($0)") }
        }
        try await MainActor.run {
            let presentation = NativeStreetPresentation(actorMeshes: try XCTUnwrap(SceneMeshResourceTable([])),
                                                        update: { _ in "" }, reset: {})
            let app = Application(layout: .testStreet, title: "", presentation: presentation,
                                  decoration: nil, pointLight: nil)
            XCTAssertThrowsError(try app.makeRenderer(device: nil)) {
                guard case RenderError.badCommand = $0 else { return XCTFail("Unexpected error \($0)") }
            }
        }
    }

    func testNativeAndDirectDrawingFollowSimulationAndKeepDecoration() async throws {
        try await MainActor.run {
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
            let table = try Self.table()
            let prop = try Self.marker([1, 1, 0])
            let presentation = NativeStreetPresentation(actorMeshes: table, update: { _ in "" }, reset: {})
            let host = try Application(layout: .testStreet, title: "", presentation: presentation,
                                       decoration: prop, pointLight: nil).makeRenderer(device: device)
            func direct(_ meshes: SceneMeshResourceTable?, decoration: SceneMesh? = nil) throws -> StreetRenderer {
                try StreetRenderer(device: device, color: .bgra8Unorm_srgb, decoration: decoration, meshTable: meshes)
            }
            var scene = StreetSimulation(layout: .testStreet).snapshot
            func pixels(_ renderer: StreetRenderer) throws -> Data {
                try readStreetPixels(renderer, device: device, scene: scene)
            }
            let reference = try direct(table, decoration: prop)
            let blue = try direct(Self.table(blue: true), decoration: prop)
            let start = try pixels(host)
            XCTAssertEqual(start, try pixels(reference))
            XCTAssertNotEqual(start, try pixels(blue))
            XCTAssertNotEqual(start, try pixels(direct(nil, decoration: prop)))
            XCTAssertNotEqual(start, try pixels(direct(table)))
            // The same triangle authored facing +X normal, pointing down -Z,
            // must land at the original +X offset after a right turn.
            let turned = try direct(Self.table(rotated: true), decoration: prop)
            XCTAssertNotEqual(start, try pixels(turned))
            scene.car.heading = .pi / 2
            XCTAssertEqual(start, try pixels(turned))
            scene.car.position.x += 2
            XCTAssertNotEqual(start, try pixels(turned))
            scene.driving = true
            XCTAssertEqual(try pixels(host), try pixels(blue))
            scene = StreetSimulation(layout: .testStreet).snapshot
            host.resetCamera()
            XCTAssertEqual(start, try pixels(host))
        }
    }
}

extension StreetActorMeshTests {
    func testPedestrianDeformationMatchesRigidReferenceThroughNativeSchedule() async throws {
        try await MainActor.run {
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
            let table = try Self.table()
            let asset = try Self.marker([0, 1, 0])
            let handle = SceneMeshResourceTable.Handle(rawValue: 7)
            let rest = try XCTUnwrap(Skeleton.Transform())
            let joint = Skeleton.Joint(id: 1, parentIndex: nil, restLocal: rest)
            let rig = try XCTUnwrap(Skeleton(id: 1, joints: [joint], maximumJoints: 1))
            let other = try XCTUnwrap(Skeleton(id: 2, joints: [joint], maximumJoints: 1))
            let row = try XCTUnwrap(SkinBinding.Influences(jointIndices: .zero, weights: [1,0,0,0]))
            let binding = try XCTUnwrap(SkinBinding(skeleton: rig, mesh: asset,
                                                   influences: Array(repeating: row, count: asset.vertices.count)))
            let count = NativeStreetPresentation.skinFrameCount
            let shadow = try XCTUnwrap(StreetDirectionalShadow(center: [0,0,7], radius: 8))
            var samples = 0
            var pose = rig.restPose
            @MainActor func presentation(_ slots: Int) -> NativeStreetPresentation {
                let skin = StreetMeshSkin(handle: handle, binding: binding, framesInFlight: slots, budgetBytes: 4096)
                return NativeStreetPresentation(actorMeshes: table, pedestrianSkin: skin,
                    pose: { _ in samples += 1; return pose }, update: { _ in "" }, reset: { pose = rig.restPose })
            }
            @MainActor func host(_ feedback: NativeStreetPresentation) -> Application {
                Application(layout: .testStreet, title: "", presentation: feedback, decoration: nil,
                            pointLight: nil, directionalShadow: shadow)
            }
            XCTAssertThrowsError(try host(presentation(count - 1)).makeRenderer(device: device))
            let feedback = presentation(count)
            let renderer = try host(feedback).makeRenderer(device: device)
            let alias = try XCTUnwrap(table.bindingStreetActors(vehicle: handle, pedestrian: handle))
            XCTAssertThrowsError(try StreetRenderer(device: device, color: .bgra8Unorm_srgb,
                                                    meshTable: alias, skin: feedback.pedestrianSkin))
            let encoder = try NativeStreetPassEncoder(path: .directSDR, device: device, queue: renderer.queue)
            let plan = try XCTUnwrap(OffscreenFramePlan(width: 256, height: 256, maximumBufferBytes: device.maxBufferLength,
                                                      budgetBytes: 2 * 1024 * 1024))
            var scene = StreetSimulation(layout: .testStreet).snapshot
            @MainActor func draw(_ input: NativeStreetFrameInput, slot: Int = 0,
                                 expected: NativeStreetPassEncoder.Outcome = .scene) throws -> Data {
                let targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
                let frame = try XCTUnwrap(NativeStreetFrameAttachments(pass: targets.makeScenePass(),
                                                                       drawableTexture: targets.output, device: device))
                let command = try XCTUnwrap(renderer.queue.makeCommandBuffer())
                let result = encoder.encode(renderer: renderer, input: input, frame: frame, slot: slot,
                                            command: command, elapsed: nil)
                XCTAssertEqual(result, expected)
                guard result == .scene else {
                    renderer.abandonUnsubmittedSkin(command)
                    return Data()
                }
                try targets.encodeReadback(command)
                command.commit()
                command.waitUntilCompleted()
                XCTAssertEqual(command.status, .completed)
                return Data(bytes: targets.readback.contents(), count: targets.readback.length)
            }
            let rigid = try StreetRenderer(device: device, color: .bgra8Unorm_srgb,
                                           directionalShadow: shadow, meshTable: table)
            let start = try draw(feedback.frame(scene))
            XCTAssertEqual(start, try readStreetPixels(rigid, device: device, scene: scene))
            _ = try draw(.gameplay(scene), expected: .rejected)
            _ = try draw(.gameplay(scene, pose: other.restPose), expected: .rejected)
            _ = try draw(feedback.frame(scene), slot: count, expected: .rejected)
            var distant = scene
            distant.player.position.x = 3000
            _ = try draw(feedback.frame(distant), expected: .workOnly)
            XCTAssertEqual(start, try draw(feedback.frame(scene)))
            pose = try XCTUnwrap(rig.pose(localTransforms: [XCTUnwrap(Skeleton.Transform(translation: [-2,0,0]))]))
            let shifted = try draw(feedback.frame(scene))
            XCTAssertNotEqual(start, shifted)
            let translated = try XCTUnwrap(SceneMesh(vertices: asset.vertices.map {
                .init(position: $0.position - [2,0,0], normal: $0.normal)
            }, indices: asset.indices, linearColor: [0,1,0]))
            let oracle = try XCTUnwrap(SceneMeshResourceTable(table.entries.map {
                .init(handle: $0.handle, mesh: $0.handle == handle ? translated : $0.mesh)
            })?.bindingStreetActors(vehicle: .init(rawValue: 12), pedestrian: handle))
            let reference = try StreetRenderer(device: device, color: .bgra8Unorm_srgb,
                                               directionalShadow: shadow, meshTable: oracle)
            XCTAssertEqual(shifted, try readStreetPixels(reference, device: device, scene: scene))
            let beforeBoarding = samples
            scene.driving = true
            XCTAssertEqual(try draw(feedback.frame(scene)), try readStreetPixels(rigid, device: device, scene: scene))
            XCTAssertEqual(samples, beforeBoarding)
            scene.driving = false
            XCTAssertEqual(shifted, try draw(feedback.frame(scene), slot: count - 1))
            feedback.reset()
            renderer.resetCamera()
            XCTAssertEqual(start, try draw(feedback.frame(scene)))

            let proxy = try XCTUnwrap(CameraVisibilityProxy(lower: [-0.3,0,-0.2], upper: [0.3,1.8,0.2]))
            let options = StreetCameraContinuityOptions(proxy: proxy, anticipation: 6.5, speed: 6,
                                                        diagnosticsEnabled: true)
            let traced = try StreetRenderer(device: device, color: .bgra8Unorm_srgb, cameraContinuity: options,
                                            meshTable: table, skin: feedback.pedestrianSkin)
            let targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
            func trace(_ pose: Skeleton.Pose) throws {
                let command = try XCTUnwrap(traced.queue.makeCommandBuffer())
                let result = try traced.encodeSkinned(scene: scene, pose: pose, slot: 0, aspect: 1,
                                                      pass: targets.makeScenePass(), command: command, elapsed: 0)
                command.commit()
                command.waitUntilCompleted()
                XCTAssertEqual(result, .sceneEncoded)
            }
            try trace(rig.restPose)
            try trace(rig.restPose)
            XCTAssertNotNil(traced.cameraDiagnostic)
            XCTAssertThrowsError(try trace(other.restPose))
            XCTAssertNil(traced.cameraDiagnostic)
        }
    }
}
