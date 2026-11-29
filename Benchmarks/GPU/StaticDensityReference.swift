import AegisCore
import AegisMetal
import Foundation
import Metal
import simd

private enum DensityError: Error, CustomStringConvertible {
    case failed(String)
    var description: String {
        switch self {
        case .failed(let reason): "Static density report: \(reason)"
        }
    }
}

private let buildingCounts = [8, 32, 64]
private let warmups = 12
private let samples = 120

private struct DensityTiming: Encodable {
    let p50: Double
    let p95: Double
    let p99: Double
    let maximum: Double

    init(_ values: [Double]) throws {
        guard values.count == samples, let stats = FrameStatistics(milliseconds: values)
        else { throw DensityError.failed("invalid timing samples") }
        p50 = stats.medianMilliseconds
        p95 = stats.p95Milliseconds
        p99 = stats.p99Milliseconds
        maximum = stats.maxMilliseconds
    }

    var summary: String { String(format: "%.4f / %.4f", p50, p95) }
}

private struct DensityFixture: Encodable {
    let buildings: Int
    let totalStaticInstances: Int
    let staticInstancesPassingFrustum: Int
    let changedPixelsFromPriorTier: Int?
}

private struct DensityMeasurement: Encodable {
    let buildings: Int
    let cpuEncodeMS: DensityTiming
    let gpuExecutionMS: DensityTiming
    let serialWallMS: DensityTiming
    let colorAllocatedBytes: Int
    let depthAllocatedBytes: Int
    let deviceBytesBeforeRenderer: Int
    let deviceBytesAfterRenderer: Int
    let deviceBytesAfterTargets: Int
    let deviceRendererSetupDeltaBytes: Int
}

private struct DensityRun: Encodable {
    let width: Int
    let height: Int
    let logicalTargetBytesPerTier: Int
    let deviceBytesAfterWarmups: Int
    let deviceBytesAfterMeasurement: Int
    let measurements: [DensityMeasurement]
}

private func densityLayouts() -> [StreetLayout] {
    let footprint = Bounds([-48, -104], [48, 24])
    // Prefixes of a deterministic permutation spread sparse tiers around
    // the same grid. Walls already present keep their index, dimensions and color.
    let grid = (0..<64).map { i in
        let index = i * 17 % 64
        let column = index % 8
        let row = index / 8
        let distance = Float(12 + 7 * (column % 4))
        let x = column < 4 ? -distance : distance
        let z = Float(-18 - row * 10)
        return Bounds([x - 2.25, z - 2.25], [x + 2.25, z + 2.25])
    }
    return buildingCounts.map { count in
        StreetLayout(
            footprint: footprint, buildings: Array(grid.prefix(count)),
            playerStart: [0, 0], carStart: [2, -4], goal: [0, -96])
    }
}

private func verifyDensityFixtures(
    _ layouts: [StreetLayout], scene: SceneSnapshot, device: any MTLDevice
)
    throws -> [DensityFixture]
{
    var previous: Data?
    var camera: simd_float4x4?
    var fixtures = [DensityFixture]()
    for layout in layouts {
        let full = try VisibilityHarness(
            device: device, layout: layout, culling: false, width: 640, height: 360, hdr: true)
        let culled = try VisibilityHarness(
            device: device, layout: layout, culling: true, width: 640, height: 360,
            hdr: true, motionDiagnostics: true)
        let probe = try culled.renderer.makeMotionDiagnostic(width: 640, height: 360)
        _ = try full.render(scene, copy: true)
        _ = try culled.render(scene, copy: true, motion: probe)
        guard let matrix = probe.completedFrame?.currentViewProjection,
            camera == nil || camera == matrix
        else { throw DensityError.failed("density changed the camera matrix") }
        camera = matrix
        let pixels = try full.pixels()
        guard try pixels == culled.pixels(), full.renderer.visibilityStatistics == nil,
            let stats = culled.renderer.visibilityStatistics, stats.frustumUsable,
            (1...stats.total).contains(stats.submitted)
        else { throw DensityError.failed("visible fixture or instance counts") }
        let changed = previous.map { before in
            stride(from: 0, to: pixels.count, by: 8).reduce(0) { count, i in
                count + (pixels[i..<(i + 8)] == before[i..<(i + 8)] ? 0 : 1)
            }
        }
        if let last = fixtures.last {
            guard stats.total > last.totalStaticInstances,
                stats.submitted > last.staticInstancesPassingFrustum,
                let changed, changed >= 128
            else {
                throw DensityError.failed("density tier added too little visible geometry")
            }
        }
        fixtures.append(
            DensityFixture(
                buildings: layout.buildings.count, totalStaticInstances: stats.total,
                staticInstancesPassingFrustum: stats.submitted, changedPixelsFromPriorTier: changed)
        )
        previous = pixels
    }
    return fixtures
}

