import AegisCore
import XCTest

final class CharacterAnimationRosterTests: XCTestCase {
    private func rig() throws -> CharacterAnimationRoster.Rig {
        let skeleton = try XCTUnwrap(Skeleton(id: 7, joints: [
            .init(id: 1, parentIndex: nil, restLocal: XCTUnwrap(Skeleton.Transform()))
        ], maximumJoints: 1))
        let mesh = try XCTUnwrap(SceneMesh(vertices: [
            .init(position: [0,0,0], normal: [0,0,1]),
            .init(position: [1,0,0], normal: [0,0,1]),
            .init(position: [0,1,0], normal: [0,0,1])
        ], indices: [0,1,2], linearColor: [0.5,0.5,0.5]))
        let weight = try XCTUnwrap(SkinBinding.Influences(jointIndices: .zero, weights: [1,0,0,0]))
        let skin = try XCTUnwrap(SkinBinding(skeleton: skeleton, mesh: mesh,
            influences: Array(repeating: weight, count: 3)))
        func clip(_ distance: Float) throws -> SkeletalClip {
            let next = try XCTUnwrap(Skeleton.Transform(translation: [distance,0,0]))
            return try XCTUnwrap(SkeletalClip(skeleton: skeleton, durationSeconds: 1, tracks: [
                .init(jointIndex: 0, keyframes: [.init(timeSeconds: 0, transform: skeleton.restPose.locals[0]),
                                                .init(timeSeconds: 1, transform: next)])
            ], maximumKeyframes: 2))
        }
        return .init(id: 9, skin: skin, clips: try [clip(1),clip(2)])
    }

    private let a = CharacterAnimationRoster.Actor(id: 1, generation: 1)
    private let b = CharacterAnimationRoster.Actor(id: 2, generation: 1)

    private func roster() throws -> CharacterAnimationRoster {
        var roster = try CharacterAnimationRoster(rigs: [rig()], maximumActors: 2,
                                                  maximumActiveJoints: 2, maximumSourceKeyframes: 4)
        try roster.spawn(a, rigID: 9, meshIdentifier: XCTUnwrap(.init(rawValue: 11)))
        try roster.spawn(b, rigID: 9, meshIdentifier: XCTUnwrap(.init(rawValue: 12)), initialClip: 1)
        return roster
    }

    func testSharedRigHasIndependentActorPlaybackAndStableOrdering() throws {
        var roster = try roster()
        let initial = roster.snapshot()
        XCTAssertEqual(initial.characters.map(\.actor), [a,b])
        XCTAssertEqual(initial.characters.map(\.meshIdentifier.rawValue), [11,12])
        XCTAssertEqual(initial.activeJoints, 2)
        let first = try roster.advance(expectedTick: 0, seconds: 0.1, updates: [
            .init(actor: b, motion: .travel(distanceMetres: 0.25, metresPerCycle: 1)),
            .init(actor: a)
        ])
        XCTAssertEqual(first.characters[0].currentPose.locals[0].translation.x, 0.1, accuracy: 1e-6)
        XCTAssertEqual(first.characters[1].currentPose.locals[0].translation.x, 0.5, accuracy: 1e-6)
        XCTAssertEqual(first.characters[0].previousPose.locals, initial.characters[0].currentPose.locals)
        let second = try roster.advance(expectedTick: 1, seconds: 0.1, updates: [
            .init(actor: a, transition: .init(clip: 1, fadeSeconds: 0)),
            .init(actor: b)
        ])
        XCTAssertEqual(second.characters[0].previousPose.locals[0].translation, .zero)
        XCTAssertEqual(second.characters[0].currentPose.locals[0].translation.x, 0.2, accuracy: 1e-6)
        XCTAssertEqual(second.characters[1].previousPose.locals, first.characters[1].currentPose.locals)
    }

    func testReplacementAtCapacityIsAtomicAndResetsHistory() throws {
        var roster = try roster()
        _ = try roster.advance(expectedTick: 0, seconds: 0.1, updates: [.init(actor: a),.init(actor: b)])
        let before = roster.snapshot()
        let next = CharacterAnimationRoster.Actor(id: b.id, generation: 2)
        let mesh = try XCTUnwrap(SceneRenderIdentifier(rawValue: 12))
        XCTAssertThrowsError(try roster.replace(b, with: next, rigID: 99, meshIdentifier: mesh))
        XCTAssertThrowsError(try roster.replace(b, with: next, rigID: 9,
            meshIdentifier: XCTUnwrap(.init(rawValue: 11))))
        XCTAssertThrowsError(try roster.replace(b, with: next, rigID: 9, meshIdentifier: mesh, initialClip: 99))
        XCTAssertThrowsError(try roster.replace(b, with: b, rigID: 9, meshIdentifier: mesh))
        XCTAssertEqual(roster.snapshot().characters.map(\.actor), before.characters.map(\.actor))
        XCTAssertEqual(roster.snapshot().characters.map(\.clipTime), before.characters.map(\.clipTime))
        XCTAssertEqual(roster.snapshot().activeJoints, before.activeJoints)
        XCTAssertEqual(roster.completedTicks, before.completedTicks)
        try roster.replace(b, with: next, rigID: 9, meshIdentifier: mesh, initialClip: 1)
        let after = roster.snapshot()
        XCTAssertEqual(after.characters.map(\.actor), [a,next])
        XCTAssertEqual(after.activeJoints, 2)
        XCTAssertEqual(after.completedTicks, before.completedTicks)
        XCTAssertEqual(after.characters[0].currentPose.locals, before.characters[0].currentPose.locals)
        XCTAssertEqual(after.characters[1].clipTime, 0)
        XCTAssertEqual(after.characters[1].previousPose.locals, after.characters[1].currentPose.locals)
        XCTAssertThrowsError(try roster.replace(b, with: next, rigID: 9, meshIdentifier: mesh))
    }

    func testInvalidBatchRetriesWithoutAdvancingAnyActorAndStaleGenerationRefuses() throws {
        var roster = try roster()
        XCTAssertThrowsError(try roster.advance(expectedTick: 0, seconds: 0.1, updates: [
            .init(actor: a), .init(actor: b, motion: .travel(distanceMetres: -.infinity, metresPerCycle: 1))
        ]))
        XCTAssertEqual(roster.completedTicks, 0)
        XCTAssertEqual(roster.snapshot().characters.map(\.clipTime), [0,0])
        XCTAssertThrowsError(try roster.advance(expectedTick: 0, seconds: 0.1, updates: [.init(actor: a),.init(actor: a)]))
        _ = try roster.advance(expectedTick: 0, seconds: 0.1, updates: [.init(actor: a),.init(actor: b)])
        XCTAssertThrowsError(try roster.advance(expectedTick: 0, seconds: 0.1, updates: [.init(actor: a),.init(actor: b)]))
        try roster.remove(b)
        let replacement = CharacterAnimationRoster.Actor(id: 2, generation: 2)
        XCTAssertThrowsError(try roster.spawn(replacement, rigID: 9, meshIdentifier: XCTUnwrap(.init(rawValue: 11))))
        try roster.spawn(replacement, rigID: 9, meshIdentifier: XCTUnwrap(.init(rawValue: 12)))
        XCTAssertThrowsError(try roster.remove(b))
        XCTAssertThrowsError(try roster.advance(expectedTick: 1, seconds: 0.1, updates: [.init(actor: a),.init(actor: b)]))
        XCTAssertEqual(roster.snapshot().characters[1].clipTime, 0)
        XCTAssertEqual(roster.snapshot().characters[1].previousPose.locals, roster.snapshot().characters[1].currentPose.locals)
    }
}
