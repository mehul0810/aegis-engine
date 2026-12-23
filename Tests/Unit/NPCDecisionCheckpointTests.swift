import AegisAssets
import AegisCore
import Foundation
import XCTest

final class NPCDecisionCheckpointTests: XCTestCase {
    typealias Progress = NPCDecisionBatch.Progress
    typealias Codec = NPCDecisionCheckpoint

    func testPrecheckedCheckpointRejectsDisconnectedFrontierAtomically() throws {
        let grid = try XCTUnwrap(NPCNavigationGrid(revision: 2, width: 4, height: 1,
            walkable: [true, true, true, true], blockers: [[2, 0]]))
        let actor = try XCTUnwrap(NPCDecision(memoryCapacity: 1, memoryTicks: 20, sightRadius: 6, cosHalfFOV: -1))
        var actors: [UInt64: NPCDecision] = [1: actor]
        var batch = NPCDecisionBatch()
        _ = try batch.advance(tick: 1, actors: &actors, maximumSearches: 1, maximumExpansions: 1,
            input: { _ in .init(observer: .zero, facing: [1, 0],
                stimuli: [.init(id: 7, cell: [3, 0], visible: false, hearingRadius: 6, strength: 1)], grid: grid) },
            hasLineOfSight: { _, _, _ in true }, utility: { _, _, _ in 1 })
        let progress = try batch.progress(actors: actors)
        XCTAssertEqual(progress.actors[0].navigation?.pendingExpansions, 1)
        let knowledge = try XCTUnwrap(actors[1]?.knowledge(in: 1))
        let original = try Codec.encode(progress, contentID: 42)
        var altered = original
        altered[39] |= 1
        let inconsistent = try Codec.decode(altered, contentID: 42, tick: 1)
        var restored: [UInt64: NPCDecision] = [1: try XCTUnwrap(NPCDecision(resuming: knowledge,
            in: 1, through: 1, sightRadius: 6, cosHalfFOV: -1))]
        XCTAssertThrowsError(try NPCDecisionBatch(resuming: inconsistent, actors: &restored,
                                                  maximumExpansions: 1, grid: { _ in grid }))
        XCTAssertEqual(restored[1]?.knowledge(in: 1), knowledge)
        XCTAssertNil(try batch.progress(actors: restored).actors[0].navigation)
        let valid = try Codec.decode(original, contentID: 42, tick: 1)
        let retry = try NPCDecisionBatch(resuming: valid, actors: &restored,
                                          maximumExpansions: 1, grid: { _ in grid })
        XCTAssertEqual(try retry.progress(actors: restored), progress)
    }

    func testMovingWithoutSearchBudgetDiscardsOldFrontierBeforeCheckpoint() throws {
        let grid = try XCTUnwrap(NPCNavigationGrid(revision: 1, width: 4, height: 1,
            walkable: [true, true, true, true], blockers: []))
        let initial = try XCTUnwrap(NPCDecision(memoryCapacity: 1, memoryTicks: 20, sightRadius: 6, cosHalfFOV: -1))
        var actors: [UInt64: NPCDecision] = [1: initial]
        var batch = NPCDecisionBatch()
        func step(_ batch: inout NPCDecisionBatch, _ actors: inout [UInt64: NPCDecision],
                  tick: UInt64, observer: NPCDecision.Cell, searches: Int, expansions: UInt) throws -> NPCDecisionBatch.Report {
            try batch.advance(tick: tick, actors: &actors, maximumSearches: searches, maximumExpansions: expansions,
                input: { _ in .init(observer: observer, facing: [1, 0], stimuli: tick == 1
                    ? [.init(id: 7, cell: [3, 0], visible: true, hearingRadius: 0, strength: 1)] : [], grid: grid) },
                hasLineOfSight: { _, _, _ in true }, utility: { _, _, _ in 1 })
        }
        _ = try step(&batch, &actors, tick: 1, observer: .zero, searches: 1, expansions: 1)
        XCTAssertEqual(try batch.progress(actors: actors).actors[0].navigation?.pendingExpansions, 1)
        _ = try step(&batch, &actors, tick: 2, observer: [1, 0], searches: 0, expansions: 0)
        let progress = try batch.progress(actors: actors)
        XCTAssertNil(progress.actors[0].navigation)
        let checkpoint = try Codec.decode(Codec.encode(progress, contentID: 42), contentID: 42, tick: 2)
        let knowledge = try XCTUnwrap(actors[1]?.knowledge(in: 2))
        var restoredActors: [UInt64: NPCDecision] = [1: try XCTUnwrap(NPCDecision(resuming: knowledge, in: 2,
            through: 2, sightRadius: 6, cosHalfFOV: -1))]
        var restored = try NPCDecisionBatch(resuming: checkpoint, actors: &restoredActors,
                                             maximumExpansions: 0, grid: { _ in grid })
        for tick: UInt64 in 3...4 {
            let actual = try step(&batch, &actors, tick: tick, observer: .zero, searches: 1, expansions: 2)
            let replay = try step(&restored, &restoredActors, tick: tick, observer: .zero, searches: 1, expansions: 2)
            XCTAssertEqual(actual, replay)
            if tick == 3 { XCTAssertEqual(actual.decisions[1]?.route, .deferred) }
            else { XCTAssertEqual(actual.decisions[1]?.route, .path([[0, 0], [1, 0], [2, 0], [3, 0]])) }
        }
    }

