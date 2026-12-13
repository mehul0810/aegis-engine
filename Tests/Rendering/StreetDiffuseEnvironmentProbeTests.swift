import AegisCore
import AegisMetal
import Foundation
import Metal
import simd
import XCTest

final class StreetDiffuseEnvironmentProbeTests: XCTestCase {
    func testRotatedProbeMatchesRotatedSurfaceNormals() throws {
        var pixels: [SIMD3<Float>] = []
        for i in 0..<512 {
            let red = Float((i * 7) % 19) / Float(19)
            let green = Float((i * 3) % 11) / Float(11)
            let blue = Float(i % 13) / Float(13)
            pixels.append(SIMD3<Float>(red, green, blue))
        }
        let original = try XCTUnwrap(StreetDiffuseEnvironmentProbe(width: 32, height: 16, linearRGB: pixels))
        let angle: Float = 0.73
        let rotated = try XCTUnwrap(original.rotatedAroundY(radians: angle))
        let c = cos(angle), s = sin(angle)
        let normals: [SIMD3<Float>] = [[1, 0, 0], [0, 1, 0], [0, 0, 1], [0.4, 0.7, -0.3], [-0.5, 0.1, 0.9]]
        for normal in normals {
            let inverse = SIMD3<Float>(c * normal.x + s * normal.z, normal.y, -s * normal.x + c * normal.z)
            let expected = try XCTUnwrap(original.diffuseRadiance(normal: inverse))
            let actual = try XCTUnwrap(rotated.diffuseRadiance(normal: normal))
            for index in 0..<3 { XCTAssertEqual(actual[index], expected[index], accuracy: 0.00001) }
        }
        XCTAssertEqual(original.rotatedAroundY(radians: 0), original)
        XCTAssertNil(original.rotatedAroundY(radians: .nan))
        XCTAssertNil(original.rotatedAroundY(radians: 100_001))
    }
    func testConstantEnvironmentIsDirectionIndependent() throws {
        let color = SIMD3<Float>(1.25, 2.0, 0.5)
        let pixels = [SIMD3<Float>](repeating: color, count: 32 * 16)
        let probe = try XCTUnwrap(StreetDiffuseEnvironmentProbe(width: 32, height: 16, linearRGB: pixels))

        XCTAssertEqual(StreetDiffuseEnvironmentProbe.logicalUniformBytes, 144)
        for normal: SIMD3<Float> in [[0, 1, 0], [0, -1, 0], [1, 0, 0], simd_normalize([0.2, -0.6, 0.77])] {
            XCTAssertEqual(try XCTUnwrap(probe.diffuseRadiance(normal: normal)).x, color.x, accuracy: 1e-6)
            XCTAssertEqual(try XCTUnwrap(probe.diffuseRadiance(normal: normal)).y, color.y, accuracy: 1e-6)
            XCTAssertEqual(try XCTUnwrap(probe.diffuseRadiance(normal: normal)).z, color.z, accuracy: 1e-6)
        }
    }

    func testInterpolatedProbeMatchesBlendingTheTexelsFirst() throws {
        let width = 16, height = 8
        let pixels = (0..<(width * height)).map { index -> SIMD3<Float> in
            let green = Float(index / width) / Float(height)
            let blue = Float(index % width) / Float(width)
            return [1, green, blue]
        }
        let reversed = Array(pixels.reversed()).map { $0 * 2 }
        let from = try XCTUnwrap(StreetDiffuseEnvironmentProbe(width: width, height: height, linearRGB: pixels))
        let to = try XCTUnwrap(StreetDiffuseEnvironmentProbe(width: width, height: height, linearRGB: reversed))
        let weight: Float = 0.25
        let mixedPixels = zip(pixels, reversed).map { $0 * (1 - weight) + $1 * weight }
        let expected = try XCTUnwrap(StreetDiffuseEnvironmentProbe(width: width, height: height,
                                                                  linearRGB: mixedPixels))
        let animated = try XCTUnwrap(from.interpolated(to: to, weight: weight))
        XCTAssertEqual(from.interpolated(to: to, weight: 0), from)
        XCTAssertEqual(from.interpolated(to: to, weight: 1), to)
        for invalid: Float in [-1, 1.1, .nan, .infinity] {
            XCTAssertNil(from.interpolated(to: to, weight: invalid))
        }
        for normal: SIMD3<Float> in [[0, 1, 0], [0, -1, 0], [1, 0, 0], [0.3, 0.2, 0.4]] {
            let actual = try XCTUnwrap(animated.diffuseRadiance(normal: normal))
            let oracle = try XCTUnwrap(expected.diffuseRadiance(normal: normal))
            for lane in 0..<3 { XCTAssertEqual(actual[lane], oracle[lane], accuracy: 0.00001) }
        }
    }

