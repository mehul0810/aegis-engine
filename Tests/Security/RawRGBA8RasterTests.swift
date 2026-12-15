import AegisAssets
import Darwin
import Foundation
import XCTest

final class RawRGBA8RasterTests: XCTestCase {
    func testSeparateMipBudgetAndRecovery() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("level.rgba")
        for edge in [Int.min, 0, 3, 4097, Int.max] {
            XCTAssertNil(MipmappedRGBA8Source(edge: edge, maximumMipBytes: .max))
        }
        XCTAssertNil(MipmappedRGBA8Source(edge: 4096, maximumMipBytes: 89_478_483))
        XCTAssertEqual(MipmappedRGBA8Source(edge: 4096, maximumMipBytes: .max)?.mipBytes, 89_478_484)
        XCTAssertEqual(RawRGBA8Raster.maximumDimension, 1024)
        let source = try XCTUnwrap(MipmappedRGBA8Source(edge: 2, maximumMipBytes: 20))
        for count in [15, 17] {
            try Data(repeating: 1, count: count).write(to: url)
            XCTAssertThrowsError(try source.readBase(from: url))
        }
        let valid = Data(repeating: 42, count: 16)
        try valid.write(to: url)
        XCTAssertEqual(try source.readBase(from: url), valid)
    }

    func testReadsArbitraryChannelsAndIndependentDimensions() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("map.rgba")
        let bytes = Data([0, 31, 127, 255, 42, 120, 240, 2, 255, 3, 4, 5])
        try bytes.write(to: url)
        XCTAssertEqual(try RawRGBA8Raster.read(from: url, width: 3, height: 1), bytes)
        XCTAssertEqual(try RawRGBA8Raster.read(from: url, width: 1, height: 3), bytes)
        let maximum = RawRGBA8Raster.maximumDimension
        let rows = Data(repeating: 0x7f, count: maximum * maximum * 4)
        try rows.write(to: url)
        XCTAssertEqual(try RawRGBA8Raster.read(from: url, width: maximum, height: maximum), rows)
    }

    func testRejectsUnboundedDimensionsAndWrongLength() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("map.rgba")
        try Data([1, 2, 3, 4]).write(to: url)
        for (width, height) in [(0, 1), (1, 0), (-1, 1), (1, -1),
                                (RawRGBA8Raster.maximumDimension + 1, 1),
                                (1, RawRGBA8Raster.maximumDimension + 1), (Int.max, Int.max)] {
            XCTAssertThrowsError(try RawRGBA8Raster.read(from: url, width: width, height: height)) {
                XCTAssertEqual($0 as? RawRGBA8Raster.Rejection, .invalidDimensions)
            }
        }
        for size in [0, 3, 5] {
            try Data(repeating: 0, count: size).write(to: url)
            XCTAssertThrowsError(try RawRGBA8Raster.read(from: url, width: 1, height: 1)) {
                XCTAssertEqual($0 as? RawRGBA8Raster.Rejection, .invalidLength)
            }
        }
    }

    func testRejectsSymlinkFIFOAndNonFileURL() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("map.rgba")
        let link = directory.appendingPathComponent("link.rgba")
        let fifo = directory.appendingPathComponent("pipe.rgba")
        try Data([1, 2, 3, 4]).write(to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertEqual(fifo.path.withCString { Darwin.mkfifo($0, mode_t(S_IRUSR | S_IWUSR)) }, 0)
        for url in [link, fifo, directory, directory.appendingPathComponent("missing"), URL(string: "https://example.com")!] {
            XCTAssertThrowsError(try RawRGBA8Raster.read(from: url, width: 1, height: 1)) {
                XCTAssertEqual($0 as? RawRGBA8Raster.Rejection, .invalidFile)
            }
        }
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }
}