    func testV1BytesAreStableAcrossEncoderAndDecoderChanges() throws {
        // Deliberately independent of the codec's constants and integer helpers.
        let bytes = Data([
            65, 69, 71, 78, 80, 67, 48, 49,
            0, 0, 0, 0, 0, 0, 1, 2,
            0, 0, 0, 0, 0, 0, 0, 9,
            0, 0, 0, 0, 0, 0, 0, 1,
            0, 0, 0, 0, 0, 0, 0, 3,
            0, 0, 0, 0, 0, 0, 0, 7,
            0, 0, 0, 0, 0, 0, 0, 7,
            0, 0, 0, 0, 0, 0, 0, 5,
            0, 2, 0, 3, 1, 1, 0, 4,
            0, 0, 0, 0, 0, 0, 0, 6
        ])
        let route = NPCDecision.NavigationProgress(revision: 5, start: [2, 3],
                                                    goal: [257, 4], pendingExpansions: 5)
        let progress = try XCTUnwrap(Progress(tick: 9, lastServed: 7, precheckReachability: true,
                                              actors: [.init(id: 7, navigation: route)]))
        XCTAssertEqual(try Codec.encode(progress, contentID: 258), bytes)
        XCTAssertEqual(try Codec.decode(bytes, contentID: 258, tick: 9), progress)
    }

    func testMixedGridsResumeWithoutAnotherObservation() throws {
        let ids: [UInt64] = [0, 400, .max]
        let horizontal = try XCTUnwrap(NPCNavigationGrid(revision: .max, width: 4, height: 1,
            walkable: [true, true, true, true], blockers: []))
        let vertical = try XCTUnwrap(NPCNavigationGrid(revision: 0, width: 1, height: 5,
            walkable: [true, true, true, true, true], blockers: []))
        let initial = try XCTUnwrap(NPCDecision(memoryCapacity: 1, memoryTicks: 20, sightRadius: 6, cosHalfFOV: -1))
        var actors = Dictionary(uniqueKeysWithValues: ids.map { ($0, initial) })
        var batch = NPCDecisionBatch()
        func step(_ owner: inout NPCDecisionBatch, _ group: inout [UInt64: NPCDecision],
                  _ tick: UInt64) throws -> NPCDecisionBatch.Report {
            try owner.advance(tick: tick, actors: &group, maximumSearches: 2,
                maximumExpansions: 2, input: { id in
                    let cue = NPCDecision.Stimulus(id: 7, cell: id == 0 ? [2, 0] : [0, 4],
                                                    visible: true, hearingRadius: 0, strength: 1)
                    return .init(observer: id == 0 ? [1, 0] : .zero, facing: [1, 0],
                        stimuli: tick == 1 && id != 400 ? [cue] : [], grid: id == 0 ? horizontal : vertical)
                }, hasLineOfSight: { _, _, _ in true }, utility: { _, _, _ in 1 })
        }
        _ = try step(&batch, &actors, 1)
        let saved = try batch.progress(actors: actors)
        XCTAssertEqual(saved.lastServed, .max)
        XCTAssertNil(saved.actors[1].navigation)
        XCTAssertEqual(saved.actors[2].navigation?.pendingExpansions, 1)
        let data = try Codec.encode(saved, contentID: 7)
        let progress = try Codec.decode(data, contentID: 7, tick: 1)
        XCTAssertEqual(progress, saved)
        var minds = try actors.mapValues { actor in
            try XCTUnwrap(NPCDecision(resuming: XCTUnwrap(actor.knowledge(in: 1)), in: 1, through: 1,
                                       sightRadius: 6, cosHalfFOV: -1))
        }
        var restored = try NPCDecisionBatch(resuming: progress, actors: &minds, maximumExpansions: 2,
            grid: { $0 == 0 ? horizontal : vertical })
        for tick: UInt64 in 2...4 {
            XCTAssertEqual(try step(&restored, &minds, tick), try step(&batch, &actors, tick))
        }
    }

