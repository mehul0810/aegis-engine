import AegisCore
import AegisMetal
import Foundation
import Metal
import simd

private enum DistributionReferenceError: Error, CustomStringConvertible {
    case failed(String)
    var description: String {
        switch self {
        case .failed(let reason): "Normal distribution reference: \(reason)"
        }
    }
}

private final class DistributionCapture {
    let renderer: StreetRenderer
    let pass: MTLRenderPassDescriptor
    let color: any MTLTexture
    let readback: (any MTLBuffer)?
    let width: Int
    let height: Int

    init(
        device: any MTLDevice, layout: StreetLayout, mesh: SceneMesh,
        width: Int, height: Int, enabled: Bool, capture: Bool
    ) throws {
        guard
            (width == 16 && height == 16) || (width == 1280 && height == 720)
                || (width == 3840 && height == 2160), !capture || width == 16
        else { throw DistributionReferenceError.failed("invalid dimensions") }
        self.width = width
        self.height = height
        let colorBytes = width * height * 8
        let bytes = UInt64(width * height * 12 + (capture ? colorBytes : 0))
        guard bytes <= 128 * 1024 * 1024, !capture || UInt64(colorBytes) <= device.maxBufferLength,
            device.recommendedMaxWorkingSetSize == 0
                || bytes <= device.recommendedMaxWorkingSetSize / 4
        else { throw DistributionReferenceError.failed("resource budget") }
        renderer = try StreetRenderer(
            device: device, color: .rgba16Float, layout: layout,
            decoration: mesh, normalDistributionFiltering: enabled)
        func target(_ format: MTLPixelFormat) throws -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: format, width: width, height: height, mipmapped: false)
            descriptor.storageMode = .private
            descriptor.usage = .renderTarget
            guard let texture = device.makeTexture(descriptor: descriptor)
            else { throw DistributionReferenceError.failed("target allocation") }
            return texture
        }
        let color = try target(.rgba16Float)
        self.color = color
        pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = StreetRenderer.sky
        pass.depthAttachment.texture = try target(.depth32Float)
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
        if capture {
            guard let buffer = device.makeBuffer(length: colorBytes, options: .storageModeShared)
            else { throw DistributionReferenceError.failed("readback allocation") }
            readback = buffer
        } else {
            readback = nil
        }
    }

    struct Frame {
        let data: Data
        let gpu: Double
        let cpu: Double

        func linearRGB() -> [SIMD3<Double>] {
            data.withUnsafeBytes { raw in
                let half = raw.bindMemory(to: UInt16.self)
                return stride(from: 0, to: half.count, by: 4).map { i in
                    SIMD3(
                        Double(Float16(bitPattern: half[i])),
                        Double(Float16(bitPattern: half[i + 1])),
                        Double(Float16(bitPattern: half[i + 2])))
                }
            }
        }
    }

    func draw(_ scene: SceneSnapshot) throws -> Frame {
        let start = ProcessInfo.processInfo.systemUptime
        guard let command = renderer.queue.makeCommandBuffer(),
            renderer.encode(
                scene: scene, aspect: Float(width) / Float(height), pass: pass, command: command)
        else { throw DistributionReferenceError.failed("render encode") }
        let encodeMS = (ProcessInfo.processInfo.systemUptime - start) * 1000
        if let readback {
            guard let blit = command.makeBlitCommandEncoder()
            else { throw DistributionReferenceError.failed("readback encode") }
            blit.copy(
                from: color, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                sourceSize: .init(width: width, height: height, depth: 1), to: readback,
                destinationOffset: 0, destinationBytesPerRow: width * 8,
                destinationBytesPerImage: width * height * 8)
            blit.endEncoding()
        }
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else {
            throw DistributionReferenceError.failed("GPU completion")
        }
        return Frame(
            data: readback.map { Data(bytes: $0.contents(), count: width * height * 8) } ?? Data(),
            gpu: (command.gpuEndTime - command.gpuStartTime) * 1000, cpu: encodeMS)
    }
}

private struct DistributionPattern {
    let name: String
    let normals: [[UInt8]]
    let pattern: [Int]  // Four equal-area regions repeated at the base level.

    func texture(size: Int = 256) throws -> SceneMesh.LinearTexture {
        var bytes = [UInt8]()
        bytes.reserveCapacity(size * size * 4)
        let square = size == 2 ? 1 : 2
        for y in 0..<size {
            for x in 0..<size {
                let quadrant = (y / square % 2) * 2 + x / square % 2
                bytes += normals[pattern[quadrant]]
            }
        }
        guard let image = SceneMesh.LinearTexture(width: size, height: size, rgba: bytes)
        else { throw DistributionReferenceError.failed("texture fixture") }
        return image
    }

