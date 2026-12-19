import Foundation
import XCTest
@testable import AegisPlatform

final class NativeFrameFailureReceiptTests: XCTestCase {
    private struct PrivateFailure: Error, CustomStringConvertible {
        var description: String { "private-consumer-mesh-identifier-and-path" }
    }

    func testFrameOperationReceiptDiscardsDynamicErrorAndStaysBounded() throws {
        let receipt = NativeFrameFailureReceipt.redactingFrameOperationError(PrivateFailure())
        XCTAssertEqual(receipt.schemaVersion, 1)
        XCTAssertEqual(receipt.kind, .frameOperationFailed)

        let data = try JSONEncoder().encode(receipt)
        XCTAssertLessThan(data.count, 128)
        let encoded = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(encoded.contains("private-consumer-mesh-identifier-and-path"))
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(decoded.keys), Set(["schemaVersion", "kind"]))
        XCTAssertEqual(decoded["schemaVersion"] as? Int, 1)
        XCTAssertEqual(decoded["kind"] as? String, "frameOperationFailed")
    }

    func testTerminalGPUAndTargetAllocationFailuresUseFixedKinds() throws {
        for (kind, expected) in [
            (NativeFrameFailureReceipt.Kind.gpuCommandCompletionFailed, "gpuCommandCompletionFailed"),
            (.renderTargetAllocationFailed, "renderTargetAllocationFailed")
        ] {
            let receipt = NativeFrameFailureReceipt(kind: kind)
            let data = try JSONEncoder().encode(receipt)
            let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(decoded["kind"] as? String, expected)
            XCTAssertLessThan(data.count, 128)
        }
    }
}
