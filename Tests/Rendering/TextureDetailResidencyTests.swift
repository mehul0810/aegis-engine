import AegisCore
import AegisMetal
import Foundation
import Metal
import XCTest

final class TextureDetailResidencyTests: XCTestCase {
    private func ledger(total: Int, retirement: Int = 1_024) throws -> ResourceResidencyBudget {
        ResourceResidencyBudget(limits: try XCTUnwrap(ResourceResidencyBudgetLimits(
            maximumDecodePeakEstimatedBytes: total, maximumStagingEstimatedBytes: total,
            maximumResidentEstimatedBytes: total, maximumInFlightRetirementEstimatedBytes: retirement,
            maximumTotalEstimatedBytes: total, maximumTotalLogicalBytes: total, maximumLiveLeaseCount: 8)))
    }

    private func estimatedBytes(_ manifest: TextureDetailManifest, first: Int, device: any MTLDevice) throws -> Int {
        let top = manifest.levels[first]
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: manifest.encoding == .sRGB ? .rgba8Unorm_srgb : .rgba8Unorm,
            width: top.width, height: top.height, mipmapped: manifest.levels.count - first > 1)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        let probe = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        return max(try XCTUnwrap(manifest.logicalBytes(firstLevel: first)), probe.allocatedSize)
    }

    func testCookedMipSuffixDimensionsAndByteBounds() throws {
        let manifest = try XCTUnwrap(TextureDetailManifest(contentRevision: 3, width: 5, height: 3, encoding: .sRGB))
        let cooked = try XCTUnwrap(manifest.cookOpaque(rgba: Array(repeating: 127, count: 60)))
        XCTAssertEqual(manifest.levels.map(\.width), [5, 2, 1])
        XCTAssertEqual(manifest.levels.map(\.height), [3, 1, 1])
        XCTAssertEqual(cooked.map(\.count), [60, 8, 4])
        XCTAssertEqual(manifest.logicalBytes(firstLevel: 0), 72)
        XCTAssertEqual(manifest.logicalBytes(firstLevel: 1), 12)
        XCTAssertNil(manifest.logicalBytes(firstLevel: 3))
        XCTAssertNil(manifest.cookOpaque(rgba: [0]))
        XCTAssertNil(TextureDetailManifest(contentRevision: 0, width: 5, height: 3, encoding: .linear))
        XCTAssertNil(TextureDetailManifest(contentRevision: 1, width: .max, height: 3, encoding: .linear))
    }

    func testStaleDemandBudgetFailureAndRetirementKeepLastGoodTexture() throws {
        guard let device = MTLCreateSystemDefaultDevice(), device.hasUnifiedMemory else { throw XCTSkip("Unified Metal unavailable") }
        let manifest = try XCTUnwrap(TextureDetailManifest(contentRevision: 1, width: 4, height: 4, encoding: .linear))
        let cooked = try XCTUnwrap(manifest.cookOpaque(rgba: Array(repeating: 128, count: 64)))
        let coarseBytes = try estimatedBytes(manifest, first: 2, device: device)
        let middleBytes = try estimatedBytes(manifest, first: 1, device: device)
        let fineBytes = try estimatedBytes(manifest, first: 0, device: device)
        let total = 4 * max(coarseBytes, max(middleBytes, fineBytes)) + 512
        let budget = try ledger(total: total, retirement: total)
        var owner: TextureDetailResidency? = try TextureDetailResidency(device: device, budget: budget,
            manifest: manifest, baseFirstLevel: 2, orderedLevels: [cooked[2]],
            residentEstimatedBytes: coarseBytes, stagingEstimatedBytes: coarseBytes + 4, stableObservations: 2)
        let slot = try XCTUnwrap(owner)
        XCTAssertEqual(slot.residentFirstLevel, 2)
        XCTAssertNil(slot.observeDemand(firstLevel: 0, underPressure: false))
        let first = try XCTUnwrap(slot.observeDemand(firstLevel: 0, underPressure: false))
        XCTAssertNil(slot.observeDemand(firstLevel: 1, underPressure: false))
        let second = try XCTUnwrap(slot.observeDemand(firstLevel: 1, underPressure: false))
        XCTAssertThrowsError(try slot.publish(first, orderedLevels: cooked, residentEstimatedBytes: fineBytes,
                                                stagingEstimatedBytes: fineBytes + 84))
        XCTAssertEqual(slot.residentFirstLevel, 2)
        XCTAssertThrowsError(try slot.publish(second, orderedLevels: [cooked[1]], residentEstimatedBytes: middleBytes,
                                                stagingEstimatedBytes: middleBytes + 20))
        XCTAssertEqual(budget.snapshot.currentLogicalByteCount, 4)

        let queue = try XCTUnwrap(device.makeCommandQueue())
        var command: (any MTLCommandBuffer)? = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertEqual(slot.texture(for: command!)?.width, 1)
        try slot.publish(second, orderedLevels: Array(cooked[1...]), residentEstimatedBytes: middleBytes,
                         stagingEstimatedBytes: middleBytes + 20)
        XCTAssertEqual(slot.residentFirstLevel, 1)
        XCTAssertEqual(budget.snapshot.inFlightRetirement.logicalByteCount, 4)
        XCTAssertThrowsError(try slot.publish(second, orderedLevels: Array(cooked[1...]),
                                                residentEstimatedBytes: 20, stagingEstimatedBytes: 40))
        let fine = try XCTUnwrap(slot.request(firstLevel: 0))
        XCTAssertThrowsError(try slot.publish(fine, orderedLevels: cooked, residentEstimatedBytes: total,
                                                stagingEstimatedBytes: total + 84))
        XCTAssertEqual(slot.residentFirstLevel, 1)
        if fineBytes > 84 {
            XCTAssertThrowsError(try slot.publish(fine, orderedLevels: cooked,
                                                    residentEstimatedBytes: 84, stagingEstimatedBytes: 168)) {
                XCTAssertEqual($0 as? TextureDetailResidency.Rejection, .invalidEstimate)
            }
            XCTAssertEqual(slot.residentFirstLevel, 1)
        }
        slot.cancel(fine)
        let completed = expectation(description: "Retired texture command finished")
        command?.addCompletedHandler { _ in completed.fulfill() }
        command?.commit()
        command?.waitUntilCompleted()
        wait(for: [completed], timeout: 2)
        command = nil
        XCTAssertEqual(budget.snapshot.inFlightRetirement.logicalByteCount, 0)
        let retry = try XCTUnwrap(slot.request(firstLevel: 0))
        try slot.publish(retry, orderedLevels: cooked, residentEstimatedBytes: fineBytes, stagingEstimatedBytes: fineBytes + 84)
        XCTAssertEqual(slot.residentFirstLevel, 0)
        let pressure = try XCTUnwrap(slot.observeDemand(firstLevel: 2, underPressure: true))
        try slot.publish(pressure, orderedLevels: [cooked[2]], residentEstimatedBytes: coarseBytes, stagingEstimatedBytes: coarseBytes + 4)
        XCTAssertEqual(slot.residentFirstLevel, 2)
        owner = nil
        // The unwrapped slot still owns the current allocation.
        XCTAssertEqual(budget.snapshot.currentLogicalByteCount, 4)
    }

    func testGroupPublicationKeepsBothMapsUntilEveryCandidateIsReady() throws {
        guard let device = MTLCreateSystemDefaultDevice(), device.hasUnifiedMemory,
              let queue = device.makeCommandQueue() else { throw XCTSkip("Unified Metal unavailable") }
        let manifest = try XCTUnwrap(TextureDetailManifest(contentRevision: 4, width: 4, height: 4, encoding: .linear))
        let cooked = try XCTUnwrap(manifest.cookOpaque(rgba: Array(repeating: 127, count: 64)))
        let coarse = try estimatedBytes(manifest, first: 2, device: device)
        let fine = try estimatedBytes(manifest, first: 0, device: device)
        let total = 8 * max(coarse, fine) + 512
        let budget = try ledger(total: total, retirement: total)
        func slot() throws -> TextureDetailResidency {
            try TextureDetailResidency(device: device, budget: budget, manifest: manifest,
                baseFirstLevel: 2, orderedLevels: [cooked[2]], residentEstimatedBytes: coarse,
                stagingEstimatedBytes: coarse + 4)
        }
        let color = try slot(), normal = try slot()
        let c = try XCTUnwrap(color.request(firstLevel: 0)), n = try XCTUnwrap(normal.request(firstLevel: 0))
        func replacement(_ slot: TextureDetailResidency, _ request: TextureDetailResidency.Request,
                         levels: [Data]) -> TextureDetailResidency.Replacement {
            .init(slot: slot, request: request, orderedLevels: levels,
                  residentEstimatedBytes: fine, stagingEstimatedBytes: fine + 84)
        }
        let first = replacement(color, c, levels: cooked)
        XCTAssertThrowsError(try TextureDetailResidency.publishGroup([first, first]))
        XCTAssertThrowsError(try TextureDetailResidency.publishGroup([first, replacement(normal, n, levels: [])]))
        XCTAssertEqual([color.residentFirstLevel, normal.residentFirstLevel], [2,2])
        XCTAssertEqual(budget.snapshot.currentLogicalByteCount, 8)
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertEqual(TextureDetailResidency.textures(for: [color,normal], command: command)?.map { $0.width }, [1,1])
        try TextureDetailResidency.publishGroup([first, replacement(normal, n, levels: cooked)])
        XCTAssertEqual([color.residentFirstLevel, normal.residentFirstLevel], [0,0])
        XCTAssertEqual(budget.snapshot.inFlightRetirement.logicalByteCount, 8)
        let next = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertEqual(TextureDetailResidency.textures(for: [color,normal], command: next)?.map { $0.width }, [4,4])
        XCTAssertNil(TextureDetailResidency.textures(for: [color,color], command: next))
        let completed = expectation(description: "Both previous texture maps retired")
        command.addCompletedHandler { _ in completed.fulfill() }
        command.commit(); command.waitUntilCompleted()
        wait(for: [completed], timeout: 2)
        XCTAssertEqual(budget.snapshot.inFlightRetirement.logicalByteCount, 0)
    }

    func testRetirementCapacityRefusalDoesNotReplaceBinding() throws {
        guard let device = MTLCreateSystemDefaultDevice(), device.hasUnifiedMemory else { throw XCTSkip("Unified Metal unavailable") }
        let manifest = try XCTUnwrap(TextureDetailManifest(contentRevision: 2, width: 4, height: 4, encoding: .sRGB))
        let cooked = try XCTUnwrap(manifest.cookOpaque(rgba: Array(repeating: 127, count: 64)))
        let coarseBytes = try estimatedBytes(manifest, first: 2, device: device)
        let fineBytes = try estimatedBytes(manifest, first: 0, device: device)
        let budget = try ledger(total: 4 * max(coarseBytes, fineBytes) + 512, retirement: 0)
        do {
            let slot = try TextureDetailResidency(device: device, budget: budget, manifest: manifest,
                baseFirstLevel: 2, orderedLevels: [cooked[2]], residentEstimatedBytes: coarseBytes, stagingEstimatedBytes: coarseBytes + 4)
            let request = try XCTUnwrap(slot.request(firstLevel: 0))
            XCTAssertThrowsError(try slot.publish(request, orderedLevels: cooked,
                                                    residentEstimatedBytes: fineBytes, stagingEstimatedBytes: fineBytes + 84))
            XCTAssertEqual(slot.residentFirstLevel, 2)
            XCTAssertEqual(budget.snapshot.currentLogicalByteCount, 4)
        }
        XCTAssertEqual(budget.snapshot.currentLogicalByteCount, 0)
        let base = try estimatedBytes(manifest, first: 1, device: device)
        let floorBudget = try ledger(total: 4 * base + 512)
        let limited = try TextureDetailResidency(device: device, budget: floorBudget, manifest: manifest,
            baseFirstLevel: 1, orderedLevels: Array(cooked[1...]),
            residentEstimatedBytes: base, stagingEstimatedBytes: base + 20)
        XCTAssertEqual(limited.maximumFirstLevel, 1)
        XCTAssertNil(limited.request(firstLevel: 2))
        XCTAssertNil(limited.observeDemand(firstLevel: 2, underPressure: true))
        XCTAssertEqual(limited.residentFirstLevel, 1)
    }
}
