import AegisMetal
import CryptoKit
import Darwin
import Foundation
import Metal
import simd

/// The previous depth may be used only *after* a compatible completed
/// frame. The frustum-only reference has its own pass and never builds it.
private typealias V2 = ProductionForwardV2Pass
private typealias Draw = MTLDrawIndexedPrimitivesIndirectArguments

private struct VisibilityFrame {
    let ids: [UInt32]
    let usedHiZ: Bool
    let cpuMS: Double
    let gpuMS: Double
}

private struct VisibilityTimes: Encodable {
    var cpuMS = [Double]()
    var gpuMS = [Double]()
    mutating func append(_ frame: VisibilityFrame) {
        cpuMS.append(frame.cpuMS)
        gpuMS.append(frame.gpuMS)
    }
}

private struct DepthCheckpoint: Encodable {
    let left, shift: Int
    let camera, shadow, retained: [UInt32]
    let colorSHA256, depthSHA256: String
    let frustum, occlusion: VisibilityTimes
}

private struct DepthSurvey: Encodable {
    let width, height, instances, batches, draws: Int
    let bufferBytes, textureBytes, pyramidBytes: Int
    let packaged: Bool
    let checkpoints: [DepthCheckpoint]
}

private func surveyDepth(device: any MTLDevice, queue: any MTLCommandQueue,
                         width w: Int, height h: Int, directory: URL?) throws -> DepthSurvey {
    let count = 4_096, wall = count - 1, tiles = 32 * 18
    let warmups = 6, repeatCount = 30
    guard let plan = GPUCullPlan(instanceCount: count, batchCount: 2, maximumBytes: 1 << 20),
          let clusters = ClusteredLightGrid.Configuration(clustersX: 4, clustersY: 4, clustersZ: 4),
          let grid = ClusteredLightGrid.build(configuration: clusters, lights: [], projectionScale: [Float(h) / Float(w), 1]),
          let shadows = CascadedShadowPlan(cascadeCount: 1, resolution: 512,
              farMeters: 24, fovYRadians: .pi / 2, aspectRatio: Float(w) / Float(h),
              cameraView: matrix_identity_float4x4, sunDirectionTowardLight: [0.6, 0.8, 0.3])
    else { throw RenderError.badCommand("Visibility plan") }

    // Use the production library supplied by the local verification script,
    // or the renderer's normal pinned source. A requested library must load.
    let url = ProcessInfo.processInfo.environment["AEGIS_TEST_PRODUCTION_METALLIB"]
        .map { URL(fileURLWithPath: $0, isDirectory: true) }
    func renderer() throws -> V2 {
        let pass = try V2(device: device, width: w, height: h, precompiledDirectory: url,
                          iblLUTSize: 32, iblSampleCount: 16)
        guard pass.usedPrecompiledLibrary == (url != nil) else { throw RenderError.badCommand("Visibility shader fallback") }
        return pass
    }
    let baseline = try renderer(), candidate = try renderer()
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .bgra8Unorm_srgb, width: w, height: h, mipmapped: false)
    descriptor.usage = [.renderTarget, .shaderRead]
    descriptor.storageMode = .shared
    let shadow = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .depth32Float, width: 512, height: 512, mipmapped: false)
    shadow.textureType = .type2DArray
    shadow.arrayLength = 1
    shadow.usage = [.renderTarget, .shaderRead]
    shadow.storageMode = .private
    guard let color = device.makeTexture(descriptor: descriptor),
          let shadowMap = device.makeTexture(descriptor: shadow) else {
        throw RenderError.badCommand("Visibility targets")
    }

    var bufferBytes = 0
    func buffer<T>(_ array: [T]) throws -> any MTLBuffer {
        guard let b = array.withUnsafeBytes({ raw in
            raw.baseAddress.flatMap { device.makeBuffer(bytes: $0, length: raw.count, options: .storageModeShared) }
        }) else { throw RenderError.badCommand("Visibility buffer allocation") }
        bufferBytes += b.allocatedSize
        return b
    }
    let vertices = try buffer([SIMD3<Float>(-1, -1, 0), [1, -1, 0], [1, 1, 0], [-1, 1, 0]].map {
        V2.Vertex(position: $0, normal: [0, 0, 1], uv: .zero)
    })
    let indices = try buffer([UInt32(0), 1, 2, 0, 2, 3])
    let materials = try buffer([V2.Material(baseColor: [0.8, 0.8, 0.8], roughness: 0.65)])
    let ranges = try buffer(grid.ranges)
    let dummy = try buffer([SIMD4<Float>](repeating: .zero, count: 9))
    let params = ProductionFramePipeline.ClusterGridParams(configuration: clusters, width: w, height: h)
    let offsets = try buffer([UInt32(0), UInt32(wall)])
    let capacity = try buffer([UInt32(wall), 1])
    let batches = [ProductionFramePipeline.BatchDraw(batchBaseOffset: 0, batchIndex: 0),
                   .init(batchBaseOffset: UInt32(wall), batchIndex: 1)]
    let arguments = try buffer([Draw](repeating: Draw(indexCount: 6, instanceCount: .max, indexStart: 0,
                                                    baseVertex: 0, baseInstance: 0), count: 2))
    let visible = try buffer([UInt32](repeating: .max, count: count))
    let counters = try buffer([UInt32.max, UInt32.max])
    let strideBytes = (4 * w + 255) & ~255
    let readback = try buffer([UInt8](repeating: 0, count: h * strideBytes))

    // Model-space +Z rectangles in a 90-degree perspective. The cover at
    // 4 m exposes only one column on the tile immediately to its left.
    var records = [V2.Instance](), bounds = [GPUCullPlan.InstanceBound]()
    func place(_ x: Float, _ y: Float, _ depth: Float, _ hx: Float, _ hy: Float,
               _ tint: SIMD3<Float>, batch: UInt32 = 0) {
        let pixel = 2 * depth / Float(h)
        let center = SIMD3<Float>((x - Float(w) / 2) * pixel, (Float(h) / 2 - y) * pixel, -depth)
        let model = simd_float4x4(columns: ([hx * pixel, 0, 0, 0], [0, hy * pixel, 0, 0],
            [0, 0, 1, 0], SIMD4(center, 1)))
        records.append(.init(model: model, tint: tint, materialIndex: 0))
        bounds.append(.init(center: center, radius: simd_length(SIMD2(hx, hy)) * pixel + 0.0001, batchIndex: batch))
    }
    for i in 0..<tiles {
        let column = Float(i % 32), row = Float(i / 32)
        place(10 + 20 * column, 10 + 20 * row, 8, 8, 8, [0.15 + column / 64, 0.3 + row / 32, 0.9])
    }
    // The first out-of-camera object is a light-frustum witness.
    place(Float(w) + 40, 180, 8, 8, 8, .one)
    for i in (tiles + 1)..<wall {
        place(Float(4_096 + 20 * (i % 128)), Float(i / 128) * 20, 8, 8, 8, .one)
    }
    place(0, 0, 4, 120, Float(h), .one, batch: 1)
    let models = try buffer(records), spheres = try buffer(bounds)
    let textures = [baseline, candidate].flatMap { pass in
        [pass.sceneHDRTexture, pass.depthTexture, pass.velocityTexture, pass.ssrMaskTexture,
         pass.compositedHDRTexture, pass.bloomHalfA, pass.bloomHalfB, pass.brdfLUTTexture,
         pass.fallbackShadowArray, pass.fallbackCube, pass.fallbackTexArray,
         pass.fallbackTexArraySRGB, pass.hiZPass.pyramidTexture]
    }
    let textureBytes = (textures + [shadowMap, color]).reduce(0) { $0 + $1.allocatedSize }
    guard bufferBytes + textureBytes < 128 << 20, candidate.hiZPass.logicalTextureBytes < 2 << 20 else {
        throw RenderError.badCommand("Visibility resource budget")
    }

    func command() throws -> any MTLCommandBuffer {
        guard let command = queue.makeCommandBuffer() else { throw RenderError.badCommand("Visibility queue") }
        return command
    }

    func finish(_ command: any MTLCommandBuffer) throws {
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw RenderError.badCommand("Visibility GPU command") }
    }

    // Atomics need not publish in input order. The sorted partition is the
    // observable result. Keep ID validation, sorting and readback off the clock.
    func survivors() throws -> [UInt32] {
        let raw = counters.contents().assumingMemoryBound(to: UInt32.self)
        let draw = arguments.contents().assumingMemoryBound(to: Draw.self)
        let ids = visible.contents().assumingMemoryBound(to: UInt32.self)
        var result = [UInt32]()
        for i in 0..<2 {
            let start = i == 0 ? 0 : wall, limit = i == 0 ? wall : count
            let n = Int(raw[i])
            guard n <= limit - start, draw[i].instanceCount == raw[i], draw[i].indexCount == 6,
                  draw[i].baseInstance == 0, draw[i].baseVertex == 0, draw[i].indexStart == 0 else {
                throw RenderError.badCommand("Visibility indirect partition")
            }
            for j in start..<(start + n) {
                let id = Int(ids[j])
                guard (start..<limit).contains(id) else { throw RenderError.badCommand("Visibility batch ID") }
                result.append(UInt32(id))
            }
        }
        result.sort()
        guard zip(result, result.dropFirst()).allSatisfy({ $0 < $1 }) else {
            throw RenderError.badCommand("Duplicate visible ID")
        }
        return result
    }

    func cpuIDs(_ planes: GPUCullPlan.FrustumPlanes) -> [UInt32] {
        bounds.indices.compactMap { index in
            let value = bounds[index].centerAndRadius
            return planes.intersectsSphere(center: SIMD3(value.x, value.y, value.z), radius: value.w)
                ? UInt32(index) : nil
        }
    }

    func checkShadow() throws -> [UInt32] {
        let cmd = try command()
        guard candidate.encodeCascades(command: cmd, plan: shadows, shadowArray: shadowMap, cullPlan: plan,
            vertexBuffer: vertices, indexBuffer: indices, instancesBuffer: models, boundsBuffer: spheres,
            batchBaseOffsetsBuffer: offsets, batchCapacitiesBuffer: capacity,
            visibleIndicesBuffer: visible, batchCountsBuffer: counters, indirectArgsBuffer: arguments, batches: batches)
        else { throw RenderError.badCommand("Visibility light pass") }
        try finish(cmd)
        let found = try survivors()
        guard found == cpuIDs(.init(viewProjection: shadows.cascades[0].viewProjection)),
              found.contains(UInt32(tiles)) else { throw RenderError.badCommand("Visibility light frustum") }
        return found
    }

    func encode(_ pass: V2, _ cmd: any MTLCommandBuffer, camera: V2.Camera, revision: UInt64?,
                batches: [ProductionFramePipeline.BatchDraw]) -> Bool {
        let useDepth = pass === candidate
        return pass.encodeFrame(command: cmd, camera: camera,
            frustum: .init(viewProjection: camera.viewProjection), useHiZOcclusion: useDepth, cullPlan: plan,
            vertexBuffer: vertices, indexBuffer: indices, instancesBuffer: models, materialsBuffer: materials,
            boundsBuffer: spheres, batchBaseOffsetsBuffer: offsets, batchCapacitiesBuffer: capacity,
            visibleIndicesBuffer: visible, batchCountsBuffer: counters, indirectArgsBuffer: arguments,
            batches: batches, probeSHBuffer: dummy, clusterParams: params,
            clusterRangesBuffer: ranges, clusterLightIndicesBuffer: dummy, localLightsBuffer: dummy,
            output: color, rebuildHiZAfterRender: useDepth, hiZOccluderRevision: revision)
    }

    func render(_ pass: V2, camera: V2.Camera, revision: UInt64?) throws -> VisibilityFrame {
        let start = ProcessInfo.processInfo.systemUptime
        let cmd = try command()
        guard encode(pass, cmd, camera: camera, revision: revision, batches: batches) else {
            throw RenderError.badCommand("Visibility frame admission")
        }
        cmd.commit()
        let cpu = (ProcessInfo.processInfo.systemUptime - start) * 1_000
        cmd.waitUntilCompleted()
        let gpu = (cmd.gpuEndTime - cmd.gpuStartTime) * 1_000
        guard cmd.status == .completed, cpu.isFinite, cpu > 0, cmd.gpuStartTime > 0, gpu.isFinite, gpu > 0
        else { throw RenderError.badCommand("Visibility timing unavailable") }
        return VisibilityFrame(ids: try survivors(), usedHiZ: pass.lastFrameUsedHiZ, cpuMS: cpu, gpuMS: gpu)
    }

    func capture(_ pass: V2) throws -> (color: Data, depth: Data) {
        let cmd = try command()
        guard let copy = cmd.makeBlitCommandEncoder() else { throw RenderError.badCommand("Visibility readback") }
        copy.copy(from: pass.depthTexture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
            sourceSize: .init(width: w, height: h, depth: 1), to: readback, destinationOffset: 0,
            destinationBytesPerRow: strideBytes, destinationBytesPerImage: strideBytes * h)
        copy.endEncoding()
        try finish(cmd)
        var bgra = Data(count: 4 * w * h), depths = Data(capacity: 4 * w * h)
        bgra.withUnsafeMutableBytes { raw in
            color.getBytes(raw.baseAddress!, bytesPerRow: 4 * w, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        }
        let source = readback.contents().assumingMemoryBound(to: UInt8.self)
        for y in 0..<h { depths.append(source.advanced(by: y * strideBytes), count: 4 * w) }
        return (bgra, depths)
    }

    func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // A narrow FOV makes a sub-metre object visible at the far plane. Use
    // the same quad and depth state for both bounds. The clear-only
    // control prevents an all-background image from passing as equality.
    if w == 640 {
        let q: Float = 1_000 / (0.01 - 1_000)
        let vp = simd_float4x4(columns: (
            [16, 0, 0, 0], [0, 16, 0, 0], [0, 0, q, -1], [0, 0, q * 0.01, 0]))
        let camera = V2.Camera(view: matrix_identity_float4x4, viewProjection: vp,
                               eyeWorld: .zero, viewportWidth: w, viewportHeight: h)
        let center = SIMD3<Float>(0, 0, -999.5)
        let model = simd_float4x4(columns: (
            [0.48, 0, 0, 0], [0, 0.48, 0, 0], [0, 0, 1, 0], SIMD4(center, 1)))
        models.contents().storeBytes(of: V2.Instance(model: model), as: V2.Instance.self)
        spheres.contents().initializeMemory(as: UInt8.self, repeating: 0, count: spheres.length)
        let empty = try render(baseline, camera: camera, revision: nil)
        let clear = try capture(baseline).color
        guard empty.ids.isEmpty else { throw RenderError.badCommand("Visibility empty control") }
        func farDraw(radius: Float) throws -> Data {
            let bound = GPUCullPlan.InstanceBound(center: center, radius: radius, batchIndex: 0)
            spheres.contents().storeBytes(of: bound, as: GPUCullPlan.InstanceBound.self)
            let frame = try render(baseline, camera: camera, revision: nil)
            guard frame.ids == [0] else { throw RenderError.badCommand("Far-plane fragment was dropped") }
            return try capture(baseline).color
        }
        let loose = try farDraw(radius: 4)
        let tight = try farDraw(radius: 0.7)
        guard loose == tight else { throw RenderError.badCommand("Far-plane frame mismatch") }
        for y in (h / 2 - 1)...(h / 2) {
            for x in (w / 2 - 1)...(w / 2) {
                let offset = (y * w + x) * 4
                guard (0..<3).contains(where: { abs(Int(tight[offset+$0]) - Int(clear[offset+$0])) > 3 })
                else { throw RenderError.badCommand("Far-plane reference is blank") }
            }
        }
    }

    var version: UInt64 = 0
    var checkpoints = [DepthCheckpoint]()
    let edgeAndShift = [(163, 0), (203, 0), (203, 1), (243, 0), (203, 0), (163, 0)]
    for (index, pair) in edgeAndShift.enumerated() {
        let (left, shift) = pair
        if checkpoints.last?.left != left { version += 1 }
        records.removeLast()
        bounds.removeLast()
        place(Float(left + 120), Float(h) / 2, 4, 120, Float(h), [0.95, 0.25, 0.1], batch: 1)
        records.withUnsafeBytes { models.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        bounds.withUnsafeBytes { spheres.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) }

        let q: Float = 32 / (0.1 - 32)
        let vp = simd_float4x4(columns: (
            [Float(h) / Float(w), 0, 0, 0], [0, 1, 0, 0],
            [-2 * Float(shift) / Float(w), 0, q, -1], [0, 0, q * 0.1, 0]))
        let camera = V2.Camera(view: matrix_identity_float4x4, viewProjection: vp, eyeWorld: .zero,
                               viewportWidth: w, viewportHeight: h)
        let expected = cpuIDs(.init(viewProjection: vp))
        let light = try checkShadow()
        let full = try render(baseline, camera: camera, revision: nil)
        let reference = try capture(baseline)
        guard !full.usedHiZ, full.ids == expected, expected == Array(0..<UInt32(tiles)) + [UInt32(wall)] else {
            throw RenderError.badCommand("Visibility camera frustum")
        }
        // Every pixel center has a known nearest surface, independent of
        // transform arithmetic, draw order and the hardware culling result.
        try reference.depth.withUnsafeBytes { raw in
            for y in 0..<h {
                for x in 0..<w {
                    let u = x - shift
                    let block = (left..<(left + 240)).contains(u)
                    let tile = u >= 0 && u < 640 && y < 360 && (2..<18).contains(u % 20) && (2..<18).contains(y % 20)
                    let target = block ? -q + q * 0.1 / 4 : tile ? -q + q * 0.1 / 8 : 1
                    let depth = raw.loadUnaligned(fromByteOffset: (y * w + x) * 4, as: Float.self)
                    guard abs(depth - target) < 1e-5 else { throw RenderError.badCommand("Visibility depth oracle") }
                }
            }
        }

        func validate(_ frame: VisibilityFrame) throws {
            guard frame.usedHiZ else { throw RenderError.badCommand("Visibility depth was bypassed") }
            let ids = frame.ids
            let image = try capture(candidate)
            guard image.color == reference.color && image.depth == reference.depth else {
                throw RenderError.badCommand("Visibility color or depth mismatch")
            }
            guard ids.last == UInt32(wall), ids.count < expected.count, ids.dropLast().allSatisfy({ $0 < tiles }) else {
                throw RenderError.badCommand("Visibility survivor coverage")
            }
            let actual = Set(ids)
            for tile in 0..<tiles {
                let x = 2 + tile % 32 * 20
                if x < left || x + 16 > left + 240 {
                    guard actual.contains(UInt32(tile)) else { throw RenderError.badCommand("Exposed tile was culled") }
                }
            }
        }

        func fallback(_ revision: UInt64?) throws {
            let first = try render(candidate, camera: camera, revision: revision)
            let image = try capture(candidate)
            guard !first.usedHiZ, first.ids == expected, image.color == reference.color, image.depth == reference.depth else {
                throw RenderError.badCommand("Visibility invalidation")
            }
        }
        try fallback(version)
        let reduced = try render(candidate, camera: camera, revision: version)
        try validate(reduced)
        if index == 0 {
            for reason in 0..<4 {
                switch reason {
                case 0: candidate.invalidateHiZHistory()
                case 1: try fallback(nil)
                case 2: try fallback(0)
                default:
                    let rejected = try command()
                    guard !encode(candidate, rejected, camera: camera, revision: version, batches: []),
                          !candidate.lastFrameUsedHiZ else {
                        throw RenderError.badCommand("Visibility accepted empty batches")
                    }
                }
                try fallback(version)
                let recovered = try render(candidate, camera: camera, revision: version)
                guard recovered.ids == reduced.ids else { throw RenderError.badCommand("Visibility recovery") }
                try validate(recovered)
            }
        }
        let colorHash = digest(reference.color), depthHash = digest(reference.depth)
        if let back = checkpoints.first(where: { $0.left == left && $0.shift == shift }) {
            guard back.colorSHA256 == colorHash, back.depthSHA256 == depthHash,
                  back.retained == reduced.ids else { throw RenderError.badCommand("Visibility reverse route") }
        } else if checkpoints.contains(where: { $0.depthSHA256 == depthHash || $0.colorSHA256 == colorHash }) {
            throw RenderError.badCommand("Visibility movement had no effect")
        }

        if let directory {
            let a = try capture(candidate)
            for (kind, frame) in [("frustum", reference), ("hiz", a)] {
                let url = directory.appendingPathComponent("visibility-\(w)-\(index)-\(kind)")
                try frame.color.write(to: url.appendingPathExtension("bgra8"), options: .withoutOverwriting)
                try frame.depth.write(to: url.appendingPathExtension("depth32"), options: .withoutOverwriting)
            }
        }
        var plain = VisibilityTimes(), hiz = VisibilityTimes()
        if w == 640 && [0, 1, 3].contains(index) {
            for pair in 0..<(warmups + repeatCount) {
                for isHiZ in [pair.isMultiple(of: 2), !pair.isMultiple(of: 2)] {
                    let frame = try render(isHiZ ? candidate : baseline, camera: camera,
                                           revision: isHiZ ? version : nil)
                    guard frame.usedHiZ == isHiZ, frame.ids == (isHiZ ? reduced.ids : expected) else {
                        throw RenderError.badCommand("Visibility timed survivor mismatch")
                    }
                    if pair >= warmups {
                        if isHiZ { hiz.append(frame) } else { plain.append(frame) }
                    }
                }
            }
            for timing in [plain, hiz] {
                let p95 = Int(ceil(Double(repeatCount) * 0.95)) - 1
                guard timing.cpuMS.count == repeatCount, timing.gpuMS.count == repeatCount else {
                    throw RenderError.badCommand("Visibility sample count")
                }
                let cpu = timing.cpuMS.sorted()[p95], gpu = timing.gpuMS.sorted()[p95]
                guard cpu < 5, gpu < 33.34 else {
                    throw RenderError.badCommand("Visibility p95 CPU \(cpu) ms, GPU \(gpu) ms")
                }
            }
        }
        checkpoints.append(.init(left: left, shift: shift, camera: expected, shadow: light, retained: reduced.ids,
            colorSHA256: colorHash, depthSHA256: depthHash, frustum: plain, occlusion: hiz))
    }
    return DepthSurvey(width: w, height: h, instances: count, batches: batches.count, draws: batches.count,
        bufferBytes: bufferBytes, textureBytes: textureBytes, pyramidBytes: candidate.hiZPass.logicalTextureBytes,
        packaged: candidate.usedPrecompiledLibrary, checkpoints: checkpoints)
}

