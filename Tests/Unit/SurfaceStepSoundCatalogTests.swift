import AegisCore
import XCTest

final class SurfaceStepSoundCatalogTests: XCTestCase {
    private typealias Catalog = SurfaceStepSoundCatalog

    private func set(_ ids: UInt64...) throws -> SurfaceStepSoundCatalog.Variants {
        try XCTUnwrap(SurfaceStepSoundCatalog.Variants(sampleIDs: ids))
    }

    private func cue(_ source: inout SurfaceStep, id: UInt64, material: SurfaceStep.Material? = .stone,
                     footwear: SurfaceStep.Footwear = .hard, action: SurfaceStep.Action = .walk,
                     wetness: Float = 0, force: Float = 1, optionalVoice: Bool = true) throws -> SurfaceStep.Cue {
        try XCTUnwrap(source.contact(id: id, grounded: true, at: [2,-1], heading: 0,
            material: material, wetness: wetness, force: force, footwear: footwear,
            action: action, optionalVoice: optionalVoice))
    }

    func testExactMaterialFootwearActionMoistureAndStableVariation() throws {
        let dry = try set(10,11,12,13)
        let soft = try set(20)
        let wet = try set(30)
        let wood = try set(40)
        let water = try set(50)
        let landing = try set(60)
        let catalog = try XCTUnwrap(Catalog(rules: [
            .init(material: .stone, action: .walk, footwear: .hard, moisture: .dry, samples: dry),
            .init(material: .stone, action: .walk, footwear: .soft, moisture: .dry, samples: soft),
            .init(material: .stone, action: .walk, footwear: .hard, moisture: .wet, samples: wet),
            .init(material: .timber, action: .run, footwear: .soft, moisture: .dry, samples: wood),
            .init(material: .shallowWater, action: .slide, footwear: .hard, moisture: .wet, samples: water),
            .init(material: .timber, action: .land, footwear: .soft, moisture: .dry, samples: landing)
        ], wetThreshold: 0.25))

        func run() throws -> [Catalog.Selection] {
            var actor = SurfaceStep(seed: 1)
            var cursor = SurfaceStepSoundCursor()
            var result = [Catalog.Selection]()
            for id in UInt64(1)...4 {
                let event = try cue(&actor, id: id)
                let selected = try XCTUnwrap(cursor.select(event, catalog: catalog, isResident: { _ in true }))
                XCTAssertEqual(selected.impact?.sampleID, UInt64(event.variant) + 10)
                result.append(selected)
            }
            XCTAssertEqual(Set(result.compactMap { $0.impact?.sampleID }), Set([10,11,12,13]))
            // A cancelled swing is rejected by the existing carrier; no cue
            // reaches sample selection and the identifier remains available.
            XCTAssertNil(actor.contact(id: 5, grounded: false, at: .zero, heading: 0,
                material: nil, wetness: 0, force: 1, footwear: .soft, action: .walk))
            let softStep = try cue(&actor, id: 5, material: nil, footwear: .soft, force: 0.25)
            let softResult = try XCTUnwrap(cursor.select(softStep, catalog: catalog, isResident: { _ in true }))
            XCTAssertEqual(softResult.impact?.sampleID, 20)
            XCTAssertEqual(softResult.impact?.level, softStep.gain)
            XCTAssertEqual(softResult.impact?.pitch, softStep.pitch)
            XCTAssertEqual(softResult.center, softStep.center)
            result.append(softResult)

            let running = try cue(&actor, id: 6, material: .timber, footwear: .soft, action: .run)
            let runResult = try XCTUnwrap(cursor.select(running, catalog: catalog, isResident: { _ in true }))
            XCTAssertEqual(runResult.impact?.sampleID, 40)
            result.append(runResult)

            let landed = try cue(&actor, id: 7, material: .timber, footwear: .soft, action: .land)
            let landResult = try XCTUnwrap(cursor.select(landed, catalog: catalog, isResident: { _ in true }))
            XCTAssertEqual(landResult.impact?.sampleID, 60)
            result.append(landResult)

            let wetStep = try cue(&actor, id: 8, wetness: 0.5)
            let wetResult = try XCTUnwrap(cursor.select(wetStep, catalog: catalog, isResident: { _ in true }))
            XCTAssertEqual(wetResult.impact?.sampleID, 30)
            XCTAssertEqual(wetResult.moisture, .wet)
            result.append(wetResult)

            let splash = try cue(&actor, id: 9, material: .shallowWater, action: .slide)
            let splashResult = try XCTUnwrap(cursor.select(splash, catalog: catalog, isResident: { _ in true }))
            XCTAssertEqual(splashResult.impact?.sampleID, 50)
            XCTAssertEqual(splashResult.match, .exact)
            result.append(splashResult)
            return result
        }
        XCTAssertEqual(try run(), try run())
    }