    func proportion(_ index: Int) -> Double {
        Double(pattern.filter { $0 == index }.count) * 0.25
    }
}

private let patterns = [
    DistributionPattern(name: "flat", normals: [[128, 128, 255, 255]], pattern: [0, 0, 0, 0]),
    DistributionPattern(
        name: "tangent", normals: [[176, 128, 230, 255], [80, 128, 230, 255]],
        pattern: [0, 1, 1, 0]),
    DistributionPattern(
        name: "bitangent", normals: [[128, 188, 239, 255], [128, 68, 239, 255]],
        pattern: [0, 1, 1, 0]),
    DistributionPattern(
        name: "asymmetric",
        normals: [
            [162, 115, 248, 255], [94, 161, 218, 255],
            [138, 92, 248, 255],
        ], pattern: [0, 0, 1, 2]),
]
private let stressPattern = DistributionPattern(
    name: "four directions",
    normals: [
        [142, 155, 252, 255], [114, 142, 246, 255], [156, 100, 235, 255], [82, 143, 228, 255],
    ], pattern: [0, 1, 2, 3])

private func distributionMesh(
    texture: SceneMesh.LinearTexture, roughness: Float,
    constantUV: Bool = false
) throws -> SceneMesh {
    let eye = SIMD3<Float>(0, 2.75, 11.7)
    let forward = simd_normalize(SIMD3<Float>(0, 1.53, 1) - eye)
    let right = simd_normalize(simd_cross(forward, [0, 1, 0]))
    let up = simd_cross(right, forward)
    let offset = tan(Float.pi / 6) / 256
    let ray = simd_normalize(forward + right * offset - up * offset)
    let point = eye + ray * ((9 - eye.z) / ray.z)
    let sun = simd_normalize(SIMD3<Float>(-0.64, 0.74, 0.33))
    let normal = simd_normalize(sun + simd_normalize(eye - point))
    let tangent = SIMD4(simd_normalize(simd_cross([0, 1, 0], normal)), 1)
    let positions: [SIMD3<Float>] = [[-3, 0, 9], [3, 0, 9], [3, 4.5, 9], [-3, 4.5, 9]]
    let uvs: [SIMD2<Float>] = [[0, 0], [1, 0], [1, 1], [0, 1]]
    let vertices = zip(positions, uvs).map { position, uv in
        SceneMesh.Vertex(
            position: position, normal: normal, uv: constantUV ? [0.5, 0.5] : uv, tangent: tangent)
    }
    guard let material = SceneMesh.MetallicRoughness(metallic: 1, roughness: roughness),
        let mesh = SceneMesh(
            vertices: vertices, indices: [0, 1, 2, 0, 2, 3], linearColor: [0.55, 0.25, 0.10],
            metallicRoughness: material, normalMap: texture)
    else { throw DistributionReferenceError.failed("mesh fixture") }
    return mesh
}

private struct DistributionErrors {
    var maximum = 0.0
    var squared = 0.0
    var overTolerance = 0
    var count = 0

    mutating func append(actual: SIMD3<Double>, expected: SIMD3<Double>) throws {
        for channel in 0..<3 {
            let error = abs(actual[channel] - expected[channel])
            guard error.isFinite else { throw DistributionReferenceError.failed("nonfinite color") }
            maximum = max(maximum, error)
            squared += error * error
            if error > max(0.001, abs(expected[channel]) * 0.025) { overTolerance += 1 }
            count += 1
        }
    }

    var rms: Double { count > 0 ? sqrt(squared / Double(count)) : 0 }
}

private struct DistributionComparison: Encodable {
    let pattern: String
    let roughness: Float
    let baselineSpatialRMS: Double
    let filteredSpatialRMS: Double
    let baselineSpatialPeak: Double
    let filteredSpatialPeak: Double
    let baselineTemporalRMS: Double
    let filteredTemporalRMS: Double
    let filteredOutsideTolerance: Int
    let comparedComponents: Int
    let byteIdenticalFrames: Int
}

private let evaluationRoughness: [Float] = [0.2, 0.75]
private let movementSteps = 25

private func sequenceURL(
    _ directory: URL, _ pattern: DistributionPattern, _ index: Int, _ path: String
) -> URL {
    directory.appendingPathComponent("\(pattern.name)-roughness-\(index)-\(path).rgba16f")
}

