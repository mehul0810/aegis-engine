import AegisCore
import AegisMetal
import Metal
import XCTest
import simd

final class ReliefVolumeTests: XCTestCase {
    private typealias Pixel = SIMD4<Float>
    private let count = 128 * 32

    private func queue() throws -> any MTLCommandQueue {
        guard ProcessInfo.processInfo.environment["AEGIS_TEST_RELIEF_VOLUME"] == "1",
              let queue = MTLCreateSystemDefaultDevice()?.makeCommandQueue() else {
            throw XCTSkip("Requires Metal and AEGIS_TEST_RELIEF_VOLUME=1")
        }
        return queue
    }

    private func run(_ name: String, _ queue: any MTLCommandQueue, _ output: any MTLBuffer,
                     _ encode: (any MTLCommandBuffer) -> Bool) throws -> [Pixel] {
        var times = [Double]()
        for _ in 0..<20 {
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            XCTAssertTrue(encode(command))
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            times.append((command.gpuEndTime - command.gpuStartTime) * 1000)
        }
        let p95 = times.sorted()[18]
        XCTAssertTrue(times.allSatisfy { $0 > 0 })
        XCTAssertLessThan(p95, 33.34)
        print("\(name) GPU p95 ms \(p95)")
        return Array(UnsafeBufferPointer(start: output.contents().assumingMemoryBound(to: Pixel.self), count: count))
    }

    func testBoxVolume() throws {
        let queue = try queue()
        let pass = try BoxVolumePass(queue: queue, width: 128, height: 32)
        let fog = try XCTUnwrap(SceneAtmosphere(linearHazeColor: [0.2,0.4,0.8], extinctionPerMeter: 0.25, wetness: 0))
        var data = [Pixel]()
        for i in 0..<count {
            data.append([0,0,1,Float(i % 128) / 8])
            data.append([1,0,0,4])
            data.append([0,1,0,Float(i / 128) / 31])
        }
        let rays = try XCTUnwrap(queue.device.makeBuffer(bytes: data, length: count * 48, options: .storageModeShared))
        let out = try XCTUnwrap(queue.device.makeBuffer(length: count * 16, options: .storageModeShared))
        print("Volume buffer bytes \(rays.allocatedSize + out.allocatedSize)")
        XCTAssertLessThanOrEqual(rays.allocatedSize + out.allocatedSize, 1 << 20)
        let lo: SIMD3<Float> = [-2,-2,2], hi: SIMD3<Float> = [2,2,8]
        let bad = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertFalse(pass.encode(camera: .zero, minimum: hi, maximum: lo, atmosphere: fog,
                                   enabled: true, rays: rays, output: out, command: bad))
        XCTAssertFalse(pass.encode(camera: .zero, minimum: lo, maximum: hi, atmosphere: fog,
                                   enabled: true, rays: rays, output: rays, command: bad))
        var first = [Pixel]()
        for (index, z) in [0,1,3,5,8,9,3,0].enumerated() {
            let active = index != 6
            let pixels = try run("Volume z=\(z) active=\(active)", queue, out) {
                pass.encode(camera: [0,0,Float(z)], minimum: lo, maximum: hi,
                            atmosphere: fog, enabled: active, rays: rays, output: out, command: $0)
            }
            if index == 0 { first = pixels }
            if index == 7 { XCTAssertTrue(first == pixels) }
            for i in pixels.indices {
                let depth = Double(i % 128) / 8
                let alpha = depth > 4 ? Double(i / 128) / 31 : 0
                func transmission(_ d: Double) -> Double {
                    let length = max(0, min(8.0, Double(z) + d) - Double(max(z,2)))
                    return active ? exp(-0.25 * length) : 1
                }
                let red = (1-alpha) * transmission(depth)
                let green = alpha * transmission(4)
                let haze = 1 - red - green
                let ref = Pixel(Float(red + haze * 0.2), Float(green + haze * 0.4), Float(haze * 0.8), 1)
                guard simd_reduce_max(simd_abs(pixels[i] - ref)) <= 0.0001 else {
                    return XCTFail("Volume mismatch z=\(z), i=\(i), \(pixels[i]) vs \(ref)")
                }
            }
        }
        // From z=10 the reverse ray crosses six metres. The oblique ray
        // enters at 2/0.8 and exits the side at 2/0.6. The parallel ray misses.
        let records = rays.contents().assumingMemoryBound(to: Pixel.self)
        records[0] = [0,0,-1,16]
        records[3] = [0.6,0,-0.8,16]
        records[6] = [1,0,0,16]
        let reversed = try run("Volume reverse", queue, out) {
            pass.encode(camera: [0,0,10], minimum: lo, maximum: hi, atmosphere: fog,
                        enabled: true, rays: rays, output: out, command: $0)
        }
        for (i, length) in [6.0, 2.0/0.6 - 2.0/0.8, 0.0].enumerated() {
            XCTAssertEqual(reversed[i].x, Float(0.2 + 0.8 * exp(-0.25 * length)), accuracy: 0.0001)
        }
    }

