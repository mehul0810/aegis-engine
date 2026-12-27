import AegisMetal
import Foundation
import Metal
import simd

func runProductionPipelineReport() throws {
    guard let device = MTLCreateSystemDefaultDevice(),
          let queue = device.makeCommandQueue() else {
        throw RenderError.badCommand("Metal device unavailable")
    }
    func percentile(_ values: [Double], _ p: Double) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let idx = min(max(Int(ceil(p * Double(sorted.count))) - 1, 0), sorted.count - 1)
        return sorted[idx]
    }
    func makePerspective(_ fovY: Float, _ aspect: Float, _ near: Float, _ far: Float) -> simd_float4x4 {
        let f = 1 / tan(fovY * 0.5)
        let q = far / (near - far)
        return simd_float4x4(columns: (
            SIMD4(f / aspect, 0, 0, 0),
            SIMD4(0, f, 0, 0),
            SIMD4(0, 0, q, -1),
            SIMD4(0, 0, q * near, 0)
        ))
    }
    func makeBuf<T>(_ array: [T]) -> any MTLBuffer {
        if array.isEmpty { return device.makeBuffer(length: 16, options: .storageModeShared)! }
        return array.withUnsafeBytes {
            device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)!
        }
    }

    let w = 1280, h = 720
    let config = ProductionFramePipeline.Configuration(width: w, height: h, shadowResolution: 2_048, iblLUTSize: 128)!
    let pipeline = try ProductionFramePipeline(device: device, configuration: config)
    let outDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: w, height: h, mipmapped: false)
    outDesc.usage = [.renderTarget, .shaderRead]
    outDesc.storageMode = .private
    let outTex = device.makeTexture(descriptor: outDesc)!

    // 65,536 instances (matching PERFORMANCE.md CPU scan/sort baseline at 65,536 instances!)
    let instanceCount = 65_536
    let cullPlan = GPUCullPlan(instanceCount: instanceCount, batchCount: 1, maximumBytes: 64 * 1_024 * 1_024)!
    let n = SIMD3<Float>(0, 0, 1)
    let verts: [ProductionFramePipeline.Vertex] = [
        .init(position: SIMD3(-0.2, -0.2, 0), normal: n),
        .init(position: SIMD3(0.2, -0.2, 0), normal: n),
        .init(position: SIMD3(0.2, 0.2, 0), normal: n),
        .init(position: SIMD3(-0.2, 0.2, 0), normal: n),
    ]
    let indices: [UInt32] = [0, 1, 2, 0, 2, 3]
    var instances: [ProductionFramePipeline.Instance] = []
    instances.reserveCapacity(instanceCount)
    var bounds: [GPUCullPlan.InstanceBound] = []
    bounds.reserveCapacity(instanceCount)
    for i in 0..<instanceCount {
        let gx = Float((i % 256) - 128) * 0.6
        let gy = Float((i / 256) - 128) * 0.6
        let gz: Float = i < 32_768 ? -12.0 : 40.0 // half in front, half behind camera
        let model = simd_float4x4(columns: ([1, 0, 0, 0], [0, 1, 0, 0], [0, 0, 1, 0], [gx, gy, gz, 1]))
        instances.append(.init(model: model, tint: SIMD3(0.85, 0.88, 0.92), materialIndex: 0))
        bounds.append(.init(center: SIMD3(gx, gy, gz), radius: 0.35, batchIndex: 0))
    }
    let materials: [ProductionFramePipeline.Material] = [.init(baseColor: SIMD3(0.7, 0.72, 0.75), metallic: 0.25, roughness: 0.45)]

    // 256 dynamic local lights via ClusteredLightGrid (8× the old 32-light cap!)
    let clusterCfg = ClusteredLightGrid.Configuration(clustersX: 16, clustersY: 9, clustersZ: 24, nearMeters: 0.1, farMeters: 200)!
    let proj = makePerspective(.pi / 3, Float(w) / Float(h), 0.1, 200)
    let view = matrix_identity_float4x4
    let camera = ProductionFramePipeline.CameraUniform(
        view: view, viewProjection: proj * view, eyeWorld: .zero, sunIntensity: 2.5, iblIntensity: 0.8)
    let frustum = GPUCullPlan.FrustumPlanes(viewProjection: camera.viewProjection)

    var lights: [ProductionFramePipeline.LocalLight] = []
    var lightBounds: [ClusteredLightGrid.LightBounds] = []
    for i in 0..<256 {
        let x = Float((i % 16) - 8) * 2.5
        let y = Float(((i / 16) % 16) - 8) * 1.6
        let z = Float(-8.0 - Float(i % 8) * 1.5)
        let color = i.isMultiple(of: 2) ? SIMD3<Float>(1.0, 0.75, 0.45) : SIMD3<Float>(0.45, 0.72, 1.0)
        lights.append(.init(viewPosition: SIMD3(x, y, z), rangeMeters: 5.0, linearColor: color, intensity: 1.8))
        lightBounds.append(.init(viewPosition: SIMD3(x, y, z), radiusMeters: 5.0)!)
    }
    let grid = ClusteredLightGrid.build(configuration: clusterCfg, lights: lightBounds, projectionScale: SIMD2(proj[0][0], proj[1][1]))!
    let cParams = ProductionFramePipeline.ClusterGridParams(configuration: clusterCfg, width: w, height: h)

    let vertexBuf = makeBuf(verts)
    let indexBuf = makeBuf(indices)
    let instBuf = makeBuf(instances)
    let matBuf = makeBuf(materials)
    let boundsBuf = makeBuf(bounds)
    let offsetsBuf = makeBuf([UInt32(0)])
    let capsBuf = makeBuf([UInt32(instanceCount)])
    let visibleBuf = device.makeBuffer(length: cullPlan.visibleIndexBufferBytes, options: .storageModeShared)!
    let countsBuf = device.makeBuffer(length: 16, options: .storageModeShared)!
    let indirectBuf = makeBuf([MTLDrawIndexedPrimitivesIndirectArguments(indexCount: 6, instanceCount: 0, indexStart: 0, baseVertex: 0, baseInstance: 0)])
    let rangesBuf = makeBuf(grid.ranges)
    let indicesBuf = makeBuf(grid.lightIndices)
    let lightsBuf = makeBuf(lights)
    let batches = [ProductionFramePipeline.BatchDraw(batchBaseOffset: 0, batchIndex: 0, indexType: .uint32)]

    func encodeOnce() -> (any MTLCommandBuffer, Double) {
        let start = ProcessInfo.processInfo.systemUptime
        let cmd = queue.makeCommandBuffer()!
        let ok = pipeline.encodeFrame(
            command: cmd, camera: camera, frustum: frustum, cullPlan: cullPlan,
            vertexBuffer: vertexBuf, indexBuffer: indexBuf, instancesBuffer: instBuf,
            materialsBuffer: matBuf, boundsBuffer: boundsBuf, batchBaseOffsetsBuffer: offsetsBuf,
            batchCapacitiesBuffer: capsBuf, visibleIndicesBuffer: visibleBuf, batchCountsBuffer: countsBuf,
            indirectArgsBuffer: indirectBuf, batches: batches, clusterParams: cParams,
            clusterRangesBuffer: rangesBuf, clusterLightIndicesBuffer: indicesBuf,
            localLightsBuffer: lightsBuf, output: outTex)
        precondition(ok)
        let cpuMs = (ProcessInfo.processInfo.systemUptime - start) * 1000
        cmd.commit()
        cmd.waitUntilCompleted()
        precondition(cmd.status == .completed)
        return (cmd, cpuMs)
    }

    for _ in 0..<5 { _ = encodeOnce() }
    var cpuSamples: [Double] = []
    var gpuSamples: [Double] = []
    for _ in 0..<40 {
        let (cmd, cpuMs) = encodeOnce()
        cpuSamples.append(cpuMs)
        gpuSamples.append((cmd.gpuEndTime - cmd.gpuStartTime) * 1000)
    }
    let surviving = indirectBuf.contents().bindMemory(to: MTLDrawIndexedPrimitivesIndirectArguments.self, capacity: 1)[0].instanceCount
    print("ProductionFramePipeline benchmark (offscreen, synthetic)")
    print("Device: \(device.name); Resolution: \(w)x\(h); Instances: \(instanceCount) (surviving: \(surviving)); Local lights: \(lights.count); Index: UInt32; ToneMap: Bloom+AgX")
    print(String(format: "CPU encode p50/p95: %.4f / %.4f ms (historical CPU scan/sort @ 65,536: 2.3555 / 2.4590 ms)",
                 percentile(cpuSamples, 0.5), percentile(cpuSamples, 0.95)))
    print(String(format: "GPU p50/p95/p99: %.4f / %.4f / %.4f ms",
                 percentile(gpuSamples, 0.5), percentile(gpuSamples, 0.95), percentile(gpuSamples, 0.99)))
    print("Logical pipeline texture bytes: \(pipeline.logicalTextureBytes); clustered grid bytes: \(grid.logicalBytes)")
}

