import AegisCore
import AegisMetal
import Foundation
import Metal

private enum MeterFixture: UInt32, CaseIterable {
    case movingGrille, obliqueWindows, solidGray, black, fineGrille

    func level(column: Int, row: Int, width: Int, height: Int, shift: Int) -> Int {
        let x = (2 * column + 1) * 2048 / width
        let y = (2 * row + 1) * 2048 / height
        switch self {
        case .movingGrille:
            return abs((x + shift) % 256 - 128) < 30 ? 3 : 1
        case .obliqueWindows:
            if (x + y * 3 / 5 + shift) % 193 < 47 { return 3 }
            return y < 1500 ? 0 : 2
        case .solidGray: return 2
        case .black: return 4
        case .fineGrille:
            return abs((x + shift) % 128 - 64) < 13 ? 3 : 1
        }
    }

    private static let levels: [Float] = [0.03125, 0.0625, 0.125, 2, 0]

    func fullImageMedian(width: Int, height: Int, shift: Int) -> Float? {
        var histogram = [Int](repeating: 0, count: Self.levels.count)
        for row in 0..<height {
            for column in 0..<width {
                histogram[level(column: column, row: row, width: width, height: height, shift: shift)] += 1
            }
        }
        var count = 0
        for bucket in [4, 0, 1, 2, 3] {
            count += histogram[bucket]
            if count > (width * height - 1) / 2 {
                return bucket == 4 ? nil : Self.levels[bucket]
            }
        }
        return nil
    }

    static let source = """
        #include <metal_stdlib>
        using namespace metal;
        kernel void fixture(texture2d<half, access::write> target [[texture(0)]],
                            constant uint2& options [[buffer(0)]], uint2 id [[thread_position_in_grid]]) {
            uint2 size(target.get_width(), target.get_height());
            if (any(id >= size)) return;
            uint2 cell = (2 * id + 1) * 2048 / size;
            half value = 0;
            if (options.x == 0) {
                value = abs(int((cell.x + options.y) % 256u) - 128) < 30 ? 2.0h : 0.0625h;
            } else if (options.x == 1) {
                bool lit = (cell.x + cell.y * 3u / 5u + options.y) % 193u < 47u;
                value = lit ? 2.0h : (cell.y < 1500u ? 0.03125h : 0.125h);
            } else if (options.x == 2) {
                value = 0.125h;
            } else if (options.x == 4) {
                value = abs(int((cell.x + options.y) % 128u) - 64) < 13 ? 2.0h : 0.0625h;
            }
            target.write(half4(value, value, value, 1), id);
        }
        """
}

private struct MeterViewReport: Encodable {
    let width: Int
    let height: Int
    let centeredMaxErrorStops: Float
    let stratifiedMaxErrorStops: Float
    let denseCenteredMaxErrorStops: Float
    let centeredGrilleSpanStops: Float
    let denseCenteredFineGrilleSpanStops: Float
    let stratifiedGrilleSpanStops: Float
    let centeredMedianGPUms: Double
    let stratifiedMedianGPUms: Double
    let centeredMedianReadCPUms: Double
    let stratifiedMedianReadCPUms: Double
}