    func testResidentFallbackSilenceAndCursorConsumeOnlyOnce() throws {
        let catalog = try XCTUnwrap(Catalog(rules: [
            .init(material: .stone, action: .walk, footwear: .hard, moisture: .wet, samples: try set(1,2)),
            .init(material: .stone, action: .walk, footwear: .hard, moisture: .dry, samples: try set(3))
        ], rustleRules: [.init(action: .walk, footwear: .hard, samples: try set(3,5))],
           defaultImpact: try set(4), wetThreshold: 0.1))
        var actor = SurfaceStep(seed: 8)
        var cursor = SurfaceStepSoundCursor()

        let exact = try cue(&actor, id: 1, wetness: 0.9)
        let selected = try XCTUnwrap(cursor.select(exact, catalog: catalog, isResident: { $0 == 2 }))
        XCTAssertEqual(selected.match, .exact)
        XCTAssertEqual(selected.impact?.sampleID, 2)
        XCTAssertNil(selected.rustle)

        let missingWet = try cue(&actor, id: 2)
        let dry = try XCTUnwrap(cursor.select(missingWet, catalog: catalog, isResident: { $0 == 3 || $0 == 5 }))
        XCTAssertEqual(dry.match, .dryFallback)
        XCTAssertEqual(dry.impact?.sampleID, 3)
        XCTAssertEqual(dry.rustle?.sampleID, 5) // cannot replay primary as rustle
        XCTAssertEqual(dry.rustle?.level, missingWet.rustle)

        let missingMaterial = try cue(&actor, id: 3, material: .timber)
        let fallback = try XCTUnwrap(cursor.select(missingMaterial, catalog: catalog,
                                                   allowRustle: false, isResident: { _ in true }))
        XCTAssertEqual(fallback.match, .defaultFallback)
        XCTAssertEqual(fallback.impact?.sampleID, 4)
        XCTAssertNil(fallback.rustle)

        let absent = try cue(&actor, id: 4)
        var probes = 0
        let silent = try XCTUnwrap(cursor.select(absent, catalog: catalog, isResident: { _ in probes += 1; return false }))
        XCTAssertEqual(silent.match, .silent)
        XCTAssertNil(silent.impact)
        XCTAssertNil(silent.rustle)
        XCTAssertLessThanOrEqual(probes, 16)
        XCTAssertNil(cursor.select(absent, catalog: catalog, isResident: { _ in true }))
        XCTAssertNil(cursor.select(missingWet, catalog: catalog, isResident: { _ in true }))
        XCTAssertEqual(cursor.lastContactID, 4)
        let muted = try cue(&actor, id: 5, optionalVoice: false)
        XCTAssertNil(cursor.select(muted, catalog: catalog, isResident: { _ in true })?.rustle)
        XCTAssertEqual(cursor.lastContactID, 5)
    }

    func testAdmissionAndPressureIndependentSpatialMetadata() throws {
        XCTAssertNil(Catalog.Variants(sampleIDs: []))
        XCTAssertNil(Catalog.Variants(sampleIDs: [1,1]))
        XCTAssertNil(Catalog.Variants(sampleIDs: [1,2,3,4,5]))
        let samples = try set(1)
        let rule = Catalog.Rule(material: .stone, action: .walk, footwear: .hard, moisture: .dry, samples: samples)
        let rustle = Catalog.RustleRule(action: .walk, footwear: .hard, samples: try set(2))
        XCTAssertNil(Catalog(rules: [rule,rule], wetThreshold: 0.2))
        XCTAssertNil(Catalog(rules: [rule], rustleRules: [rustle,rustle], wetThreshold: 0.2))
        XCTAssertNil(Catalog(rules: [rule], wetThreshold: .nan))
        XCTAssertNil(Catalog(rules: [rule], wetThreshold: 0))
        XCTAssertNil(Catalog(rules: [], wetThreshold: 0.2))
        let catalog = try XCTUnwrap(Catalog(rules: [rule], rustleRules: [rustle], wetThreshold: 0.2))
        var actor = SurfaceStep(seed: 1)
        var full = SurfaceStepSoundCursor(), reduced = full
        let event = try cue(&actor, id: 1)
        let a = try XCTUnwrap(full.select(event, catalog: catalog, isResident: { _ in true }))
        let b = try XCTUnwrap(reduced.select(event, catalog: catalog, allowRustle: false, isResident: { _ in true }))
        XCTAssertEqual(a.impact, b.impact)
        XCTAssertNotNil(a.rustle)
        XCTAssertNil(b.rustle)
        let point = SIMD3<Float>(event.center.x, 0, event.center.y)
        let listener = SIMD3<Float>(0,0,-1)
        let expected = event.spatial(height: 0, listener: listener, listenerRight: [1,0,0])
        XCTAssertEqual(a.impact?.spatial(at: point, listener: listener, listenerRight: [1,0,0]), expected)
        XCTAssertEqual(full.lastContactID, reduced.lastContactID)
    }
}