func runProductionPipeline4KReport() throws {
    guard let device = MTLCreateSystemDefaultDevice(),
          let queue = device.makeCommandQueue() else {
        throw RenderError.badCommand("Metal device unavailable")
    }
    func percentile(_ values: [Double], _ p: Double) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let idx = min(max(Int(ceil(p * Double(sorted.count))) - 1, 0), sorted.count - 1)
        return sorted[idx]
    }
    func makePerspective(_ fovY: Float, _ aspect: Float, _ near: Float, _ far: Float) -> simd_float4x4 {
        let f = 1 / tan(fovY * 0.5)
        let q = far / (near - far)
        return simd_float4x4(columns: (
            SIMD4(f / aspect, 0, 0, 0), SIMD4(0, f, 0, 0), SIMD4(0, 0, q, -1), SIMD4(0, 0, q * near, 0)
        ))
    }
    func makeBuf<T>(_ array: [T]) -> any MTLBuffer {
        if array.isEmpty { return device.makeBuffer(length: 16, options: .storageModeShared)! }
        return array.withUnsafeBytes {
            device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)!
        }
    }

    let instanceCount = 65_536
    let cullPlan = GPUCullPlan(instanceCount: instanceCount, batchCount: 1, maximumBytes: 64 * 1_024 * 1_024)!
    let verts: [ProductionForwardV2Pass.Vertex] = [
        .init(position: SIMD3(-0.2, -0.2, 0), normal: SIMD3(0, 0, 1), uv: SIMD2(0, 0)),
        .init(position: SIMD3(0.2, -0.2, 0), normal: SIMD3(0, 0, 1), uv: SIMD2(1, 0)),
        .init(position: SIMD3(0.2, 0.2, 0), normal: SIMD3(0, 0, 1), uv: SIMD2(1, 1)),
        .init(position: SIMD3(-0.2, 0.2, 0), normal: SIMD3(0, 0, 1), uv: SIMD2(0, 1)),
    ]
    let indices: [UInt32] = [0, 1, 2, 0, 2, 3]
    var instances: [ProductionForwardV2Pass.Instance] = []
    var bounds: [GPUCullPlan.InstanceBound] = []
    instances.reserveCapacity(instanceCount); bounds.reserveCapacity(instanceCount)
    for i in 0..<instanceCount {
        let gx = Float((i % 256) - 128) * 0.6
        let gy = Float((i / 256) - 128) * 0.6
        let gz: Float = i < 32_768 ? -12.0 : 40.0
        let model = simd_float4x4(columns: ([1, 0, 0, 0], [0, 1, 0, 0], [0, 0, 1, 0], [gx, gy, gz, 1]))
        instances.append(.init(model: model, tint: SIMD3(0.85, 0.88, 0.92), materialIndex: 0))
        bounds.append(.init(center: SIMD3(gx, gy, gz), radius: 0.35, batchIndex: 0))
    }
    let materials: [ProductionForwardV2Pass.Material] = [.init(baseColor: SIMD3(0.7, 0.72, 0.75), metallic: 0.2, roughness: 0.45)]
    let probeGrid = IrradianceProbeGrid(origin: SIMD3(-80, -80, -40), spacing: SIMD3(40, 40, 40),
                                        countX: 4, countY: 4, countZ: 2)!
    let probeBuf = ProductionForwardV2Pass.makeProbeBuffer(device: device, grid: probeGrid)!
    let probeUniform = ProductionForwardV2Pass.ProbeGridUniform(grid: probeGrid)

    let vertexBuf = makeBuf(verts); let indexBuf = makeBuf(indices)
    let instBuf = makeBuf(instances); let matBuf = makeBuf(materials)
    let boundsBuf = makeBuf(bounds); let offsetsBuf = makeBuf([UInt32(0)])
    let capsBuf = makeBuf([UInt32(instanceCount)])
    let visibleBuf = device.makeBuffer(length: cullPlan.visibleIndexBufferBytes, options: .storageModeShared)!
    let countsBuf = device.makeBuffer(length: 16, options: .storageModeShared)!
    let indirectBuf = makeBuf([MTLDrawIndexedPrimitivesIndirectArguments(indexCount: 6, instanceCount: 0, indexStart: 0, baseVertex: 0, baseInstance: 0)])
    let batches = [ProductionFramePipeline.BatchDraw(batchBaseOffset: 0, batchIndex: 0, indexType: .uint32)]

    print("ProductionForwardV2Pass 1080p & 4K benchmark (\(device.name), 65,536 inst, 256 clustered lights, Probe GI, Hi-Z, MRT Velocity, Bloom+AgX)")
    for (w, h) in [(1920, 1080), (3840, 2160)] {
        let pass = try ProductionForwardV2Pass(device: device, width: w, height: h, iblLUTSize: 128)
        let outDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: w, height: h, mipmapped: false)
        outDesc.usage = [.renderTarget, .shaderRead]; outDesc.storageMode = .private
        let outTex = device.makeTexture(descriptor: outDesc)!

        let clusterCfg = ClusteredLightGrid.Configuration(clustersX: 16, clustersY: 9, clustersZ: 24, nearMeters: 0.1, farMeters: 200)!
        let proj = makePerspective(.pi / 3, Float(w) / Float(h), 0.1, 200)
        let camera = ProductionForwardV2Pass.Camera(
            view: matrix_identity_float4x4, viewProjection: proj, eyeWorld: .zero,
            viewportWidth: w, viewportHeight: h, probeGIEnabled: true, sunIntensity: 2.5, iblIntensity: 0.8)
        let frustum = GPUCullPlan.FrustumPlanes(viewProjection: proj)

        var lights: [ProductionFramePipeline.LocalLight] = []
        var lightBounds: [ClusteredLightGrid.LightBounds] = []
        for i in 0..<256 {
            let x = Float((i % 16) - 8) * 2.5
            let y = Float(((i / 16) % 16) - 8) * 1.6
            let z = Float(-8.0 - Float(i % 8) * 1.5)
            lights.append(.init(viewPosition: SIMD3(x, y, z), rangeMeters: 5.0,
                                linearColor: SIMD3(0.9, 0.8, 0.7), intensity: 1.5))
            lightBounds.append(.init(viewPosition: SIMD3(x, y, z), radiusMeters: 5.0)!)
        }
        let grid = ClusteredLightGrid.build(configuration: clusterCfg, lights: lightBounds,
                                            projectionScale: SIMD2(proj[0][0], proj[1][1]))!
        let cParams = ProductionFramePipeline.ClusterGridParams(configuration: clusterCfg, width: w, height: h)
        let rangesBuf = makeBuf(grid.ranges); let indicesBuf = makeBuf(grid.lightIndices); let lightsBuf = makeBuf(lights)

        func runOnce(useHiZ: Bool) -> (Double, Double) {
            let start = ProcessInfo.processInfo.systemUptime
            let cmd = queue.makeCommandBuffer()!
            precondition(pass.encodeFrame(
                command: cmd, camera: camera, frustum: frustum, useHiZOcclusion: useHiZ,
                cullPlan: cullPlan, vertexBuffer: vertexBuf, indexBuffer: indexBuf,
                instancesBuffer: instBuf, materialsBuffer: matBuf, boundsBuffer: boundsBuf,
                batchBaseOffsetsBuffer: offsetsBuf, batchCapacitiesBuffer: capsBuf,
                visibleIndicesBuffer: visibleBuf, batchCountsBuffer: countsBuf,
                indirectArgsBuffer: indirectBuf, batches: batches, probeGrid: probeUniform,
                probeSHBuffer: probeBuf, clusterParams: cParams,
                clusterRangesBuffer: rangesBuf, clusterLightIndicesBuffer: indicesBuf,
                localLightsBuffer: lightsBuf, output: outTex, rebuildHiZAfterRender: true, hiZOccluderRevision: 1))
            let cpuMs = (ProcessInfo.processInfo.systemUptime - start) * 1000
            cmd.commit(); cmd.waitUntilCompleted()
            precondition(cmd.status == .completed)
            precondition(pass.lastFrameUsedHiZ == useHiZ)
            return (cpuMs, (cmd.gpuEndTime - cmd.gpuStartTime) * 1000)
        }

        // Geometry, projection, and depth-producing state stay fixed for
        // the entire benchmark. The first completed frame seeds revision 1.
        _ = runOnce(useHiZ: false)
        for _ in 0..<4 { _ = runOnce(useHiZ: true) }
        var cpu: [Double] = [], gpu: [Double] = []
        for _ in 0..<25 {
            let (c, g) = runOnce(useHiZ: true)
            cpu.append(c); gpu.append(g)
        }
        let surviving = indirectBuf.contents().bindMemory(to: MTLDrawIndexedPrimitivesIndirectArguments.self, capacity: 1)[0].instanceCount
        print(String(format: "%dx%d | surviving=%u | CPU encode p50/p95=%.4f/%.4f ms | GPU p50/p95/p99=%.4f/%.4f/%.4f ms | HiZ=%d B",
                     w, h, surviving, percentile(cpu, 0.5), percentile(cpu, 0.95),
                     percentile(gpu, 0.5), percentile(gpu, 0.95), percentile(gpu, 0.99),
                     pass.hiZPass.logicalTextureBytes))
    }
}

