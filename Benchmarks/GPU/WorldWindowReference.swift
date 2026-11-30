import AegisCore
import Foundation

private struct WorldWindowReport: Encodable {
    let authoredMeters: Int
    let sectorsVisited: Int
    let sectorLoads: Int
    let peakResidentSectors: Int
    let peakLogicalBytes: Int
}

private enum WorldWindowReferenceError: Error {
    case invalidFixture, discontinuousRoute(sector: Int), unexpectedPeakResidency
}

func runWorldWindowReference() throws {
    typealias Window = WorldSectorWindow<Int, Data>
    let sectorMeters = 100
    let sectorBytes = 128
    func runRoute(sectors: Int) throws -> WorldWindowReport {
        guard var window = Window(maximumSectors: 3, maximumSectorBytes: sectorBytes,
                                  maximumResidentBytes: 3 * sectorBytes) else { throw WorldWindowReferenceError.invalidFixture }
        var peakCount = 0
        var peakBytes = 0
        var loads = 0
        func origin(at index: Int) throws -> WorldPosition {
            guard let point = WorldPosition(meters: [1e12 + Double(index * sectorMeters), 0, 0]) else {
                throw WorldWindowReferenceError.invalidFixture
            }
            return point
        }
        var previousOrigin = try origin(at: 0)
        for current in 0..<sectors {
            let frameOrigin = try origin(at: current)
            let near = max(0, current - 1)
            let far = min(sectors - 1, current + 1)
            let requests = try (near...far).map {
                try Window.Request(id: $0, origin: origin(at: $0), residentBytes: sectorBytes)
            }
            try window.reconcile(requests) { request in
                loads += 1
                return Data(repeating: UInt8(truncatingIfNeeded: request.id), count: sectorBytes)
            }
            guard let player = frameOrigin.offset(by: [0.25, 0, 0]),
                  player.relative(to: frameOrigin, maximumAxisOffsetMeters: 101)?.x == 0.25,
                  window.payload(for: current)?.first == UInt8(truncatingIfNeeded: current),
                  window.residentCount == requests.count,
                  current == 0 || player.relative(to: previousOrigin, maximumAxisOffsetMeters: 101)?.x == 100.25
            else { throw WorldWindowReferenceError.discontinuousRoute(sector: current) }
            previousOrigin = frameOrigin
            peakCount = max(peakCount, window.residentCount)
            peakBytes = max(peakBytes, window.residentBytes)
        }
        guard loads == sectors, peakCount == 3, peakBytes == 3 * sectorBytes else {
            throw WorldWindowReferenceError.unexpectedPeakResidency
        }
        return WorldWindowReport(authoredMeters: sectors * sectorMeters, sectorsVisited: sectors, sectorLoads: loads,
                                 peakResidentSectors: peakCount, peakLogicalBytes: peakBytes)
    }

    let reports = try [runRoute(sectors: 5), runRoute(sectors: 5_000)]
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    print(String(decoding: try encoder.encode(reports), as: UTF8.self))
}