private func compareDistribution(
    device: any MTLDevice, layout: StreetLayout, initial: SceneSnapshot,
    pattern: DistributionPattern, roughnessIndex: Int, evidenceDirectory: URL?
) throws -> DistributionComparison {
    let roughness = evaluationRoughness[roughnessIndex]
    let mesh = try distributionMesh(texture: pattern.texture(), roughness: roughness)
    let baseline = try DistributionCapture(
        device: device, layout: layout, mesh: mesh, width: 16, height: 16,
        enabled: false, capture: true)
    let filtered = try DistributionCapture(
        device: device, layout: layout, mesh: mesh, width: 16, height: 16,
        enabled: true, capture: true)
    let controls = try pattern.normals.map { rgba in
        guard let texture = SceneMesh.LinearTexture(width: 1, height: 1, rgba: rgba)
        else { throw DistributionReferenceError.failed("control texel") }
        let control = try distributionMesh(texture: texture, roughness: roughness)
        return try DistributionCapture(
            device: device, layout: layout, mesh: control, width: 16, height: 16,
            enabled: false, capture: true)
    }
    var baselineSpatial = DistributionErrors()
    var filteredSpatial = DistributionErrors()
    var baselineTemporal = DistributionErrors()
    var filteredTemporal = DistributionErrors()
    var previousBaseline = [SIMD3<Double>]()
    var previousFiltered = [SIMD3<Double>]()
    var previousOracle = [SIMD3<Double>]()
    var baselineData = Data()
    var filteredData = Data()
    var byteIdentical = 0
    for step in 0..<movementSteps {
        var scene = initial
        let offset = Float(step) - Float(movementSteps - 1) / 2
        scene.player.position.x = offset * 0.05
        scene.player.heading = offset * 0.015
        let a = try baseline.draw(scene)
        let b = try filtered.draw(scene)
        if a.data == b.data { byteIdentical += 1 }
        if evidenceDirectory != nil {
            baselineData.append(a.data)
            filteredData.append(b.data)
        }
        let pixelsA = a.linearRGB()
        let pixelsB = b.linearRGB()
        var oracle = [SIMD3<Double>](repeating: .zero, count: 16 * 16)
        for (index, control) in controls.enumerated() {
            let pixels = try control.draw(scene).linearRGB()
            let weight = pattern.proportion(index)
            for pixel in oracle.indices { oracle[pixel] += pixels[pixel] * weight }
        }
        for i in oracle.indices {
            try baselineSpatial.append(actual: pixelsA[i], expected: oracle[i])
            try filteredSpatial.append(actual: pixelsB[i], expected: oracle[i])
            if step > 0 {
                let delta = oracle[i] - previousOracle[i]
                try baselineTemporal.append(
                    actual: pixelsA[i] - previousBaseline[i], expected: delta)
                try filteredTemporal.append(
                    actual: pixelsB[i] - previousFiltered[i], expected: delta)
            }
        }
        previousBaseline = pixelsA
        previousFiltered = pixelsB
        previousOracle = oracle
    }
    if let directory = evidenceDirectory {
        try baselineData.write(
            to: sequenceURL(directory, pattern, roughnessIndex, "baseline"),
            options: .withoutOverwriting)
        try filteredData.write(
            to: sequenceURL(directory, pattern, roughnessIndex, "distribution"),
            options: .withoutOverwriting)
    }
    return DistributionComparison(
        pattern: pattern.name, roughness: roughness, baselineSpatialRMS: baselineSpatial.rms,
        filteredSpatialRMS: filteredSpatial.rms, baselineSpatialPeak: baselineSpatial.maximum,
        filteredSpatialPeak: filteredSpatial.maximum, baselineTemporalRMS: baselineTemporal.rms,
        filteredTemporalRMS: filteredTemporal.rms,
        filteredOutsideTolerance: filteredSpatial.overTolerance,
        comparedComponents: filteredSpatial.count, byteIdenticalFrames: byteIdentical)
}

private func distributionTiming(
    device: any MTLDevice, layout: StreetLayout, scene: SceneSnapshot, width: Int, height: Int
) throws -> [String: [Double]] {
    // A constant UV in the middle of four normals stresses the four-direction
    // fragment path equally at both resolutions.
    let mesh = try distributionMesh(
        texture: stressPattern.texture(size: 2), roughness: 0.2, constantUV: true)
    let baseline = try DistributionCapture(
        device: device, layout: layout, mesh: mesh, width: width, height: height,
        enabled: false, capture: false)
    let filtered = try DistributionCapture(
        device: device, layout: layout, mesh: mesh, width: width, height: height,
        enabled: true, capture: false)
    var base = [DistributionCapture.Frame]()
    var trial = [DistributionCapture.Frame]()
    for index in 0..<40 {
        for enabled in index.isMultiple(of: 2) ? [false, true] : [true, false] {
            let frame = try (enabled ? filtered : baseline).draw(scene)
            if index >= 8 {
                if enabled { trial.append(frame) } else { base.append(frame) }
            }
        }
    }
    func summarize(_ values: [Double]) throws -> [Double] {
        guard let stats = FrameStatistics(milliseconds: values) else {
            throw DistributionReferenceError.failed("no timings")
        }
        return [
            stats.medianMilliseconds, stats.p95Milliseconds, stats.p99Milliseconds,
            stats.maxMilliseconds,
        ]
    }
    return [
        "baselineGPU": try summarize(base.map(\.gpu)),
        "filteredGPU": try summarize(trial.map(\.gpu)),
        "baselineCPUEncode": try summarize(base.map(\.cpu)),
        "filteredCPUEncode": try summarize(trial.map(\.cpu)),
    ]
}