    func testRendererCopiesDiffuseCoefficientsForQueuedFrames() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        func constant(_ radiance: SIMD3<Float>) throws -> StreetDiffuseEnvironmentProbe {
            try XCTUnwrap(StreetDiffuseEnvironmentProbe(width: 8, height: 4,
                                                        linearRGB: .init(repeating: radiance, count: 32)))
        }
        let first = try constant([0.2, 0.5, 1])
        let second = try constant([1.4, 0.7, 0.1])
        let midpoint = try XCTUnwrap(first.interpolated(to: second, weight: 0.5))
        let oracle = try constant([0.8, 0.6, 0.55])
        let vertices = [SceneMesh.Vertex(position: [-0.9, -0.5, 0], normal: [0, 0, 1]),
                        SceneMesh.Vertex(position: [0.9, -0.5, 0], normal: [0, 0, 1]),
                        SceneMesh.Vertex(position: [0, 0.8, 0], normal: [0, 0, 1])]
        let factors = try XCTUnwrap(SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.7))
        let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [0.6, 0.6, 0.6],
                                           metallicRoughness: factors))
        let handle = SceneMeshResourceTable.Handle(rawValue: 1)
        let table = try XCTUnwrap(SceneMeshResourceTable([.init(handle: handle, mesh: mesh)]))
        let layout = StreetLayout(footprint: Bounds([-8, 120], [8, 136]), buildings: [],
                                  playerStart: [0, 125], carStart: [0, 126], goal: [0, 130])
        let placement = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: [0, 1, 0], resource: handle))
        let scene = try XCTUnwrap(BoxSceneSnapshot(eye: [0, 1, 4], target: [0, 1, 0],
                                                   boxes: [], meshPlacements: [placement]))
        let format = ToneMapPass.outputFormat
        let renderer = try StreetRenderer(device: device, color: format, layout: layout, diffuseProbe: first, meshTable: table)
        let firstReference = try StreetRenderer(device: device, color: format, layout: layout, diffuseProbe: first, meshTable: table)
        let middleReference = try StreetRenderer(device: device, color: format, layout: layout, diffuseProbe: oracle, meshTable: table)
        let disabled = try StreetRenderer(device: device, color: format, layout: layout, meshTable: table)

        let plan = try XCTUnwrap(OffscreenFramePlan(width: 256, height: 256, maximumBufferBytes: device.maxBufferLength,
                                                    budgetBytes: 2 * 1024 * 1024))
        func encode(_ renderer: StreetRenderer,
                    snapshot: BoxSceneSnapshot) throws -> (any MTLCommandBuffer, StreetOffscreenBindings) {
            let targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
            let command = try XCTUnwrap(renderer.queue.makeCommandBuffer())
            XCTAssertTrue(renderer.encode(snapshot: snapshot, aspect: 1, pass: targets.makeScenePass(), command: command))
            try targets.encodeReadback(command)
            return (command, targets)
        }
        func finish(_ work: (any MTLCommandBuffer, StreetOffscreenBindings)) -> Data {
            work.0.commit()
            work.0.waitUntilCompleted()
            XCTAssertEqual(work.0.status, .completed)
            return Data(bytes: work.1.readback.contents(), count: plan.readbackBytes)
        }

        let old = try encode(renderer, snapshot: scene)
        XCTAssertTrue(renderer.updateDiffuseProbe(midpoint))
        let current = try encode(renderer, snapshot: scene)
        let oldPixels = finish(old)
        let currentPixels = finish(current)
        XCTAssertNotEqual(oldPixels, currentPixels)
        XCTAssertEqual(oldPixels, finish(try encode(firstReference, snapshot: scene)))
        XCTAssertEqual(currentPixels, finish(try encode(middleReference, snapshot: scene)))

        let empty = try XCTUnwrap(BoxSceneSnapshot(eye: scene.eye, target: scene.target, boxes: [], meshPlacements: []))
        let emptyPixels = finish(try encode(disabled, snapshot: empty))
        let fallbackBefore = finish(try encode(disabled, snapshot: scene))
        XCTAssertFalse(disabled.updateDiffuseProbe(midpoint))
        let fallbackAfter = finish(try encode(disabled, snapshot: scene))
        XCTAssertEqual(fallbackBefore, fallbackAfter, "A refused probe update must preserve the baseline lighting.")
        XCTAssertNotEqual(fallbackAfter, currentPixels, "The fallback must differ from the applied probe update.")

        func changedPixels(_ first: Data, _ second: Data) -> Int {
            stride(from: 0, to: plan.readbackBytes, by: 4).reduce(into: 0) { count, offset in
                if first[offset..<(offset + 4)] != second[offset..<(offset + 4)] { count += 1 }
            }
        }
        let fallbackMeshPixels = changedPixels(fallbackAfter, emptyPixels)
        XCTAssertGreaterThan(fallbackMeshPixels, 0, "The unchanged fallback must still draw the mesh.")
        let revision = ProcessInfo.processInfo.environment["GITHUB_SHA"] ?? "local"
        print("Diffuse probe fallback fixture=diffuse-probe-update-fallback-v1 revision=\(revision) device=\(device.name) "
              + "resolution=256x256 fallbackMeshPixels=\(fallbackMeshPixels) "
              + "fallbackChangedPixels=\(changedPixels(fallbackBefore, fallbackAfter)) "
              + "enabledChangedPixels=\(changedPixels(oldPixels, currentPixels))")
    }

    func testLowOrderDiffuseAgainstIndependentSphereIntegral() throws {
        let width = 128, height = 64
        let axis = simd_normalize(SIMD3<Float>(-0.45, 0.72, 0.53))
        func radiance(_ direction: SIMD3<Float>) -> SIMD3<Float> {
            let lobe = pow(max(0, simd_dot(axis, direction)), 4)
            return [1.1 + 0.35 * direction.x + 0.2 * direction.y + 0.8 * lobe,
                    0.75 + 0.18 * direction.y + 0.3 * lobe,
                    0.5 + 0.12 * direction.z + 0.2 * lobe]
        }
        var pixels = [SIMD3<Float>](); pixels.reserveCapacity(width * height)
        for y in 0..<height {
            let theta = Float.pi * (Float(y) + 0.5) / Float(height)
            for x in 0..<width {
                let longitude = 2 * Float.pi * (Float(x) + 0.5) / Float(width) - Float.pi
                let direction = SIMD3(sin(theta) * cos(longitude), cos(theta), sin(theta) * sin(longitude))
                pixels.append(radiance(direction))
            }
        }
        let probe = try XCTUnwrap(StreetDiffuseEnvironmentProbe(width: width, height: height, linearRGB: pixels))

        let normals: [SIMD3<Float>] = [[0, 1, 0], [0, -1, 0], [1, 0, 0],
                                      simd_normalize([0.3, 0.7, -0.4]),
                                      simd_normalize([-0.5, 0.2, 0.8])]
        let sampleCount = 65_536
        for normal in normals {
            var oracle = SIMD3<Double>.zero
            for i in 0..<sampleCount {
                let z = 1 - 2 * (Double(i) + 0.5) / Double(sampleCount)
                let radius = sqrt(max(0, 1 - z * z))
                let angle = Double(i) * 2.399963229728653
                let direction = SIMD3<Float>(Float(radius * cos(angle)), Float(z), Float(radius * sin(angle)))
                let cosine = max(0, simd_dot(normal, direction))
                let sample = radiance(direction)
                oracle += SIMD3<Double>(Double(sample.x), Double(sample.y), Double(sample.z)) * Double(cosine)
            }
            oracle *= 4 * Double.pi / Double(sampleCount)
            let expected = SIMD3<Float>(Float(oracle.x / Double.pi), Float(oracle.y / Double.pi), Float(oracle.z / Double.pi))
            let actual = try XCTUnwrap(probe.diffuseRadiance(normal: normal))
            XCTAssertEqual(actual.x, expected.x, accuracy: 0.035)
            XCTAssertEqual(actual.y, expected.y, accuracy: 0.035)
            XCTAssertEqual(actual.z, expected.z, accuracy: 0.035)
        }
    }

    func testInvalidInputsAndNormalsAreRejected() {
        XCTAssertNil(StreetDiffuseEnvironmentProbe(width: 7, height: 4, linearRGB: []))
        XCTAssertNil(StreetDiffuseEnvironmentProbe(width: 8, height: 4, linearRGB: []))
        XCTAssertNil(StreetDiffuseEnvironmentProbe(width: 513, height: 4, linearRGB: []))
        XCTAssertNil(StreetDiffuseEnvironmentProbe(width: 8, height: 3, linearRGB: []))

        for value: Float in [.nan, .infinity, -.infinity, -0.01, 32.01] {
            var pixels = [SIMD3<Float>](repeating: .zero, count: 8 * 4)
            pixels[3].x = value
            XCTAssertNil(StreetDiffuseEnvironmentProbe(width: 8, height: 4, linearRGB: pixels))
        }

        let probe = StreetDiffuseEnvironmentProbe(width: 8, height: 4,
                                                  linearRGB: [SIMD3<Float>](repeating: [1, 1, 1], count: 32))!
        XCTAssertNil(probe.diffuseRadiance(normal: .zero))
        XCTAssertNil(probe.diffuseRadiance(normal: [Float.nan, 0, 1]))
    }
}