private func measureDensity(
    _ layouts: [StreetLayout], scene: SceneSnapshot, width: Int, height: Int,
    device: any MTLDevice
) throws -> DensityRun {
    let logical = width * height * 12  // RGBA16Float and depth32Float, without readback.
    let groupBytes = UInt64(logical * layouts.count)
    guard groupBytes <= 320 * 1024 * 1024,
        device.recommendedMaxWorkingSetSize == 0
            || groupBytes <= device.recommendedMaxWorkingSetSize / 8
    else { throw DensityError.failed("target group exceeds the bounded working set") }
    let harnesses = try layouts.map {
        try VisibilityHarness(
            device: device, layout: $0, culling: false, width: width, height: height,
            hdr: true, readbackEnabled: false)
    }
    var measured = Array(
        repeating: [(gpu: Double, cpu: Double, wall: Double, encode: Double)](),
        count: harnesses.count)
    var afterWarmups = 0
    for round in 0..<(warmups + samples) {
        if round == warmups { afterWarmups = device.currentAllocatedSize }
        for offset in harnesses.indices {
            let index = (offset + round) % harnesses.count
            let reading = try harnesses[index].render(scene, copy: false)
            guard reading.gpu.isFinite, reading.gpu > 0 else {
                throw DensityError.failed("invalid GPU timestamp")
            }
            if round >= warmups { measured[index].append(reading) }
        }
    }
    let afterMeasurement = device.currentAllocatedSize
    let measurements = try harnesses.enumerated().map { index, harness in
        DensityMeasurement(
            buildings: layouts[index].buildings.count,
            cpuEncodeMS: try DensityTiming(measured[index].map(\.encode)),
            gpuExecutionMS: try DensityTiming(measured[index].map(\.gpu)),
            serialWallMS: try DensityTiming(measured[index].map(\.wall)),
            colorAllocatedBytes: harness.color.allocatedSize,
            depthAllocatedBytes: harness.depth.allocatedSize,
            deviceBytesBeforeRenderer: harness.allocatedBeforeRenderer,
            deviceBytesAfterRenderer: harness.allocatedAfterRenderer,
            deviceBytesAfterTargets: harness.allocatedAfterTargets,
            deviceRendererSetupDeltaBytes: harness.allocatedAfterRenderer
                - harness.allocatedBeforeRenderer)
    }
    return DensityRun(
        width: width, height: height, logicalTargetBytesPerTier: logical,
        deviceBytesAfterWarmups: afterWarmups, deviceBytesAfterMeasurement: afterMeasurement,
        measurements: measurements)
}

func runStaticDensityReport(evidenceDirectory: URL? = nil) throws {
    let output = evidenceDirectory?.appendingPathComponent("static-density.json")
    if let directory = evidenceDirectory, let output {
        var isDirectory: ObjCBool = false
        guard directory.path.utf8.count <= 4096,
            FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
            isDirectory.boolValue, !FileManager.default.fileExists(atPath: output.path)
        else {
            throw DensityError.failed(
                "evidence directory must exist and contain no static-density.json")
        }
    }
    guard let device = MTLCreateSystemDefaultDevice() else {
        throw DensityError.failed("Metal unavailable")
    }
    let profile = RenderDeviceProfile(device: device)
    let process = ProcessInfo.processInfo
    let thermalBefore = String(describing: process.thermalState)
    let layouts = densityLayouts()
    guard let first = layouts.first else { throw DensityError.failed("layout") }
    let scene = StreetSimulation(layout: first).snapshot
    let fixtures = try verifyDensityFixtures(layouts, scene: scene, device: device)
    let runs = [
        try measureDensity(layouts, scene: scene, width: 1280, height: 720, device: device),
        try measureDensity(layouts, scene: scene, width: 3840, height: 2160, device: device),
    ]
    let thermalAfter = String(describing: process.thermalState)
    print(
        "Static density on \(profile.name). HDR color and depth at a fixed camera and light. Untimed camera matrices matched exactly."
    )
    print(
        "\(warmups) warmups and \(samples) serial measurements per tier, with rotating tier order.")
    for fixture in fixtures {
        print(
            "\(fixture.buildings) buildings, \(fixture.totalStaticInstances) static instances in the timed draw, "
                + "\(fixture.staticInstancesPassingFrustum) pass the separate untimed frustum control, "
                + "changed HDR pixels vs prior tier \(fixture.changedPixelsFromPriorTier.map(String.init) ?? "n/a")."
        )
    }
    for run in runs {
        print(
            "\(run.width)×\(run.height), \(run.logicalTargetBytesPerTier) logical color and depth bytes per tier."
        )
        for tier in run.measurements {
            let allocation = tier.colorAllocatedBytes + tier.depthAllocatedBytes
            print(
                "  \(tier.buildings) buildings | CPU encode p50/p95 ms \(tier.cpuEncodeMS.summary)"
                    + " | GPU \(tier.gpuExecutionMS.summary) | serial wall \(tier.serialWallMS.summary)"
                    + " | target allocation \(allocation) bytes | device setup delta \(tier.deviceRendererSetupDeltaBytes) bytes."
            )
        }
    }
    print(
        "Thermal state snapshots \(thermalBefore) → \(thermalAfter). This serial offscreen pass does not measure displayed cadence."
    )
    if let output {
        let encoder = JSONEncoder()
        let data: [String: Any] = [
            "device": profile.name, "operatingSystem": process.operatingSystemVersionString,
            "physicalMemoryBytes": process.physicalMemory,
            "recommendedWorkingSetBytes": profile.recommendedWorkingSetBytes,
            "thermalBefore": thermalBefore, "thermalAfter": thermalAfter,
            "fixedCameraVerified": true,
            "warmupsPerTier": warmups, "samplesPerTier": samples, "footprintMeters": [96, 128],
            "fixtures": try JSONSerialization.jsonObject(with: encoder.encode(fixtures)),
            "runs": try JSONSerialization.jsonObject(with: encoder.encode(runs)),
        ]
        let json = try JSONSerialization.data(
            withJSONObject: data, options: [.sortedKeys, .prettyPrinted])
        try json.write(to: output, options: .withoutOverwriting)
    }
}
