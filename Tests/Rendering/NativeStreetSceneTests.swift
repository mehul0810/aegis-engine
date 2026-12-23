import AegisAssets
import AegisCore
import AegisMetal
@testable import AegisPlatform
import Metal
import XCTest

final class NativeStreetSceneTests: XCTestCase {
    @MainActor private final class TransactionProbe {
        var effects = 0
        var session: NativeStreetSceneSession?
        var stageReentry: NativeStreetSceneSession.AdvanceResult?
        var commitReentry: NativeStreetSceneSession.AdvanceResult?
        var committedSnapshot: BoxSceneSnapshot?
        var committedPose: Skeleton.Pose?
    }

    func testLegacyCallbackOwnsItsEffectsBeforeValidation() async throws {
        try await MainActor.run {
            let (table, initial) = try Self.config()
            let owner = TransactionProbe()
            let missing = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: .zero, resource: .init(rawValue: 99)))
            let scene = try XCTUnwrap(NativeStreetScene(meshTable: table, snapshot: initial, update: { current, _ in
                owner.effects += 1
                return BoxSceneSnapshot(eye: current.eye, target: current.target, boxes: [], meshPlacements: [missing])
            }))
            let session = NativeStreetSceneSession(scene: scene)
            XCTAssertEqual(session.advance(.init(elapsedSeconds: 0, action: true)), .rejectedResource)
            XCTAssertEqual(owner.effects, 1)
        }
    }

    func testStagedRigidUpdateCommitsOnlyAfterCurrentResourceAdmission() async throws {
        try await MainActor.run {
            let (table, initial) = try Self.config()
            let owner = TransactionProbe()
            let missing = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: .zero, resource: .init(rawValue: 99)))
            let bad = try XCTUnwrap(BoxSceneSnapshot(eye: initial.eye, target: initial.target, boxes: [], meshPlacements: [missing]))
            let good = try XCTUnwrap(BoxSceneSnapshot(eye: initial.eye + [1, 0, 0], target: initial.target,
                                                       boxes: initial.boxes, meshPlacements: initial.meshPlacements))
            let scene = try XCTUnwrap(NativeStreetScene.staging(meshTable: table, snapshot: initial) { _, input in
                owner.stageReentry = owner.session?.advance(.init(elapsedSeconds: 0))
                if input.reset { return nil }
                return .init(snapshot: input.action ? bad : good) {
                    owner.effects += 1
                    owner.committedSnapshot = owner.session?.snapshot
                    owner.commitReentry = owner.session?.advance(.init(elapsedSeconds: 0))
                }
            })
            let session = NativeStreetSceneSession(scene: scene)
            owner.session = session
            XCTAssertEqual(session.advance(.init(elapsedSeconds: 0, reset: true)), .unchanged)
            XCTAssertEqual(session.advance(.init(elapsedSeconds: 0, action: true)), .rejectedResource)
            XCTAssertEqual(session.advance(.init(elapsedSeconds: 0), installedMeshes: []), .rejectedResource)
            XCTAssertEqual(owner.effects, 0)
            XCTAssertEqual(session.snapshot, initial)
            XCTAssertEqual(owner.stageReentry, .alreadyUpdating)
            XCTAssertEqual(session.advance(.init(elapsedSeconds: 0)), .updated)
            XCTAssertEqual(owner.effects, 1)
            XCTAssertEqual(owner.committedSnapshot, good)
            XCTAssertEqual(owner.commitReentry, .alreadyUpdating)
            owner.session = nil
        }
    }

    func testStagedSkinnedUpdateRejectsInvalidPoseBeforeCommit() async throws {
        try await MainActor.run {
            let (staticTable, snapshot) = try Self.config()
            let asset = try SkinnedMeshPack.bundledLab()
            let handle = staticTable.entries[0].handle
            let table = try XCTUnwrap(SceneMeshResourceTable([
                .init(handle: handle, mesh: asset.binding.mesh), staticTable.entries[1]
            ]))
            let skeleton = asset.binding.skeleton
            let wrong = try XCTUnwrap(Skeleton(id: skeleton.id ^ 1, joints: skeleton.joints, maximumJoints: 2))
            let pose = try XCTUnwrap(asset.clip.sample(at: asset.clip.durationSeconds * 0.875))
            let huge = try XCTUnwrap(Skeleton.Transform(translation: [.greatestFiniteMagnitude, 0, 0]))
            let overflow = try XCTUnwrap(skeleton.pose(localTransforms: [huge, huge]))
            let missing = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: .zero, resource: .init(rawValue: 99)))
            let badSnapshot = try XCTUnwrap(BoxSceneSnapshot(eye: snapshot.eye, target: snapshot.target,
                                                              boxes: [], meshPlacements: [missing]))
            let initial = NativeStreetScene.SkinnedFrame(snapshot: snapshot, pose: skeleton.restPose)
            let skin = StreetMeshSkin(handle: handle, binding: asset.binding, framesInFlight: 3, budgetBytes: 8192)
            let owner = TransactionProbe()
            let scene = try XCTUnwrap(NativeStreetScene.stagingSkinned(meshTable: table, initialFrame: initial, skin: skin) { frame, input in
                let view = input.horizontal < 0 ? badSnapshot : frame.snapshot
                let candidatePose = input.action ? wrong.restPose : (input.horizontal > 0 ? overflow : pose)
                let next = NativeStreetScene.SkinnedFrame(snapshot: view, pose: candidatePose)
                if input.reset {
                    return .holding(frame: frame) { owner.effects += 1 }
                }
                if input.vertical != 0 {
                    return .holding(frame: next) { owner.effects += 1 }
                }
                return .init(frame: next) {
                    owner.effects += 1
                    owner.committedPose = owner.session?.pose
                    owner.commitReentry = owner.session?.advance(.init(elapsedSeconds: 0))
                }
            })
            let session = NativeStreetSceneSession(scene: scene)
            owner.session = session
            XCTAssertEqual(session.advance(.init(elapsedSeconds: 0, action: true)), .rejectedResource)
            XCTAssertEqual(session.advance(.init(elapsedSeconds: 0, vertical: 1)), .rejectedResource)
            XCTAssertEqual(session.advance(.init(elapsedSeconds: 0, horizontal: -1)), .rejectedResource)
            XCTAssertEqual(session.advance(.init(elapsedSeconds: 0, horizontal: 1)), .rejectedResource)
            XCTAssertEqual(owner.effects, 0)
            XCTAssertEqual(session.pose?.locals, initial.pose.locals)
            XCTAssertEqual(session.advance(.init(elapsedSeconds: 0, reset: true)), .unchanged)
            XCTAssertEqual(owner.effects, 1)
            XCTAssertEqual(session.advance(.init(elapsedSeconds: 0)), .updated)
            XCTAssertEqual(owner.effects, 2)
            XCTAssertEqual(owner.committedPose?.locals, pose.locals)
            XCTAssertEqual(owner.commitReentry, .alreadyUpdating)
            owner.session = nil
        }
    }
    private static func config() throws -> (SceneMeshResourceTable, BoxSceneSnapshot) {
        let vertices = [SceneMesh.Vertex(position: [-1, 1, 0], normal: [0, 0, 1]),
                        SceneMesh.Vertex(position: [1, 1, 0], normal: [0, 0, 1]),
                        SceneMesh.Vertex(position: [0, 3, 0], normal: [0, 0, 1])]
        let red = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [1, 0, 0]))
        let blue = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [0, 0, 1]))
        let left = SceneMeshResourceTable.Handle(rawValue: 1)
        let right = SceneMeshResourceTable.Handle(rawValue: 2)
        let table = try XCTUnwrap(SceneMeshResourceTable([.init(handle: left, mesh: red), .init(handle: right, mesh: blue)]))
        let placements = [try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: [-2, 0, 0], resource: left)),
                          try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: [2, 0, 0], resource: right))]
        let snapshot = try XCTUnwrap(BoxSceneSnapshot(eye: [0, 3, 8], target: [0, 1.5, -8],
                                                       boxes: [], meshPlacements: placements))
        return (table, snapshot)
    }

    func testExplicitConfigurationRejectsMissingAndLegacyMeshHandles() throws {
        let (table, snapshot) = try Self.config()
        XCTAssertNotNil(NativeStreetScene(meshTable: table, snapshot: snapshot))
        XCTAssertNil(NativeStreetScene(meshTable: try XCTUnwrap(SceneMeshResourceTable([])), snapshot: snapshot))
        let implicit = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: .zero))
        let invalid = try XCTUnwrap(BoxSceneSnapshot(eye: snapshot.eye, target: snapshot.target,
                                                      boxes: [], meshPlacements: [implicit]))
        XCTAssertNil(NativeStreetScene(meshTable: table, snapshot: invalid))
    }

    func testManualMeshPreviewRequiresADeclaredBoundForTheInitialTable() throws {
        let (table, snapshot) = try Self.config()
        let tooSmall = NativeStreetScene.ManualMeshPreview(
            maximumLogicalMeshBytesInUse: table.estimatedLogicalBytes - 1
        ) { table }
        XCTAssertNil(NativeStreetScene(meshTable: table, snapshot: snapshot, manualMeshPreview: tooSmall))

        let bounded = NativeStreetScene.ManualMeshPreview(
            maximumLogicalMeshBytesInUse: table.estimatedLogicalBytes
        ) { table }
        XCTAssertNotNil(NativeStreetScene(meshTable: table, snapshot: snapshot, manualMeshPreview: bounded))

        let unbounded = NativeStreetScene.ManualMeshPreview(
            maximumLogicalMeshBytesInUse: 2 * SceneMeshResourceTable.maximumLogicalBytes + 1
        ) { table }
        XCTAssertNil(NativeStreetScene(meshTable: table, snapshot: snapshot, manualMeshPreview: unbounded))
    }

    func testBoundedInputAndGameReducerUpdateResetAndRejectBadHandle() async throws {
        try await MainActor.run {
            let (table, initial) = try Self.config()
            let scene = try XCTUnwrap(NativeStreetScene(meshTable: table, snapshot: initial) { current, input in
                if input.reset { return initial }
                if input.action {
                    guard let unknown = BoxSceneSnapshot.MeshPlacement(translation: .zero, resource: .init(rawValue: 99))
                    else { return nil }
                    return BoxSceneSnapshot(eye: current.eye, target: current.target, boxes: [], meshPlacements: [unknown])
                }
                let dx = Float(input.elapsedSeconds) * input.horizontal
                guard dx != 0 else { return nil }
                return BoxSceneSnapshot(eye: current.eye + [dx, 0, 0], target: current.target,
                                        boxes: current.boxes, meshPlacements: current.meshPlacements)
            })
            let session = NativeStreetSceneSession(scene: scene)
            let malformed = NativeStreetSceneInput(elapsedSeconds: .nan, horizontal: .infinity, vertical: -5)
            XCTAssertEqual(malformed.elapsedSeconds, 0)
            XCTAssertEqual(malformed.horizontal, 0)
            XCTAssertEqual(malformed.vertical, -1)
            XCTAssertEqual(session.advance(malformed), .unchanged)
            let step = NativeStreetSceneInput(elapsedSeconds: 10, horizontal: 20)
            XCTAssertEqual(step.elapsedSeconds, 0.1)
            XCTAssertEqual(step.horizontal, 1)
            XCTAssertEqual(session.advance(step), .updated)
            XCTAssertEqual(session.snapshot.eye, initial.eye + [0.1, 0, 0])
            let accepted = session.snapshot
            XCTAssertEqual(session.advance(NativeStreetSceneInput(elapsedSeconds: 0, action: true)), .rejectedResource)
            XCTAssertEqual(session.snapshot, accepted)
            XCTAssertEqual(session.advance(NativeStreetSceneInput(elapsedSeconds: -1, reset: true)), .updated)
            XCTAssertEqual(session.snapshot, initial)
        }
    }

    func testReplayStepIdentityTravelsWithAcceptedNativeFrameInput() async throws {
        try await MainActor.run {
            let (table, initial) = try Self.config()
            let missing = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: .zero, resource: .init(rawValue: 99)))
            let scene = try XCTUnwrap(NativeStreetScene(meshTable: table, snapshot: initial) { current, input in
                if input.reset { return initial }
                if input.action {
                    return BoxSceneSnapshot(eye: current.eye, target: current.target, boxes: [], meshPlacements: [missing])
                }
                let dx = Float(input.elapsedSeconds) * input.horizontal
                return BoxSceneSnapshot(eye: current.eye + [dx, 0, 0], target: current.target,
                                        boxes: current.boxes, meshPlacements: current.meshPlacements)
            })
            let live = NativeStreetSceneInput(elapsedSeconds: 0.1, horizontal: -1)
            let ordinary = NativeStreetSceneSession(scene: scene).advanceFrame(liveInput: live)
            XCTAssertNil(ordinary.frame.routeFrameID)

            let replay = try scene.replayingForWindowProbe([
                .init(elapsedSeconds: 1.0 / 60, horizontal: 1),
                .init(elapsedSeconds: 0, action: true),
                .init(elapsedSeconds: 0, reset: true),
            ])
            let session = NativeStreetSceneSession(scene: replay)
            let first = session.advanceFrame(liveInput: live)
            XCTAssertEqual(first.result, .updated)
            guard case let .explicit(firstSnapshot, firstID) = first.frame else { return XCTFail("Expected explicit frame") }
            XCTAssertEqual(firstID, 1)
            XCTAssertEqual(firstSnapshot.eye, initial.eye + [Float(1.0 / 60), 0, 0])

            let rejected = session.advanceFrame(liveInput: live)
            XCTAssertEqual(rejected.result, .rejectedResource)
            XCTAssertNil(rejected.frame.routeFrameID)
            XCTAssertEqual(session.snapshot, firstSnapshot)

            let reset = session.advanceFrame(liveInput: live)
            guard case let .explicit(resetSnapshot, resetID) = reset.frame else { return XCTFail("Expected reset frame") }
            XCTAssertEqual(resetID, 3)
            XCTAssertEqual(resetSnapshot, initial)
            XCTAssertEqual(first.frame.routeFrameID, 1)
            let exhausted = session.advanceFrame(liveInput: live)
            XCTAssertEqual(exhausted.result, .unchanged)
            XCTAssertNil(exhausted.frame.routeFrameID)
            XCTAssertEqual(session.snapshot, initial)
        }
    }

    func testNativeSkinReducerAndDirectSDRAndHDRPasses() async throws {
        let path = ProcessInfo.processInfo.environment["AEGIS_TEST_IMPORTED_RIG_PACK"]
        try await Self.checkSkin(path: path, budget: 4096)
    }

    func testPairedSleevesThroughNativeSkinPasses() async throws {
        try await Self.checkSleeves(directoryKey: "AEGIS_TEST_SLEEVE_DIR", split: false)
    }

    func testSplitSleevesThroughNativeSkinPasses() async throws {
        try await Self.checkSleeves(directoryKey: "AEGIS_TEST_SPLIT_SLEEVE_DIR", split: true)
    }

    private static func checkSleeves(directoryKey: String, split: Bool) async throws {
        guard let directory = ProcessInfo.processInfo.environment[directoryKey] else {
            throw XCTSkip("Opt-in Blender sleeve exports")
        }
        let prefix = split ? "Split" : ""
        for (sides, bytes) in [(8, split ? 12984 : 11584), (16, split ? 24184 : 22784)] {
            for layer in ["Inner", "Outer"] {
                let name = "\(prefix)\(layer)\(sides).json"
                let path = URL(fileURLWithPath: directory).appendingPathComponent(name).path
                try await checkSkin(path: path, budget: bytes, sleeveVertices: (sides + (split ? 1 : 0)) * 5)
            }
        }
    }

    private static func checkSkin(path: String?, budget: Int, sleeveVertices: Int? = nil) async throws {
        try await MainActor.run {
            let (staticTable, snapshot) = try Self.config()
            let asset: SkinnedMeshPack.Asset
            if let path {
                asset = try SkinnedMeshPack.read(from: URL(fileURLWithPath: path))
            } else {
                asset = try SkinnedMeshPack.bundledLab()
            }
            if let sleeveVertices {
                XCTAssertEqual(asset.binding.mesh.vertices.count, sleeveVertices)
                guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
                let queue = try XCTUnwrap(device.makeCommandQueue())
                XCTAssertThrowsError(try SkinDeformationPass(skin: asset.binding, queue: queue,
                    framesInFlight: 3, budgetBytes: budget - 1)) { error in
                    XCTAssertEqual(error as? SkinDeformationPass.Rejection, .invalidBudget)
                }
            }
            let handle = staticTable.entries[0].handle
            let table = try XCTUnwrap(SceneMeshResourceTable([
                .init(handle: handle, mesh: asset.binding.mesh), staticTable.entries[1]
            ]))
            let skeleton = asset.binding.skeleton
            let wrong = try XCTUnwrap(Skeleton(id: skeleton.id ^ 1, joints: skeleton.joints, maximumJoints: 2))
            let pose = try XCTUnwrap(asset.clip.sample(at: asset.clip.durationSeconds * 0.875))
            let huge = try XCTUnwrap(Skeleton.Transform(translation: [.greatestFiniteMagnitude, 0, 0]))
            let overflow = try XCTUnwrap(skeleton.pose(localTransforms: [huge, huge]))
            let skin = StreetMeshSkin(handle: handle, binding: asset.binding, framesInFlight: 3, budgetBytes: budget)
            let initial = NativeStreetScene.SkinnedFrame(snapshot: snapshot, pose: skeleton.restPose)
            let config = try XCTUnwrap(NativeStreetScene(meshTable: table, initialFrame: initial, skin: skin) { frame, input in
                if input.reset { return initial }
                if input.action { return .init(snapshot: frame.snapshot, pose: wrong.restPose) }
                if input.vertical != 0 { return .init(snapshot: frame.snapshot, pose: overflow) }
                if input.horizontal != 0 { return .init(snapshot: frame.snapshot, pose: pose) }
                return nil
            })
            let session = NativeStreetSceneSession(scene: config)
            XCTAssertEqual(session.advance(.init(elapsedSeconds: 0, action: true)), .rejectedResource)
            XCTAssertEqual(session.advance(.init(elapsedSeconds: 0, vertical: 1)), .rejectedResource)
            XCTAssertEqual(session.pose?.locals, initial.pose.locals)
            XCTAssertEqual(session.advance(.init(elapsedSeconds: 0, horizontal: 1)), .updated)
            XCTAssertEqual(session.pose?.locals, pose.locals)
            XCTAssertEqual(session.advance(.init(elapsedSeconds: 0, reset: true)), .updated)
            XCTAssertEqual(session.pose?.locals, initial.pose.locals)

            let change = NativeStreetSceneInput(elapsedSeconds: 0, horizontal: 1)
            let idle = NativeStreetSceneInput(elapsedSeconds: 0)
            let reset = NativeStreetSceneInput(elapsedSeconds: 0, reset: true)
            XCTAssertFalse(config.requiresReplayIdentity)
            XCTAssertNil(session.advanceFrame(liveInput: change).frame.routeFrameID)
            XCTAssertEqual(session.advance(reset), .updated)
            XCTAssertThrowsError(try config.replayingForWindowProbe([]))
            let trace = try config.replayingForWindowProbe([change, change, idle, .init(elapsedSeconds: 0, action: true), reset, change])
            XCTAssertTrue(trace.requiresReplayIdentity)
            let playback = NativeStreetSceneSession(scene: trace)
            let expected: [(NativeStreetSceneSession.AdvanceResult, UInt64?)] = [
                (.updated, 1), (.updated, nil), (.unchanged, nil), (.rejectedResource, nil), (.updated, 5), (.updated, 6),
                (.unchanged, nil)
            ]
            for (index, item) in expected.enumerated() {
                let frame = playback.advanceFrame(liveInput: reset)
                XCTAssertEqual(frame.result, item.0)
                XCTAssertEqual(frame.frame.routeFrameID, item.1)
                guard case let .skinned(view, held, _) = frame.frame else { return XCTFail("Lost skinned frame") }
                XCTAssertEqual(view, snapshot)
                XCTAssertEqual(held.locals, index == 4 ? initial.pose.locals : pose.locals)
            }

            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
            let plan = try XCTUnwrap(OffscreenFramePlan(width: 256, height: 256, maximumBufferBytes: device.maxBufferLength,
                                                        budgetBytes: 2 * 1024 * 1024))
            let layout = StreetLayout(footprint: Bounds([-30, -40], [30, 25]), buildings: [],
                                      playerStart: [0, 7], carStart: [0, 0], goal: [0, -20])
            for path: NativeStreetColorPath in [.directSDR, .linearHDRToSDR] {
                let host = Application(layout: layout, title: "Skin fixture", presentation: nil, decoration: nil,
                                       pointLight: nil, colorPath: path, explicitScene: config)
                let renderer = try host.startSession(device: device)
                defer { host.stopSession() }
                let encoder = try NativeStreetPassEncoder(path: path, device: device)
                let targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
                let frame = try XCTUnwrap(NativeStreetFrameAttachments(pass: targets.makeScenePass(),
                                                                      drawableTexture: targets.output, device: device))
                @MainActor func capture() throws -> Data {
                    let candidatePose = session.pose
                    let pose = try XCTUnwrap(candidatePose)
                    let snapshot = session.snapshot
                    let command = try XCTUnwrap(renderer.queue.makeCommandBuffer())
                    XCTAssertEqual(encoder.encode(renderer: renderer, input: .skinned(snapshot, pose),
                                                  frame: frame, slot: 0, command: command, elapsed: nil), .scene)
                    try targets.encodeReadback(command)
                    command.commit()
                    command.waitUntilCompleted()
                    XCTAssertEqual(command.status, .completed)
                    return Data(bytes: targets.readback.contents(), count: plan.readbackBytes)
                }
                let baseline = try capture()
                XCTAssertEqual(session.advance(.init(elapsedSeconds: 0, horizontal: 1)), .updated)
                XCTAssertNotEqual(try capture(), baseline)
                XCTAssertEqual(session.advance(.init(elapsedSeconds: 0, reset: true)), .updated)
                XCTAssertEqual(try capture(), baseline)
            }
        }
    }

    func testNativeExplicitSceneRoutesRegisteredMeshesThroughPassPlan() async throws {
        try await MainActor.run {
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
            let (table, snapshot) = try Self.config()
            let config = try XCTUnwrap(NativeStreetScene(meshTable: table, snapshot: snapshot) { current, input in
                if input.reset { return snapshot }
                return BoxSceneSnapshot(eye: current.eye + [input.horizontal, 0, 0], target: current.target,
                                        boxes: current.boxes, meshPlacements: current.meshPlacements)
            })
            let session = NativeStreetSceneSession(scene: config)
            let layout = StreetLayout(footprint: Bounds([-30, -40], [30, 25]), buildings: [],
                                      playerStart: [0, 7], carStart: [0, 0], goal: [0, -20])
            let host = Application(layout: layout, title: "Explicit scene fixture", presentation: nil, decoration: nil,
                                   pointLight: nil, explicitScene: config)
            let renderer = try host.startSession(device: device)
            defer { host.stopSession() }
            let plan = try XCTUnwrap(OffscreenFramePlan(width: 256, height: 256, maximumBufferBytes: device.maxBufferLength,
                                                        budgetBytes: 2 * 1024 * 1024))
            let targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
            let frame = try XCTUnwrap(NativeStreetFrameAttachments(pass: targets.makeScenePass(), drawableTexture: targets.output,
                                                                  device: device))
            let encoder = try NativeStreetPassEncoder(path: .directSDR, device: device)
            func render(_ snapshot: BoxSceneSnapshot) throws -> Data {
                let command = try XCTUnwrap(renderer.queue.makeCommandBuffer())
                XCTAssertEqual(encoder.encode(renderer: renderer, input: .explicit(snapshot), frame: frame,
                                             slot: 0, command: command, elapsed: nil), .scene)
                try targets.encodeReadback(command)
                command.commit()
                command.waitUntilCompleted()
                XCTAssertEqual(command.status, .completed)
                return Data(bytes: targets.readback.contents(), count: 256 * 256 * 4)
            }
            let pixels = try render(session.snapshot)
            var redCount = 0, blueCount = 0
            for y in 76..<160 {
                for x in 20..<236 {
                    let i = (y * 256 + x) * 4
                    if x < 128, Int(pixels[i + 2]) > Int(pixels[i]) + 80 { redCount += 1 }
                    if x >= 128, Int(pixels[i]) > Int(pixels[i + 2]) + 80 { blueCount += 1 }
                }
            }
            XCTAssertGreaterThan(redCount, 100)
            XCTAssertGreaterThan(blueCount, 100)
            XCTAssertEqual(session.advance(.init(elapsedSeconds: 1.0 / 60, horizontal: 1)), .updated)
            XCTAssertNotEqual(try render(session.snapshot), pixels)
            XCTAssertEqual(session.advance(.init(elapsedSeconds: 0, reset: true)), .updated)
            XCTAssertEqual(try render(session.snapshot), pixels)
        }
    }
}