func runProductionPipelineMFX4KReport() throws {
    guard let device = MTLCreateSystemDefaultDevice(),
          let queue = device.makeCommandQueue() else {
        throw RenderError.badCommand("Metal device unavailable")
    }
    func percentile(_ values: [Double], _ p: Double) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let idx = min(max(Int(ceil(p * Double(sorted.count))) - 1, 0), sorted.count - 1)
        return sorted[idx]
    }
    func makePerspective(_ fovY: Float, _ aspect: Float, _ near: Float, _ far: Float) -> simd_float4x4 {
        let f = 1 / tan(fovY * 0.5), q = far / (near - far)
        return simd_float4x4(columns: (
            SIMD4(f / aspect, 0, 0, 0), SIMD4(0, f, 0, 0), SIMD4(0, 0, q, -1), SIMD4(0, 0, q * near, 0)
        ))
    }
    func makeBuf<T>(_ array: [T]) -> any MTLBuffer {
        if array.isEmpty { return device.makeBuffer(length: 16, options: .storageModeShared)! }
        return array.withUnsafeBytes {
            device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)!
        }
    }

    let inW = 1920, inH = 1080, outW = 3840, outH = 2160
    let v2 = try ProductionForwardV2Pass(device: device, width: inW, height: inH, iblLUTSize: 128)
    let ssfx = try ScreenSpaceEffectsPass(device: device, width: inW, height: inH)
    let mfx = try ProductionTemporalUpscalePass(device: device, inputWidth: inW, inputHeight: inH)

    let out1080Desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: inW, height: inH, mipmapped: false)
    out1080Desc.usage = [.renderTarget, .shaderRead]; out1080Desc.storageMode = .private
    let out1080 = device.makeTexture(descriptor: out1080Desc)!
    let out4KDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: outW, height: outH, mipmapped: false)
    out4KDesc.usage = [.renderTarget, .shaderRead]; out4KDesc.storageMode = .private
    let out4K = device.makeTexture(descriptor: out4KDesc)!

    let instanceCount = 65_536
    let cullPlan = GPUCullPlan(instanceCount: instanceCount, batchCount: 1, maximumBytes: 64 * 1_024 * 1_024)!
    let verts: [ProductionForwardV2Pass.Vertex] = [
        .init(position: SIMD3(-0.2, -0.2, 0), normal: SIMD3(0, 0, 1)),
        .init(position: SIMD3(0.2, -0.2, 0), normal: SIMD3(0, 0, 1)),
        .init(position: SIMD3(0.2, 0.2, 0), normal: SIMD3(0, 0, 1)),
        .init(position: SIMD3(-0.2, 0.2, 0), normal: SIMD3(0, 0, 1)),
    ]
    let indices: [UInt32] = [0, 1, 2, 0, 2, 3]
    var instances: [ProductionForwardV2Pass.Instance] = []
    var bounds: [GPUCullPlan.InstanceBound] = []
    instances.reserveCapacity(instanceCount); bounds.reserveCapacity(instanceCount)
    for i in 0..<instanceCount {
        let gx = Float((i % 256) - 128) * 0.6
        let gy = Float((i / 256) - 128) * 0.6
        let gz: Float = i < 32_768 ? -12.0 : 40.0
        let model = simd_float4x4(columns: ([1, 0, 0, 0], [0, 1, 0, 0], [0, 0, 1, 0], [gx, gy, gz, 1]))
        instances.append(.init(model: model, tint: SIMD3(0.85, 0.88, 0.92), materialIndex: 0))
        bounds.append(.init(center: SIMD3(gx, gy, gz), radius: 0.35, batchIndex: 0))
    }
    let materials: [ProductionForwardV2Pass.Material] = [.init(baseColor: SIMD3(0.7, 0.72, 0.75), metallic: 0.2, roughness: 0.45)]
    let probeGrid = IrradianceProbeGrid(origin: SIMD3(-80, -80, -40), spacing: SIMD3(40, 40, 40), countX: 4, countY: 4, countZ: 2)!
    let probeBuf = ProductionForwardV2Pass.makeProbeBuffer(device: device, grid: probeGrid)!
    let probeUniform = ProductionForwardV2Pass.ProbeGridUniform(grid: probeGrid)

    let proj = makePerspective(.pi / 3, Float(inW) / Float(inH), 0.1, 200)
    let camera = ProductionForwardV2Pass.Camera(
        view: matrix_identity_float4x4, viewProjection: proj, eyeWorld: .zero,
        viewportWidth: inW, viewportHeight: inH, probeGIEnabled: true, sunIntensity: 2.5, iblIntensity: 0.8)
    let frustum = GPUCullPlan.FrustumPlanes(viewProjection: proj)
    let ssParams = ScreenSpaceEffectsPass.Parameters(projection: proj, width: inW, height: inH)

    let clusterCfg = ClusteredLightGrid.Configuration(clustersX: 16, clustersY: 9, clustersZ: 24, nearMeters: 0.1, farMeters: 200)!
    var lights: [ProductionFramePipeline.LocalLight] = []
    var lightBounds: [ClusteredLightGrid.LightBounds] = []
    for i in 0..<256 {
        let x = Float((i % 16) - 8) * 2.5
        let y = Float(((i / 16) % 16) - 8) * 1.6
        let z = Float(-8.0 - Float(i % 8) * 1.5)
        lights.append(.init(viewPosition: SIMD3(x, y, z), rangeMeters: 5.0, linearColor: SIMD3(0.9, 0.8, 0.7), intensity: 1.5))
        lightBounds.append(.init(viewPosition: SIMD3(x, y, z), radiusMeters: 5.0)!)
    }
    let grid = ClusteredLightGrid.build(configuration: clusterCfg, lights: lightBounds, projectionScale: SIMD2(proj[0][0], proj[1][1]))!
    let cParams = ProductionFramePipeline.ClusterGridParams(configuration: clusterCfg, width: inW, height: inH)

    let vertexBuf = makeBuf(verts); let indexBuf = makeBuf(indices)
    let instBuf = makeBuf(instances); let matBuf = makeBuf(materials)
    let boundsBuf = makeBuf(bounds); let offsetsBuf = makeBuf([UInt32(0)])
    let capsBuf = makeBuf([UInt32(instanceCount)])
    let visibleBuf = device.makeBuffer(length: cullPlan.visibleIndexBufferBytes, options: .storageModeShared)!
    let countsBuf = device.makeBuffer(length: 16, options: .storageModeShared)!
    let indirectBuf = makeBuf([MTLDrawIndexedPrimitivesIndirectArguments(indexCount: 6, instanceCount: 0, indexStart: 0, baseVertex: 0, baseInstance: 0)])
    let rangesBuf = makeBuf(grid.ranges); let indicesBuf = makeBuf(grid.lightIndices); let lightsBuf = makeBuf(lights)
    let batches = [ProductionFramePipeline.BatchDraw(batchBaseOffset: 0, batchIndex: 0, indexType: .uint32)]

    func step(reset: Bool, useHiZ: Bool) -> (Double, Double) {
        let start = ProcessInfo.processInfo.systemUptime
        let cmd = queue.makeCommandBuffer()!
        precondition(v2.encodeFrame(
            command: cmd, camera: camera, frustum: frustum, useHiZOcclusion: useHiZ,
            cullPlan: cullPlan, vertexBuffer: vertexBuf, indexBuffer: indexBuf,
            instancesBuffer: instBuf, materialsBuffer: matBuf, boundsBuffer: boundsBuf,
            batchBaseOffsetsBuffer: offsetsBuf, batchCapacitiesBuffer: capsBuf,
            visibleIndicesBuffer: visibleBuf, batchCountsBuffer: countsBuf,
            indirectArgsBuffer: indirectBuf, batches: batches, probeGrid: probeUniform,
            probeSHBuffer: probeBuf, clusterParams: cParams, clusterRangesBuffer: rangesBuf,
            clusterLightIndicesBuffer: indicesBuf, localLightsBuffer: lightsBuf,
            output: out1080, rebuildHiZAfterRender: true, hiZOccluderRevision: 1))
        precondition(ssfx.encode(sceneHDR: v2.sceneHDRTexture, depthTexture: v2.depthTexture,
                                 parameters: ssParams, command: cmd))
        precondition(mfx.encode(colorHDR: ssfx.outputHDRTexture, depthTexture: v2.depthTexture,
                                velocityTexture: v2.velocityTexture, output: out4K,
                                resetHistory: reset, command: cmd))
        let cpuMs = (ProcessInfo.processInfo.systemUptime - start) * 1000
        cmd.commit(); cmd.waitUntilCompleted()
        precondition(cmd.status == .completed && v2.lastFrameUsedHiZ == useHiZ)
        return (cpuMs, (cmd.gpuEndTime - cmd.gpuStartTime) * 1000)
    }

    // The same static scene and zero jitter certify revision 1 here.
    _ = step(reset: true, useHiZ: false)
    for _ in 0..<4 { _ = step(reset: false, useHiZ: true) }
    var cpu: [Double] = [], gpu: [Double] = []
    for _ in 0..<25 {
        let (c, g) = step(reset: false, useHiZ: true)
        cpu.append(c); gpu.append(g)
    }
    print("ProductionForwardV2 + GTAO/SSR/Fog + MetalFX 2x (1920x1080 -> 3840x2160) + Bloom+AgX")
    print(String(format: "Device: %@ | CPU encode p50/p95=%.4f/%.4f ms | GPU p50/p95/p99=%.4f/%.4f/%.4f ms",
                 device.name, percentile(cpu, 0.5), percentile(cpu, 0.95),
                 percentile(gpu, 0.5), percentile(gpu, 0.95), percentile(gpu, 0.99)))
}
