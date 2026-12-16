import AegisAssets
import XCTest

final class SurfaceRecipeTests: XCTestCase {
    private let source = """
    {"version":1,"base":[0.5,0.1,0.1,0.4],"deposit":[0.2,0.2,0.2,0.8],
     "coverage":0.65,"relief":0.002,"repeats":2,"wetRoughness":0.15}
    """

    func testBoundedAtomicReplacement() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a"), b = dir.appendingPathComponent("b")
        try Data(source.utf8).write(to: a)
        try Data(source.utf8).write(to: b)
        var set = try SurfaceRecipe.Palette(files: [a,b])
        let old = set.surfaces
        XCTAssertFalse(try set.reload(files: [a,b]))
        try Data(source.replacingOccurrences(of: "0.65", with: "0.25").utf8).write(to: a)
        try Data(repeating: 0, count: SurfaceRecipe.byteLimit+1).write(to: b)
        XCTAssertThrowsError(try set.reload(files: [a,b]))
        XCTAssertThrowsError(try set.reload(files: [a]))
        XCTAssertEqual(old, set.surfaces)
        XCTAssertEqual(set.revision,0)
        try Data(source.utf8).write(to: b)
        XCTAssertTrue(try set.reload(files: [a,b]))
        XCTAssertEqual(set.revision,1)
        XCTAssertEqual(set.surfaces[0].parameters.x,0.25)
        XCTAssertEqual(set.surfaces[1],old[1])
        XCTAssertThrowsError(try SurfaceRecipe.Palette(files: Array(repeating:a,count:33)))
        for field in ["0.65","0.002","0.15","0.8","0.5"] {
            let invalid = source.replacingOccurrences(of: field,with:"-1")
            XCTAssertThrowsError(try SurfaceRecipe(data: Data(invalid.utf8)))
        }
    }
}
