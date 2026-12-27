import AegisAssets
import AegisCore
import AegisMetal
import Metal
import XCTest

/// Opt-in experiment, no changes to the renderer's default submission policy.
final class ClusterLODTests: XCTestCase {
    private func id(_ n: Int) -> SceneRenderIdentifier { SceneRenderIdentifier(rawValue: UInt64(n))! }

    // Each metre contains ten subdivisions. Relief returns to zero at
    // every patch edge, so mixed levels have identical straight boundaries.
    private func grid(_ key: Int, metres: Int, fine: Bool, screen: Bool = false,
                      sector: Int? = nil, patch: Int = 0) throws -> SceneRenderMesh {
        let n = metres * (fine ? 10 : 1)
        var vertices = [SceneMesh.Vertex]()
        var indices = [UInt16]()
        for y in 0...n {
            for x in 0...n {
                var ridge: Float = fine && x % 10 != 0 && y % 10 != 0 && x.isMultiple(of: 2) ? 0.035 : 0
                if let sector, ridge > 0 {
                    // Shared lattice for the whole façade and its independently stored relief tiles.
                    let u = x + 10 * (patch % 4), v = y + 10 * (patch / 4)
                    ridge = Float(5 + (u * u + v * 7 + sector * 11) % 31) / 1000
                }
                let step: Float = fine ? 0.1 : 1
                let half = Float(metres) / 2
                let point = SIMD3<Float>(Float(x) * step - half, Float(y) * step - half, ridge)
                vertices.append(.init(position: point, normal: [0,0,1]))
                if x < n && y < n {
                    let i = UInt16(y * (n + 1) + x), j = i + UInt16(n + 1)
                    indices += [i, i+1, j, j, i+1, j+1]
                }
            }
        }
        let color: SIMD3<Float> = screen ? [0,0,1] : [1 - Float(sector ?? 0) * 0.09,0,0]
        return SceneRenderMesh(identifier: id(key), mesh: try XCTUnwrap(
            SceneMesh(vertices: vertices, indices: indices, linearColor: color)))
    }

    func testDenseFacadeAcrossSeamsAndMovingCover() throws { try exercise(disk: false) }
    func testStaticPackWindowAndCameraIndex() throws { try exercise(disk: true) }