func runExposureSamplingReference() throws {
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
          let fill = try device.makeLibrary(source: MeterFixture.source, options: nil).makeFunction(name: "fixture")
    else { throw RenderError.resources }
    let pipeline = try device.makeComputePipelineState(function: fill)
    let centered = try HDRLuminanceMeter(queue: queue)
    let stratified = try HDRLuminanceMeter(queue: queue, sampling: .stratified)
    let denseCentered = try HDRLuminanceMeter(queue: queue, sampling: .denseCentered)
    let shifts = [0, 17, 41, 73, 101, 129, 171, 207]
    var reports = [MeterViewReport]()

    for (width, height) in [(1280, 720), (1279, 719), (1920, 1080), (3840, 2160)] {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: ToneMapPass.sceneFormat,
                                                                   width: width, height: height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .shaderWrite]
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw RenderError.resources }

        func draw(_ fixture: MeterFixture, shift: Int) throws {
            guard let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder()
            else { throw RenderError.resources }
            var options = SIMD2(fixture.rawValue, UInt32(shift))
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(texture, index: 0)
            encoder.setBytes(&options, length: MemoryLayout.size(ofValue: options), index: 0)
            encoder.dispatchThreads(.init(width: width, height: height, depth: 1),
                                    threadsPerThreadgroup: .init(width: 8, height: 8, depth: 1))
            encoder.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            guard command.status == .completed else { throw RenderError.resources }
        }

        func read(_ meter: HDRLuminanceMeter, expectedCount: Int) throws -> (Float?, Double, Double) {
            guard let command = queue.makeCommandBuffer(), meter.encode(source: texture, command: command)
            else { throw RenderError.resources }
            command.commit()
            command.waitUntilCompleted()
            let start = DispatchTime.now().uptimeNanoseconds
            let reading = meter.takeReading()
            let cpuMS = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            let gpuMS = (command.gpuEndTime - command.gpuStartTime) * 1000
            guard command.status == .completed, let reading,
                  reading.sampledPixels == expectedCount, reading.validPixels == expectedCount,
                  gpuMS.isFinite, gpuMS > 0 else { throw RenderError.resources }
            return (reading.medianLuminance, gpuMS, cpuMS)
        }

        var baselineError: Float = 0, candidateError: Float = 0, denseError: Float = 0
        var baselineGrille = [Float](), candidateGrille = [Float](), denseFineGrille = [Float]()
        for fixture in MeterFixture.allCases {
            for shift in (fixture == .solidGray || fixture == .black ? [0] : shifts) {
                let expected = fixture.fullImageMedian(width: width, height: height, shift: shift)
                try draw(fixture, shift: shift)
                let baseline = try read(centered, expectedCount: 256).0
                let candidate = try read(stratified, expectedCount: 1024).0
                let dense = try read(denseCentered, expectedCount: 1024).0
                if fixture == .black {
                    guard expected == nil, baseline == nil, candidate == nil, dense == nil else {
                        throw RenderError.badCommand("Black exposure control returned a median")
                    }
                    continue
                }
                guard let expected, let baseline, let candidate, let dense else { throw RenderError.resources }
                let baselineStops = log2f(0.18 / baseline)
                let candidateStops = log2f(0.18 / candidate)
                let referenceStops = log2f(0.18 / expected)
                let denseStops = log2f(0.18 / dense)
                denseError = max(denseError, abs(denseStops - referenceStops))
                if fixture == .fineGrille { denseFineGrille.append(denseStops) }
                baselineError = max(baselineError, abs(baselineStops - referenceStops))
                candidateError = max(candidateError, abs(candidateStops - referenceStops))
                if fixture == .movingGrille {
                    baselineGrille.append(baselineStops)
                    candidateGrille.append(candidateStops)
                }
            }
        }
        let baselineSpan = (baselineGrille.max() ?? 0) - (baselineGrille.min() ?? 0)
        let candidateSpan = (candidateGrille.max() ?? 0) - (candidateGrille.min() ?? 0)
        let denseSpan = (denseFineGrille.max() ?? 0) - (denseFineGrille.min() ?? 0)
        guard baselineSpan >= 4.9, denseSpan >= 4.9, candidateSpan < 0.01, candidateError < 0.01 else {
            throw RenderError.badCommand("Meter registration failed at \(width)x\(height): spans \(baselineSpan)/\(candidateSpan), error \(candidateError)")
        }

        try draw(.obliqueWindows, shift: 73)
        var baselineGPU = [Double](), candidateGPU = [Double]()
        var baselineCPU = [Double](), candidateCPU = [Double]()
        for iteration in 0..<72 {
            let baseline: (Float?, Double, Double), candidate: (Float?, Double, Double)
            if iteration.isMultiple(of: 2) {
                baseline = try read(centered, expectedCount: 256)
                candidate = try read(stratified, expectedCount: 1024)
            } else {
                candidate = try read(stratified, expectedCount: 1024)
                baseline = try read(centered, expectedCount: 256)
            }
            if iteration < 8 { continue }
            baselineGPU.append(baseline.1)
            candidateGPU.append(candidate.1)
            baselineCPU.append(baseline.2)
            candidateCPU.append(candidate.2)
        }
        guard let bg = FrameStatistics(milliseconds: baselineGPU), let cg = FrameStatistics(milliseconds: candidateGPU),
              let bc = FrameStatistics(milliseconds: baselineCPU), let cc = FrameStatistics(milliseconds: candidateCPU)
        else { throw RenderError.resources }
        reports.append(.init(width: width, height: height, centeredMaxErrorStops: baselineError,
                             stratifiedMaxErrorStops: candidateError, denseCenteredMaxErrorStops: denseError,
                             centeredGrilleSpanStops: baselineSpan, denseCenteredFineGrilleSpanStops: denseSpan,
                             stratifiedGrilleSpanStops: candidateSpan,
                             centeredMedianGPUms: bg.medianMilliseconds, stratifiedMedianGPUms: cg.medianMilliseconds,
                             centeredMedianReadCPUms: bc.medianMilliseconds, stratifiedMedianReadCPUms: cc.medianMilliseconds))
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    print(String(decoding: try encoder.encode(reports), as: UTF8.self))
}