func runNormalDistributionReport(evidenceDirectory: URL? = nil) throws {
    let manifestName = "normal-distribution.json"
    if let directory = evidenceDirectory {
        var isDirectory: ObjCBool = false
        let outputs =
            patterns.flatMap { pattern in
                evaluationRoughness.indices.flatMap { index in
                    ["baseline", "distribution"].map { sequenceURL(directory, pattern, index, $0) }
                }
            } + [directory.appendingPathComponent(manifestName)]
        guard directory.path.utf8.count <= 4096,
            FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
            isDirectory.boolValue,
            outputs.allSatisfy({ !FileManager.default.fileExists(atPath: $0.path) })
        else {
            throw DistributionReferenceError.failed(
                "evidence directory must exist and have no output name collisions")
        }
    }
    guard let device = MTLCreateSystemDefaultDevice() else {
        throw DistributionReferenceError.failed("Metal unavailable")
    }
    let layout = StreetLayout(
        footprint: Bounds([-25, -44], [25, 16]), buildings: [],
        playerStart: [0, 7], carStart: [1, 2], goal: [1, -32])
    let scene = StreetSimulation(layout: layout).snapshot
    var measurements = [DistributionComparison]()
    for pattern in patterns {
        for (index, _) in evaluationRoughness.enumerated() {
            let data = try compareDistribution(
                device: device, layout: layout, initial: scene, pattern: pattern,
                roughnessIndex: index, evidenceDirectory: evidenceDirectory)
            measurements.append(data)
            print(
                "\(data.pattern) roughness \(data.roughness). Spatial RMS \(data.baselineSpatialRMS) → \(data.filteredSpatialRMS), "
                    + "peak \(data.baselineSpatialPeak) → \(data.filteredSpatialPeak), temporal residual RMS "
                    + "\(data.baselineTemporalRMS) → \(data.filteredTemporalRMS), "
                    + "filtered components over tolerance \(data.filteredOutsideTolerance)/\(data.comparedComponents), "
                    + "identical frames \(data.byteIdenticalFrames)/\(movementSteps).")
        }
    }
    let failures = measurements.filter { m in
        if m.pattern == "flat" {
            return m.byteIdenticalFrames != movementSteps || m.filteredOutsideTolerance != 0
        }
        return m.filteredOutsideTolerance != 0 || m.baselineSpatialRMS <= 0.001
            || m.filteredSpatialRMS > m.baselineSpatialRMS * 0.25
            || m.filteredTemporalRMS > m.baselineTemporalRMS * 0.25
    }
    let timing720 = try distributionTiming(
        device: device, layout: layout, scene: scene, width: 1280, height: 720)
    let timing4K = try distributionTiming(
        device: device, layout: layout, scene: scene, width: 3840, height: 2160)
    print(
        "Device \(device.name). Quality gate \(failures.isEmpty ? "PASSED" : "FAILED") on \(measurements.count) sequences."
    )
    print("1280×720 CPU/GPU p50/p95/p99/max ms \(timing720)")
    print("3840×2160 CPU/GPU p50/p95/p99/max ms \(timing4K)")
    print(
        "Maximum normal/coverage texture 349,524 logical bytes on either path, plus at most 64 bytes of palette data."
    )
    if let directory = evidenceDirectory {
        let data: [String: Any] = [
            "device": device.name, "width": 16, "height": 16, "movementSteps": movementSteps,
            "measurements": try JSONSerialization.jsonObject(
                with: JSONEncoder().encode(measurements)),
            "timing720": timing720, "timing4k": timing4K,
            "qualityGatePassed": failures.isEmpty,
        ]
        let json = try JSONSerialization.data(
            withJSONObject: data, options: [.sortedKeys, .prettyPrinted])
        try json.write(
            to: directory.appendingPathComponent(manifestName), options: .withoutOverwriting)
    }
    guard failures.isEmpty else {
        throw DistributionReferenceError.failed("distribution quality comparison")
    }
}
