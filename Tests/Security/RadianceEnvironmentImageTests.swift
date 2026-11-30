import AegisAssets
import Foundation
import XCTest

final class RadianceEnvironmentImageTests: XCTestCase {
    private func file(metadata: String = "", resolution: String = "-Y 4 +X 8",
                      newline: String = "\n") -> Data {
        let lines = ["#?RADIANCE", "FORMAT=32-bit_rle_rgbe", metadata, "", resolution]
            .filter { !$0.isEmpty }
        var header = lines.dropLast().joined(separator: newline) + newline + newline
        header += resolution + newline
        var bytes = Data(header.utf8)
        for _ in 0..<3 {
            bytes.append(contentsOf: [2, 2, 0, 8, 8, 128, 133, 138, 143, 148, 153, 158, 163,
                                      136, 64, 136, 32, 136, 129])
        }
        bytes.append(contentsOf: [2, 2, 0, 8, 136, 0, 136, 0, 136, 0, 136, 0])
        return bytes
    }

    func testRunLiteralAndBlackDecodeToExpectedLinearChannels() throws {
        let image = try RadianceEnvironmentImage.decodeLinearSRGB(file(metadata: "EXPOSURE=1", newline: "\r\n"))
        XCTAssertEqual(image.width, 8)
        XCTAssertEqual(image.height, 4)
        XCTAssertEqual(image.linearRGB.count, 32)
        let scale: Float = 1.0 / 128
        let expected = SIMD3<Float>(128.5, 64.5, 32.5) * scale
        XCTAssertEqual(image.linearRGB[0], expected)
        XCTAssertEqual(image.linearRGB[7].x, Float(163.5) * scale)
        XCTAssertEqual(image.linearRGB[24], .zero)
    }

    func testRejectsMalformedRowsHeaderMetadataAndUnbudgetedDimensions() throws {
        let valid = file()
        XCTAssertThrowsError(try RadianceEnvironmentImage.decodeLinearSRGB(valid.dropLast()))
        XCTAssertThrowsError(try RadianceEnvironmentImage.decodeLinearSRGB(valid + Data([1])))
        for metadata in ["EXPOSURE=2", "GAMMA=2.2", "COLORCORR=1 extra 1 1",
                         "PRIMARIES=.64 .33 .29 .60 .15 .06 .3333 .3333"] {
            XCTAssertThrowsError(try RadianceEnvironmentImage.decodeLinearSRGB(file(metadata: metadata))) {
                XCTAssertEqual($0 as? RadianceEnvironmentImage.Rejection, .unsupportedHeader)
            }
        }
        for resolution in ["+Y 4 +X 8", "-Y 4 +X 9", "-Y 257 +X 514"] {
            XCTAssertThrowsError(try RadianceEnvironmentImage.decodeLinearSRGB(file(resolution: resolution))) {
                XCTAssertEqual($0 as? RadianceEnvironmentImage.Rejection, .invalidDimensions)
            }
        }
        let rowStart = Data("#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 4 +X 8\n".utf8).count
        for invalid: UInt8 in [0, 9, 137] {
            var malformed = valid
            malformed[rowStart + 4] = invalid
            XCTAssertThrowsError(try RadianceEnvironmentImage.decodeLinearSRGB(malformed)) {
                XCTAssertEqual($0 as? RadianceEnvironmentImage.Rejection, .malformed)
            }
        }
        var wrongRowWidth = valid
        wrongRowWidth[rowStart + 3] = 7
        XCTAssertThrowsError(try RadianceEnvironmentImage.decodeLinearSRGB(wrongRowWidth)) {
            XCTAssertEqual($0 as? RadianceEnvironmentImage.Rejection, .unsupportedScanline)
        }
    }
}