    func testFullRosterAndSlicedInputHaveCanonicalBytes() throws {
        let records: [Progress.Actor] = (0..<64).map { id in
            .init(id: UInt64(id), navigation: .init(revision: UInt64(id), start: [4095, 0],
                goal: [0, 0], pendingExpansions: 120))
        }
        let progress = try XCTUnwrap(Progress(tick: .max, lastServed: 0,
            precheckReachability: true, actors: records))
        let data = try Codec.encode(progress, contentID: .max)
        XCTAssertEqual(data.count, Codec.maximumBytes)
        let sliced = (Data([1]) + data).dropFirst()
        let restored = try Codec.decode(sliced, contentID: .max, tick: .max)
        XCTAssertEqual(restored, progress)
        XCTAssertEqual(try Codec.encode(restored, contentID: .max), data)
        XCTAssertThrowsError(try Codec.decode(data + Data([0]), contentID: .max, tick: .max))
        XCTAssertThrowsError(try Codec.decode(data, contentID: 0, tick: .max))
        XCTAssertThrowsError(try Codec.decode(data, contentID: .max, tick: 0))
    }

    func testRejectsMalformedFramingActorOrderAndHiddenState() throws {
        let progress = try XCTUnwrap(Progress(tick: 9, lastServed: nil, precheckReachability: false,
            actors: [.init(id: 3, navigation: nil), .init(id: 4, navigation: nil)]))
        let valid = try Codec.encode(progress, contentID: 1)
        for length in 0..<valid.count {
            XCTAssertThrowsError(try Codec.decode(valid.prefix(length), contentID: 1, tick: 9))
        }
        // Magic, count, flags, absent cursor, unused fields, duplicate ID, invalid search.
        for (offset, value) in [(0, 0), (24, 255), (39, 4), (47, 1), (63, 2),
                                (71, 1), (87, 3), (104, 255)] {
            var data = valid
            data[offset] = UInt8(value)
            XCTAssertThrowsError(try Codec.decode(data, contentID: 1, tick: 9))
        }
        XCTAssertEqual(try Codec.decode(valid, contentID: 1, tick: 9), progress)
    }

    func testImpossibleGeometryAndCountsFailBeforeNarrowing() throws {
        for (start, count): (NPCDecision.Cell, UInt) in [([.min, 1], 1), ([.max, 0], 1),
            ([64, 64], 1), ([0, 0], 1), ([1, 0], .max), ([1, 0], 0)] {
            let progress = try XCTUnwrap(Progress(tick: 1, lastServed: 1, precheckReachability: false,
                actors: [.init(id: 1, navigation: .init(revision: 1, start: start,
                    goal: .zero, pendingExpansions: count))]))
            XCTAssertThrowsError(try Codec.encode(progress, contentID: 0))
        }
    }
}