    func testRelief() throws {
        let queue = try queue()
        let h: [Float] = [0.5,0,0.25,0,0.5,0,0.25,0,0.5]
        XCTAssertThrowsError(try ReliefProfile(queue: queue, width: 128, height: 32, heights: [.nan] + Array(h.dropFirst())))
        let pass = try ReliefProfile(queue: queue, width: 128, height: 32, heights: h)
        let out = try XCTUnwrap(queue.device.makeBuffer(length: count * 16, options: .storageModeShared))
        print("Relief buffer bytes \(out.allocatedSize)")
        XCTAssertLessThanOrEqual(out.allocatedSize, 1 << 20)
        XCTAssertFalse(pass.encode(detail: .geometry, left: 0, metersPerPixel: 0, shear: 1,
                                   previousShear: 0, output: out, command: try XCTUnwrap(queue.makeCommandBuffer())))
        let seam = try run("Relief shared peak", queue, out) {
            pass.encode(detail: .geometry, left: 4.3125, metersPerPixel: 0.125, shear: 1,
                        previousShear: 0, output: out, command: $0)
        }
        for i in 0...2 {
            XCTAssertEqual(seam[i].x + seam[i].w, 4.375 + Float(i) * 0.125, accuracy: 0.0001)
        }
        XCTAssertEqual(seam[1].x, 4, accuracy: 0.0001)
        XCTAssertEqual(seam[1].w, 0.5, accuracy: 0.0001)
        XCTAssertLessThan(seam[0].x, 4)
        XCTAssertGreaterThan(seam[2].x, 4)
        for pitch: Float in [0.125,0.5] {
            let left = 4 - 64 * pitch
            var baseline = [Pixel]()
            for detail in [ReliefProfile.Detail.normal, .parallax, .geometry, .normal] {
                let pixels = try run("Relief pitch=\(pitch) \(detail)", queue, out) {
                    pass.encode(detail: detail, left: left, metersPerPixel: pitch, shear: 1,
                                previousShear: 0, output: out, command: $0)
                }
                if baseline.isEmpty { baseline = pixels }
                if detail == .normal { XCTAssertTrue(pixels == baseline) }
                var misses = 0
                for i in pixels.indices {
                    let u = Double(left) + (Double(i % 128) + 0.5) * Double(pitch)
                    let geo = detail == .geometry
                    let visible = geo ? (0.5..<8.5).contains(u) : (0.0..<8.0).contains(u)
                    let shadow = geo ? (-0.5..<7.5).contains(u) : (0.0..<8.0).contains(u)
                    var reference = Pixel(-1,0,shadow ? 1 : 0,0)
                    if visible {
                        var x = u
                        if geo {
                            // Independent bisection on x + h(x) = u.
                            var lower = 0.0, upper = 8.0
                            for _ in 0..<36 {
                                let mid = (lower + upper) / 2
                                let j = Int(mid)
                                let z = Double(h[j]) + (mid - Double(j)) * Double(h[j+1] - h[j])
                                if mid + z < u { lower = mid } else { upper = mid }
                            }
                            x = upper
                        } else if detail == .parallax {
                            let j = Int(u)
                            x = max(0, u - Double(h[j]) - (u - Double(j)) * Double(h[j+1] - h[j]))
                        }
                        let j = min(7, Int(x))
                        reference.x = Float(x)
                        reference.y = h[j+1] - h[j]
                        reference.w = geo ? Float(u - x) : 0
                    }
                    if (pixels[i].x >= 0) != (0.5..<8.5).contains(u) { misses += 1 }
                    guard simd_reduce_max(simd_abs(pixels[i] - reference)) <= 0.0001 else {
                        return XCTFail("Relief mismatch \(detail) \(u) \(pixels[i]) vs \(reference)")
                    }
                }
                XCTAssertEqual(misses, detail == .geometry ? 0 : Int(1 / pitch) * 32)
            }
        }
    }
}
