import AegisCore
import simd

private enum NormalMinificationError: Error {
    case invalidFixture
    case mismatchedControl
}

func reportNormalMinification(
    vertices: [SceneMesh.Vertex], normal: SIMD3<Float>,
    capture: (SceneMesh, (x: Int, y: Int)) throws -> [Float]
) throws {
    let side = 256
    let tangent = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), normal))
    let surface = vertices.map {
        SceneMesh.Vertex(
            position: $0.position, normal: normal, uv: $0.uv, tangent: SIMD4(tangent, 1))
    }
    func mesh(_ map: SceneMesh.LinearTexture, roughness: Float) throws -> SceneMesh {
        guard let factors = SceneMesh.MetallicRoughness(metallic: 1, roughness: roughness),
            let result = SceneMesh(
                vertices: surface, indices: [0, 1, 2, 0, 2, 3],
                linearColor: [0.55, 0.25, 0.10],
                metallicRoughness: factors, normalMap: map)
        else { throw NormalMinificationError.invalidFixture }
        return result
    }
    func texel(_ rgba: [UInt8]) throws -> SceneMesh.LinearTexture {
        guard let texture = SceneMesh.LinearTexture(width: 1, height: 1, rgba: rgba)
        else { throw NormalMinificationError.invalidFixture }
        return texture
    }
    func checker(_ a: [UInt8], _ b: [UInt8]) throws -> SceneMesh.LinearTexture {
        var pixels = [UInt8]()
        pixels.reserveCapacity(side * side * 4)
        for y in 0..<side {
            for x in 0..<side {
                pixels += ((x / 2 + y / 2) % 2 == 0) ? a : b
            }
        }
        guard let texture = SceneMesh.LinearTexture(width: side, height: side, rgba: pixels)
        else { throw NormalMinificationError.invalidFixture }
        return texture
    }
    func distance(_ a: [Float], _ b: [Float]) -> Float {
        zip(a, b).map { abs($0 - $1) }.max() ?? 0
    }

    let flat: [UInt8] = [128, 128, 255, 255]
    let flatMip = try mesh(checker(flat, flat), roughness: 0.2)
    let flatSingle = try mesh(texel(flat), roughness: 0.2)
    let center = (x: 8, y: 8)
    guard try capture(flatMip, center) == capture(flatSingle, center)
    else { throw NormalMinificationError.mismatchedControl }

    let pairs: [(String, [UInt8], [UInt8])] = [
        ("tangent", [176, 128, 230, 255], [80, 128, 230, 255]),
        ("bitangent", [128, 188, 239, 255], [128, 68, 239, 255]),
    ]
    let probes = [(x: 6, y: 7), center, (x: 10, y: 9)]
    print("Flat 256×256 mips match a one-texel normal exactly.")
    print(
        "Linear HDR measurements at 16×16. Reference averages two separately shaded surface normals at each pixel."
    )
    for (label, a, b) in pairs {
        let checkerMap = try checker(a, b)
        let mean = zip(a, b).map { UInt8((UInt16($0) + UInt16($1)) / 2) }
        let meanMap = try texel(mean)
        let mapA = try texel(a)
        let mapB = try texel(b)
        for roughness: Float in [0.2, 0.75] {
            let mip = try mesh(checkerMap, roughness: roughness)
            let averageDirection = try mesh(meanMap, roughness: roughness)
            let halfA = try mesh(mapA, roughness: roughness)
            let halfB = try mesh(mapB, roughness: roughness)
            for probe in probes {
                let actual = try capture(mip, probe)
                let collapsed = try capture(averageDirection, probe)
                let litA = try capture(halfA, probe)
                let litB = try capture(halfB, probe)
                let areaAverage = zip(litA, litB).map { ($0 + $1) * 0.5 }
                let errorToMean = distance(actual, collapsed)
                let errorToArea = distance(actual, areaAverage)
                guard actual.allSatisfy(\.isFinite), areaAverage.allSatisfy(\.isFinite),
                    errorToMean <= max(0.001, (collapsed.max() ?? 0) * 0.002)
                else { throw NormalMinificationError.mismatchedControl }
                print(
                    "\(label) roughness \(roughness), pixel \(probe.x),\(probe.y) "
                        + "mip \(actual), area average \(areaAverage), max component error \(errorToArea)"
                )
            }
        }
    }
}