    private func exercise(disk: Bool) throws {
        guard ProcessInfo.processInfo.environment["AEGIS_MEASURE_CLUSTER_LOD"] == "1",
              let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Opt-in Metal LOD comparison") }
        let targets = try SceneSnapshotRenderTargetSet(device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: 128, height: 128, allocationBudgetBytes: 1 << 20)
        let buffer = try XCTUnwrap(device.makeBuffer(length: 65536, options: .storageModeShared))
        let budget = try XCTUnwrap(SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: disk ? 49 : 17,
                                                             maximumLogicalBytes: 65536))
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let camera = SceneCameraPose(position: origin, orientation: .identity)
        let projection = try XCTUnwrap(ScenePerspectiveProjection(verticalFieldOfViewRadians: .pi / 2,
            aspectRatio: 1, nearPlaneMeters: 0.1, farPlaneMeters: 100))
        func now() -> Double { ProcessInfo.processInfo.systemUptime * 1000 }
        func renderer(_ clustered: Bool, bytes: Int = 2 << 20) throws -> SceneSnapshotRenderer {
            let metres = clustered ? 1 : 4
            let meshes = try [grid(1, metres: metres, fine: true), grid(2, metres: metres, fine: false),
                              grid(3, metres: 1, fine: false, screen: true)]
            let lod = try XCTUnwrap(SceneRenderLODGroup(identifier: id(1), levels: [
                XCTUnwrap(SceneRenderLODLevel(meshIdentifier: id(1), geometricErrorMeters: 0)),
                XCTUnwrap(SceneRenderLODLevel(meshIdentifier: id(2), geometricErrorMeters: 0.035))
            ]))
            let limits = try XCTUnwrap(SceneSnapshotRendererBudget(maximumMeshes: 3, maximumInstances: 17,
                                                                    maximumResourceBytes: bytes))
            let renderer = try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb, meshes: meshes,
                                                       budget: limits, lodGroups: [lod])
            renderer.setLODHistoryView(id(4))
            return renderer
        }
        func scene(_ clustered: Bool, _ distance: Double, _ cover: Double, _ rebase: Double,
                   omitHidden: Bool) throws -> RenderSceneSnapshot {
            let view = try XCTUnwrap(SceneRenderView(identifier: id(4), previousCameraPose: camera,
                currentCameraPose: camera, projection: projection,
                worldOrigin: XCTUnwrap(origin.offset(by: [rebase,0,0])), maximumAxisOffsetMeters: 100))
            var instances = [SceneRenderInstance]()
            func place(_ key: Int, _ mesh: Int, _ xyz: SIMD3<Double>, _ scale: SIMD3<Float> = [1,1,1]) throws {
                let pose = try XCTUnwrap(SceneRenderPose(position: XCTUnwrap(origin.offset(by: xyz)),
                    orientation: .identity, scale: scale))
                instances.append(.init(identifier: id(key), entityIdentifier: id(key), meshIdentifier: id(mesh),
                                       previousPose: pose, currentPose: pose))
            }
            try place(5, disk ? 33 : 3, [cover,0,-distance/2], [1.25,2.5,1])
            if clustered {
                // Only for this opaque, front-facing screen. Project the
                // entire patch at both depth extremes. Keep uncertain edges.
                for i in 0..<16 {
                    let x = Double(i % 4) - 1.5, y = Double(i / 4) - 1.5
                    let hidden = [distance, distance - 0.035].allSatisfy { depth in
                        let s = distance / (2 * depth)
                        return abs(x * s - cover) + s / 2 < 0.62 && (abs(y) + 0.5) * s < 1.24
                    }
                    if !omitHidden || !hidden { try place(6+i, disk ? 1 + 2 * i : 1, [x,y,-distance]) }
                }
            } else {
                try place(6, 1, [0,0,-distance])
            }
            if disk {
                for i in 0..<32 { try place(100+i, 1, [40 + Double(i),0,-distance]) }
            }
            return try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 1, views: [view],
                instances: instances, budget: budget))
        }
        func draw(_ renderer: SceneSnapshotRenderer, _ snapshot: RenderSceneSnapshot,
                  index: SceneSnapshotCameraIndex?, capture: Bool, full: Bool = false)
            throws -> (SceneSnapshotRenderStatistics, [UInt8], Double, Double) {
            let start = now()
            let frame = try renderer.beginFrame()
            defer { frame.abandon() }
            let stats = try renderer.encodeScheduled(snapshot: snapshot, viewIdentifier: id(4),
                renderTargets: targets, pass: targets.makeRenderPassDescriptor(), frame: frame,
                maximumProjectedErrorPixels: full ? nil : 0.5, cameraIndex: index)
            if capture {
                try frame.withBlitCommandEncoder { blit in
                    blit.copy(from: targets.colorTexture, sourceSlice: 0, sourceLevel: 0,
                        sourceOrigin: MTLOrigin(x: 0,y: 0,z: 0), sourceSize: MTLSize(width: 128,height: 128,depth: 1),
                        to: buffer, destinationOffset: 0, destinationBytesPerRow: 512, destinationBytesPerImage: 65536)
                }
            }
            try frame.submit()
            let cpu = now() - start
            try frame.waitUntilCompleted()
            XCTAssertEqual(frame.status, .completed)
            let gpu = (frame.gpuEndTime - frame.gpuStartTime) * 1000
            let data = capture ? Array(UnsafeBufferPointer(start: buffer.contents().assumingMemoryBound(to: UInt8.self),
                                                          count: 65536)) : []
            return (stats, data, cpu, gpu)
        }

        if disk {
            try compareWindow(device: device, scene: { try scene($0, $1, 0, 0, omitHidden: $0) },
                              draw: draw)
            return
        }
        let initial = now()
        let flat = try renderer(false)
        let flatSetup = now() - initial
        XCTAssertThrowsError(try renderer(true, bytes: 1))
        let retry = now()
        let split = try renderer(true)
        print("Facade setupMS flat=\(flatSetup) split=\(now() - retry) targetBytes=\(targets.colorTexture.allocatedSize + targets.depthTexture.allocatedSize)")
        // A sector owns its complete renderer here. Time preparation through
        // first use, including geometry generation and synchronous readback.
        for clustered in [false, true] {
            let view = try scene(clustered, 4, 0, 0, omitHidden: clustered)
            var resident = clustered ? split : flat
            let original = try draw(resident, view, index: nil, capture: true).1
            XCTAssertThrowsError(try renderer(clustered, bytes: 1))
            XCTAssertTrue(try draw(resident, view, index: nil, capture: true).1 == original)
            var elapsed = [Double]()
            for _ in 0..<4 {
                try autoreleasepool {
                    let start = now()
                    let incoming = try renderer(clustered)
                    let first = try draw(incoming, view, index: nil, capture: true)
                    elapsed.append(now() - start)
                    XCTAssertTrue(first.1 == original)
                    XCTAssertLessThanOrEqual(resident.logicalResourceByteCount + incoming.logicalResourceByteCount, 4 << 20)
                    resident = incoming
                }
            }
            print("Facade admission split=\(clustered) ms=\(elapsed) hitches=\(elapsed.filter { $0 > 33.34 }.count)")
        }

        var farImage: [UInt8]?
        var farBaseline: [UInt8]?
        var previous: SceneSnapshotCameraIndex?
        let path: [(Double, Double, Double)] = [(4,0,0),(8,0,0),(16,0,0),(16,0,8),(8,1.6,8),(4,0,0)]
        for (step, state) in path.enumerated() {
            let (d, x, shift) = state
            let whole = try scene(false,d,x,shift,omitHidden: false)
            let all = try scene(true,d,x,shift,omitHidden: false)
            let start = now()
            let parts = try scene(true,d,x,shift,omitHidden: true)
            let index = try XCTUnwrap(split.makeCameraIndex(snapshot: parts, viewIdentifier: id(4)))
            let rebuildMS = now() - start
            XCTAssertEqual(parts.instances.count, x == 0 ? 9 : 17)
            let reference = try draw(flat, whole, index: nil, capture: true, full: true).1
            let baseline = try draw(flat, whole, index: nil, capture: true)
            let unpruned = try draw(split, all, index: nil, capture: true)
            let candidate = try draw(split, parts, index: index, capture: true)
            XCTAssertTrue(candidate.0.usedCameraIndex)
            XCTAssertTrue(candidate.1 == unpruned.1)
            if let previous {
                let fallback = try draw(split, parts, index: previous, capture: true)
                XCTAssertFalse(fallback.0.usedCameraIndex)
                XCTAssertTrue(fallback.1 == candidate.1)
            }
            previous = index
            let silhouette = stride(from: 0, to: reference.count, by: 4).map { reference[$0+2] > reference[$0] }
            XCTAssertTrue(silhouette.contains(true))
            var errors = [Double]()
            for image in [baseline.1, candidate.1] {
                XCTAssertTrue(silhouette == stride(from: 0, to: image.count, by: 4).map { image[$0+2] > image[$0] })
                let error = zip(reference,image).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
                errors.append(Double(error) / Double(reference.count))
                XCTAssertLessThanOrEqual(error, reference.count * 2)
            }
            if let folder = ProcessInfo.processInfo.environment["AEGIS_CLUSTER_LOD_CAPTURE_DIR"] {
                let directory = URL(fileURLWithPath: folder, isDirectory: true)
                for (label, bytes) in [("full", reference), ("whole", baseline.1), ("split", candidate.1)] {
                    let url = directory.appendingPathComponent("lod-\(step)-\(label).bgra8")
                    try Data(bytes).write(to: url, options: .withoutOverwriting)
                }
            }
            if d == 16 {
                XCTAssertEqual(candidate.0.submittedTriangles, 18)
                if shift == 0 {
                    farImage = candidate.1
                    farBaseline = baseline.1
                } else {
                    XCTAssertTrue(candidate.1 == farImage)
                    XCTAssertTrue(baseline.1 == farBaseline)
                }
            }
            if d == 4 { XCTAssertEqual(candidate.0.submittedTriangles, 1602) }
            if d == 4 { XCTAssertEqual(baseline.0.submittedTriangles, 3202) }
            if d == 16 { XCTAssertEqual(baseline.0.submittedTriangles, 34) }
            print("Facade meanByteErrors=\(errors) distance=\(d) screen=\(x) origin=\(shift) rebuildMS=\(rebuildMS) indexBytes=\(index.logicalByteCount)")
            for clustered in [false,true] {
                let target = clustered ? split : flat
                var cpu = [Double](), gpu = [Double](), wall = [Double]()
                let stats = clustered ? candidate.0 : baseline.0
                for _ in 0..<20 {
                    let begin = now()
                    let t = try draw(target, clustered ? parts : whole, index: clustered ? index : nil, capture: false)
                    wall.append(now() - begin)
                    cpu.append(t.2)
                    gpu.append(t.3)
                }
                XCTAssertTrue(gpu.allSatisfy { $0 > 0 })
                XCTAssertLessThan(cpu.sorted()[18], 33.34)
                XCTAssertLessThan(gpu.sorted()[18], 33.34)
                print("Facade split=\(clustered) bytes=\(target.logicalResourceByteCount) draws=\(stats.drawCalls) triangles=\(stats.submittedTriangles) cpuP95=\(cpu.sorted()[18]) gpuP95=\(gpu.sorted()[18]) hitches=\(wall.filter { $0 > 33.34 }.count)")
            }
        }
    }
    private typealias Draw = (SceneSnapshotRenderer, RenderSceneSnapshot, SceneSnapshotCameraIndex?, Bool, Bool)
        throws -> (SceneSnapshotRenderStatistics, [UInt8], Double, Double)

    private func compareWindow(device: MTLDevice, scene: (Bool, Double) throws -> RenderSceneSnapshot,
                               draw: Draw) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        func path(_ sector: Int, _ split: Bool, _ patch: Int) -> URL {
            root.appendingPathComponent("\(sector)-\(split)-\(patch).bin")
        }
        func pack(_ sector: Int, _ split: Bool, _ patch: Int) throws -> Data {
            let fine = try grid(1, metres: split ? 1 : 4, fine: true, sector: sector, patch: patch)
            return try StaticMeshPack.encodeBinary(fine.mesh)
        }
        func admit(_ sector: Int, _ split: Bool, _ visible: Set<SceneRenderIdentifier>) throws -> SceneSnapshotRenderer {
            var meshes = [try grid(33, metres: 1, fine: false, screen: true)]
            var groups = [SceneRenderLODGroup]()
            for patch in 0..<(split ? 16 : 1) {
                let key = patch * 2 + 1
                guard visible.contains(id(key)) else { continue }
                let fine = try StaticMeshPack.read(from: path(sector, split, patch))
                meshes.append(SceneRenderMesh(identifier: id(key), mesh: fine))
                meshes.append(try grid(key + 1, metres: split ? 1 : 4, fine: false, sector: sector))
                groups.append(try XCTUnwrap(SceneRenderLODGroup(identifier: id(key), levels: [
                    XCTUnwrap(SceneRenderLODLevel(meshIdentifier: id(key), geometricErrorMeters: 0)),
                    XCTUnwrap(SceneRenderLODLevel(meshIdentifier: id(key + 1), geometricErrorMeters: 0.035))
                ])))
            }
            XCTAssertEqual(groups.count, split ? 8 : 1)
            let limits = try XCTUnwrap(SceneSnapshotRendererBudget(maximumMeshes: 33, maximumInstances: 49,
                                                                    maximumResourceBytes: 2 << 20))
            let renderer = try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb,
                                                      meshes: meshes, budget: limits, lodGroups: groups)
            renderer.setLODHistoryView(id(4))
            return renderer
        }
        func now() -> Double { ProcessInfo.processInfo.systemUptime * 1000 }
        var written = 0
        var totalBytes = 0
        for total in [2,4,8] {
            for sector in written..<total {
                for split in [false,true] {
                    var bytes = 0
                    for patch in 0..<(split ? 16 : 1) {
                        let data = try pack(sector, split, patch)
                        bytes += data.count
                        XCTAssertLessThanOrEqual(bytes, 2 << 20)
                        try data.write(to: path(sector, split, patch))
                    }
                    totalBytes += bytes
                }
            }
            written = total
            var references = [Int: [UInt8]]()
            for split in [false,true] {
                let near = try scene(split, 4)
                let required = Set(near.instances.map(\.meshIdentifier))
                var resident: SceneSnapshotRenderer?
                var original = [UInt8]()
                var times = [Double]()
                var peak = 0
                for sector in [0,1,0] {
                    if sector == 1 {
                        let patch = split ? 15 : 0
                        let data = try pack(sector, split, patch)
                        let url = path(sector, split, patch)
                        try Data(data.dropLast()).write(to: url)
                        XCTAssertThrowsError(try admit(sector, split, required)) { XCTAssertTrue($0 is StaticMeshPackError) }
                        XCTAssertTrue(try draw(XCTUnwrap(resident), near, nil, true, false).1 == original)
                        try data.write(to: url)
                    }
                    weak let retired = resident
                    try autoreleasepool {
                        let start = now()
                        let incoming = try admit(sector, split, required)
                        let image = try draw(incoming, near, nil, true, false).1
                        times.append(now() - start)
                        if original.isEmpty { original = image }
                        XCTAssertEqual(image == original, sector == 0)
                        peak = max(peak, (resident?.logicalResourceByteCount ?? 0) + incoming.logicalResourceByteCount)
                        resident = incoming
                    }
                    XCTAssertNil(retired)
                }
                XCTAssertLessThanOrEqual(peak, 4 << 20)
                print("Disk sectors=\(total) bothLayoutsBytes=\(totalBytes) split=\(split) peakPairBytes=\(peak) admitMS=\(times) hitches=\(times.filter { $0 > 33.34 }.count)")
                let active = try XCTUnwrap(resident)
                for distance in [4,16] {
                    let view = try scene(split, Double(distance))
                    XCTAssertEqual(Set(view.instances.map(\.meshIdentifier)), required)
                    if !split { references[distance] = try draw(active, view, nil, true, true).1 }
                    let reference = try XCTUnwrap(references[distance])
                    let start = now()
                    let index = try XCTUnwrap(active.makeCameraIndex(snapshot: view, viewIdentifier: id(4)))
                    let build = now() - start
                    XCTAssertLessThanOrEqual(index.logicalByteCount, 1 << 20)
                    let scan = try draw(active, view, nil, true, false)
                    let indexed = try draw(active, view, index, true, false)
                    XCTAssertFalse(scan.0.usedCameraIndex)
                    XCTAssertTrue(indexed.0.usedCameraIndex)
                    XCTAssertEqual(scan.0.submittedInstances, split ? 9 : 2)
                    XCTAssertEqual(indexed.0.submittedInstances, scan.0.submittedInstances)
                    XCTAssertEqual(indexed.0.drawCalls, scan.0.drawCalls)
                    XCTAssertEqual(indexed.0.submittedTriangles, scan.0.submittedTriangles)
                    XCTAssertEqual(scan.0.submittedTriangles, distance == 4 ? (split ? 1602 : 3202) : (split ? 18 : 34))
                    XCTAssertTrue(indexed.1 == scan.1)
                    func silhouette(_ bytes: [UInt8]) -> [Bool] {
                        stride(from: 0, to: bytes.count, by: 4).map { bytes[$0+2] > bytes[$0] }
                    }
                    XCTAssertTrue(silhouette(reference).contains(true))
                    XCTAssertTrue(silhouette(scan.1) == silhouette(reference))
                    let error = zip(scan.1, reference).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
                    XCTAssertLessThanOrEqual(error, reference.count * 2)
                    print("Disk distance=\(distance) meanByteError=\(Double(error)/Double(reference.count)) indexBuildMS=\(build) indexBytes=\(index.logicalByteCount) rendererBytes=\(active.logicalResourceByteCount)")
                    for useIndex in [false,true] {
                        var cpu = [Double](), gpu = [Double](), hitches = 0
                        for _ in 0..<20 {
                            let begin = now()
                            let result = try draw(active, view, useIndex ? index : nil, false, false)
                            if now() - begin > 33.34 { hitches += 1 }
                            XCTAssertEqual(result.0.usedCameraIndex, useIndex)
                            cpu.append(result.2)
                            gpu.append(result.3)
                        }
                        XCTAssertTrue(gpu.allSatisfy { $0 > 0 })
                        XCTAssertLessThan(cpu.sorted()[18], 33.34)
                        XCTAssertLessThan(gpu.sorted()[18], 33.34)
                        print("Disk sectors=\(total) split=\(split) indexed=\(useIndex) distance=\(distance) draws=\(scan.0.drawCalls) triangles=\(scan.0.submittedTriangles) cpuP95=\(cpu.sorted()[18]) gpuP95=\(gpu.sorted()[18]) hitches=\(hitches)")
                    }
                }
            }
        }
    }
}
