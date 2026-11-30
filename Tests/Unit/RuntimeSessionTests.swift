import AegisCore
import XCTest

final class RuntimeSessionTests: XCTestCase {
    private final class Resource {}
    private enum FixtureError: Error { case startup }

    func testFailedStartupReturnsToIdleAndAllowsRetry() throws {
        let session = RuntimeSession<Resource>()
        var startupVisited = false
        XCTAssertThrowsError(try session.start {
            startupVisited = true
            XCTAssertEqual(session.phase, .starting)
            XCTAssertNil(session.resource)
            XCTAssertThrowsError(try session.start { Resource() }) {
                XCTAssertEqual($0 as? RuntimeSession<Resource>.StartError, .busy(.starting))
            }
            session.stop { _ in XCTFail("No resource was started") }
            throw FixtureError.startup
        }) {
            XCTAssertEqual($0 as? FixtureError, .startup)
        }
        XCTAssertTrue(startupVisited)
        XCTAssertEqual(session.phase, .idle)
        let resource = try session.start { Resource() }
        XCTAssertTrue(session.resource === resource)
        XCTAssertThrowsError(try session.start {
            XCTFail("Duplicate start called the factory")
            return Resource()
        }) {
            XCTAssertEqual($0 as? RuntimeSession<Resource>.StartError, .busy(.running))
        }
    }

    func testRepeatedStartupAndTeardownReleaseOwnedResourceOnce() throws {
        let session = RuntimeSession<Resource>()
        var teardownCount = 0
        for _ in 0..<8 {
            weak var retained: Resource?
            retained = try session.start { Resource() }
            XCTAssertNotNil(retained)
            session.stop { resource in
                teardownCount += 1
                XCTAssertTrue(resource === retained)
                XCTAssertEqual(session.phase, .stopping)
                XCTAssertNil(session.resource)
                do {
                    try session.start { Resource() }
                    XCTFail("Start succeeded during teardown")
                } catch {
                    XCTAssertEqual(error as? RuntimeSession<Resource>.StartError, .busy(.stopping))
                }
                session.stop { _ in XCTFail("Reentrant teardown") }
            }
            XCTAssertNil(retained)
            XCTAssertEqual(session.phase, .idle)
            session.stop { _ in XCTFail("Repeated teardown") }
        }
        XCTAssertEqual(teardownCount, 8)
    }
}
