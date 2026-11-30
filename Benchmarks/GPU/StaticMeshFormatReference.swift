import AegisAssets
import AegisCore
import Foundation

func runStaticMeshFormatReference() throws {
    let side = 32
    let last = Float(side - 1)
    var vertices = [[Float]]()
    vertices.reserveCapacity(side * side)
    for y in 0..<side {
        for x in 0..<side {
            let u = Float(x) / last
            let v = Float(y) / last
            vertices.append([u, v, 0, 0, 0, 1, u, v])
        }
    }
    var indices = [Int]()
    indices.reserveCapacity((side - 1) * (side - 1) * 6)
    for y in 0..<(side - 1) {
        for x in 0..<(side - 1) {
            let a = y * side + x
            let b = a + 1
            let c = a + side
            let d = c + 1
            indices.append(contentsOf: [a, b, c, b, d, c])
        }
    }
    func pixels(seed: UInt8) -> [UInt8] {
        var result = [UInt8]()
        result.reserveCapacity(128 * 128 * 4)
        for y in 0..<128 {
            for x in 0..<128 {
                result.append(UInt8((x * 3 + Int(seed)) & 0xFF))
                result.append(UInt8((y * 5 + Int(seed)) & 0xFF))
                result.append(UInt8((x + y + Int(seed)) & 0xFF))
                result.append(255)
            }
        }
        return result
    }
    let baseColor = pixels(seed: 17)
    let materialData = pixels(seed: 73)
    let source: [String: Any] = [
        "version": 5,
        "vertices": vertices,
        "indices": indices,
        "materials": [[
            "id": 7,
            "linearColor": [0.8, 0.75, 0.7],
            "baseColor": ["width": 128, "height": 128,
                          "srgbRGBA": Data(baseColor).base64EncodedString()],
            "metallicRoughness": ["metallic": 0.35, "roughness": 0.42],
            "metallicRoughnessMap": ["width": 128, "height": 128,
                                     "linearRGBA": Data(materialData).base64EncodedString()],
        ]],
        "submeshes": [["indexStart": 0, "indexCount": indices.count, "material": 7]],
    ]
    let json = try JSONSerialization.data(withJSONObject: source, options: [.sortedKeys])
    let jsonMesh = try StaticMeshPack.decode(json)
    let binary = try StaticMeshBinaryPack.encode(jsonMesh)
    guard try StaticMeshPack.decode(binary) == jsonMesh else {
        throw BenchmarkError.meshFormatMismatch
    }

    let warmupCount = 8
    let sampleCount = 80
    var jsonTimes = [Double]()
    var binaryTimes = [Double]()
    var checksum: UInt64 = 0
    for iteration in 0..<(warmupCount + sampleCount) {
        let order = iteration.isMultiple(of: 2) ? [false, true] : [true, false]
        for isBinary in order {
            let input = isBinary ? binary : json
            let start = ProcessInfo.processInfo.systemUptime
            let mesh = try StaticMeshPack.decode(input)
            let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
            checksum &+= UInt64(mesh.vertices.count &+ mesh.indices.count &+ mesh.materials.count)
            if iteration >= warmupCount {
                if isBinary { binaryTimes.append(elapsed) }
                else { jsonTimes.append(elapsed) }
            }
        }
    }

    let highResolutionPixels = [UInt8](repeating: 112, count: 1_024 * 1_024 * 4)
    guard let highResolutionBaseColor = SceneMesh.BaseColor(width: 1_024, height: 1_024,
                                                            rgba: highResolutionPixels),
          let highResolutionMaterial = SceneMesh.Material(
            handle: .init(rawValue: 7), linearColor: [0.8, 0.75, 0.7],
            baseColor: highResolutionBaseColor,
            metallicRoughness: .init(metallic: 0.35, roughness: 0.42)),
          let highResolutionMesh = SceneMesh(vertices: jsonMesh.vertices, indices: jsonMesh.indices,
                                             materials: [highResolutionMaterial],
                                             submeshes: jsonMesh.submeshes) else {
        throw BenchmarkError.meshFormatMismatch
    }
    let highResolutionBinary = try StaticMeshBinaryPack.encode(highResolutionMesh)
    var highResolutionTimes = [Double]()
    for iteration in 0..<(warmupCount + sampleCount) {
        let start = ProcessInfo.processInfo.systemUptime
        let mesh = try StaticMeshPack.decode(highResolutionBinary)
        let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
        checksum &+= UInt64(mesh.materials[0].baseColor?.rgba.count ?? 0)
        if iteration >= warmupCount { highResolutionTimes.append(elapsed) }
    }
    func percentile(_ samples: [Double], _ percentile: Int) -> Double {
        let sorted = samples.sorted()
        let rank = max(0, Int(ceil(Double(sorted.count) * Double(percentile) / 100)) - 1)
        return sorted[rank]
    }
    print("Static mesh format decode on CPU; synthetic V5 mesh: \(vertices.count) vertices, " +
          "\(indices.count / 3) triangles, one 128x128 base-color and one 128x128 linear map.")
    print("Matched content bytes: JSON \(json.count), binary \(binary.count).")
    print(String(format: "80 serial decodes after 8 warmups; JSON p50/p95 %.3f/%.3f ms, " +
                 "binary p50/p95 %.3f/%.3f ms; checksum %llu.",
                 percentile(jsonTimes, 50), percentile(jsonTimes, 95),
                 percentile(binaryTimes, 50), percentile(binaryTimes, 95), checksum))
    print(String(format: "Binary V2 1024x1024 RGBA8 base-color pack: %d bytes; decode p50/p95 %.3f/%.3f ms.",
                 highResolutionBinary.count,
                 percentile(highResolutionTimes, 50), percentile(highResolutionTimes, 95)))
}
