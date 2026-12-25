import AegisCore
import simd
import XCTest

final class WorldAndAnimationSystemsTests: XCTestCase {
    func testAnimationGraphCrossFadeOneShotAndTwoBoneIK() {
        var graph = AnimationGraph(initialState: "idle")
        graph.transition(to: "walk", durationSeconds: 0.4)
        graph.playOneShot(.init(name: "wave", durationSeconds: 0.5, blendInSeconds: 0.1, blendOutSeconds: 0.1, boneMask: [1]))
        graph.step(deltaSeconds: 0.2)

        let from = [AnimationGraph.BonePose(position: .zero), AnimationGraph.BonePose(position: .zero)]
        let to = [AnimationGraph.BonePose(position: SIMD3(1, 0, 0)), AnimationGraph.BonePose(position: SIMD3(1, 0, 0))]
        let shot = [AnimationGraph.BonePose(position: SIMD3(0, 9, 0)), AnimationGraph.BonePose(position: SIMD3(0, 10, 0))]
        let evaluated = graph.evaluate(fromPose: from, toPose: to, oneShotPose: shot)
        XCTAssertEqual(evaluated[0].position.x, 0.5, accuracy: 0.01) // unmasked root blends idle->walk
        XCTAssertGreaterThan(evaluated[1].position.y, 9.0)            // masked bone blends one-shot wave

        let ik = AnimationGraph.solveTwoBoneIK(
            root: SIMD3(0, 1, 0), upperLength: 0.5, lowerLength: 0.5,
            target: SIMD3(0, 0.2, 0), poleDirection: SIMD3(0, 0, 1))
        XCTAssertEqual(simd_distance(ik.end, SIMD3(0, 0.2, 0)), 0, accuracy: 0.001)
        XCTAssertEqual(simd_distance(SIMD3(0, 1, 0), ik.mid), 0.5, accuracy: 0.001)
        XCTAssertEqual(simd_distance(ik.mid, ik.end), 0.5, accuracy: 0.001)
    }

    func testNavigationMeshMultiSectorPortalAndDynamicReroute() throws {
        var nav = NavigationMesh()
        let s0 = NavigationMesh.SectorID(rawValue: 0)
        let s1 = NavigationMesh.SectorID(rawValue: 1)
        let a = NavigationMesh.NodeID(sector: s0, localIndex: 0)
        let b = NavigationMesh.NodeID(sector: s0, localIndex: 1)
        let c = NavigationMesh.NodeID(sector: s0, localIndex: 2)
        let portal = NavigationMesh.NodeID(sector: s1, localIndex: 0)
        nav.addNode(.init(id: a, center: SIMD3(0, 0, 0), radiusMeters: 1))
        nav.addNode(.init(id: b, center: SIMD3(5, 0, 0), radiusMeters: 1))
        nav.addNode(.init(id: c, center: SIMD3(5, 0, 4), radiusMeters: 1))
        nav.addNode(.init(id: portal, center: SIMD3(10, 0, 0), radiusMeters: 1))
        nav.connect(a, b); nav.connect(b, portal)
        nav.connect(a, c); nav.connect(c, portal)

        let direct = try XCTUnwrap(nav.findPath(from: a, to: portal))
        XCTAssertEqual(direct, [a, b, portal])

        nav.setBlocked(b, true)
        let rerouted = try XCTUnwrap(nav.findPath(from: a, to: portal))
        XCTAssertEqual(rerouted, [a, c, portal])
    }

    func testTrafficNetworkSignalsAndIDMBraking() throws {
        var signal = try XCTUnwrap(TrafficNetwork.IntersectionSignal(
            greenDuration: 10, yellowDuration: 2, redDuration: 10, pedestrianPhaseDuration: 5))
        XCTAssertEqual(signal.vehiclePhase, .green)
        XCTAssertFalse(signal.pedestriansMayCross)
        signal.advance(11)
        XCTAssertEqual(signal.vehiclePhase, .yellow)
        signal.advance(12)
        XCTAssertEqual(signal.vehiclePhase, .red)
        XCTAssertTrue(signal.pedestriansMayCross)

        var lane = [TrafficNetwork.VehicleState(id: 1, laneID: 0, positionMeters: 0, speedMPS: 12, desiredSpeedMPS: 14)]
        for _ in 0..<60 {
            TrafficNetwork.stepLane(&lane, dt: 0.1, redStopPositionMeters: 25)
        }
        XCTAssertLessThan(lane[0].speedMPS, 1.0, "Vehicle approaching red stop line must brake smoothly")
        XCTAssertLessThanOrEqual(lane[0].positionMeters, 25.5, "Vehicle must not blow far past red stop line")
    }

    func testWeatherConsequenceStateCoherence() {
        var weather = WeatherConsequenceState.clear
        XCTAssertEqual(weather.tyreGripMultiplier, 1.0, accuracy: 0.001)
        for _ in 0..<20 {
            weather = weather.stepped(deltaSeconds: 1.0, targetRain: 1.0, targetFog: 0.8, targetWindMPS: 15)
        }
        XCTAssertGreaterThan(weather.puddleWetness, 0.9)
        XCTAssertLessThan(weather.tyreGripMultiplier, 0.65)
        XCTAssertGreaterThan(weather.fogExtinctionPerMeter, 0.03)
        XCTAssertGreaterThan(weather.rainAudioGain, 0.9)
        XCTAssertGreaterThan(weather.npcShelterBias, 0.85)
    }
}