func runDepthVisibilityReference(evidenceDirectory: URL? = nil) throws {
    struct Report: Encodable {
        let version = 1
        let device, os: String
        let peakRSS: Int
        let surveys: [DepthSurvey]
    }
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
        throw RenderError.badCommand("Visibility requires a Metal device")
    }
    // Keep the evidence opt-in and publish the set only after every check.
    let files = FileManager.default
    var staging: URL?, final: URL?
    if let directory = evidenceDirectory {
        let destination = directory.appendingPathComponent("depth-visibility", isDirectory: true)
        let temporary = directory.appendingPathComponent(".visibility-" + UUID().uuidString, isDirectory: true)
        guard directory.isFileURL, directory.path.utf8.count <= 4_000,
              !files.fileExists(atPath: destination.path) else {
            throw RenderError.badCommand("Visibility requires a fresh output path")
        }
        try files.createDirectory(at: temporary, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        staging = temporary
        final = destination
    }
    defer { if let staging { try? files.removeItem(at: staging) } }
    var results = [DepthSurvey]()
    for width in [640, 641] {
        let state = try autoreleasepool {
            try surveyDepth(device: device, queue: queue, width: width, height: width == 640 ? 360 : 361,
                            directory: staging)
        }
        results.append(state)
    }
    var usage = rusage()
    guard getrusage(RUSAGE_SELF, &usage) == 0, (1..<(512 << 20)).contains(usage.ru_maxrss) else {
        throw RenderError.badCommand("Visibility process budget")
    }
    let report = Report(device: device.name, os: ProcessInfo.processInfo.operatingSystemVersionString,
                        peakRSS: usage.ru_maxrss, surveys: results)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let data = try encoder.encode(report)
    if let folder = staging, let final {
        try data.write(to: folder.appendingPathComponent("visibility.json"), options: .withoutOverwriting)
        try files.moveItem(at: folder, to: final)
        staging = nil
    }
    print(String(decoding: data, as: UTF8.self))
}
