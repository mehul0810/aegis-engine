import AegisCore
import Foundation
import Metal
import simd

private struct DirectionalTestSet {
    let label: String
    let views: [HeldView]
    let materials: [ProbeMaterial]

    static let previous = Self(label: "previous", views: heldViews, materials: probeMaterials)
    static let heldOut = Self(
        label: "held-out",
        views: [
            HeldView(name: "cross-off-lobe", nv: 0.73, sign: 1, azimuth: 1.3),
            HeldView(name: "cross-grazing", nv: 0.13, sign: 1, azimuth: 2.8),
            HeldView(name: "grazing-away", nv: 0.16, sign: 1, azimuth: 0.42),
            HeldView(name: "mid-oblique", nv: 0.36, sign: 1, azimuth: 2.5),
        ],
        materials: [
            ProbeMaterial(label: "dielectric", metallic: 0, roughness: 0.31),
            ProbeMaterial(label: "polished metal", metallic: 1, roughness: 0.1),
            ProbeMaterial(label: "rough metal", metallic: 1, roughness: 0.62),
        ])
}

private struct DirectionalInputs {
    let fixture: ProbeFixture
    let source: any MTLTexture
    let atlas: any MTLTexture
    let lookup: any MTLTexture
    let diffuse: SIMD3<Double>

    enum Method: String, CaseIterable {
        case reference, prefiltered, directional
    }

    func draw(
        _ harness: PrefilterHarness, testSet: DirectionalTestSet, view: HeldView,
        method: Method, sampler: DirectionalProbeSampling
    ) throws -> PrefilterFrame {
        try harness.draw(
            source: source, filteredProbe: atlas, lut: lookup, diffuse: diffuse,
            view: view, useFiltered: method == .prefiltered, materials: testSet.materials,
            sampling: method == .directional ? sampler : nil)
    }
}

private struct DirectionalMeasurement: Encodable {
    let fixture: String
    let testSet: String
    let view: String
    let viewDirection: SIMD3<Double>
    let material: String
    let roughness: Double
    let cpu: SIMD3<Double>
    let convergenceError: Double
    let outcomes: [String: Outcome]

    struct Outcome: Encodable {
        let radiance: SIMD3<Double>
        let absolute: Double
        let relative: Double
        let passed: Bool

        init(value: SIMD3<Double>, cpu: SIMD3<Double>) {
            radiance = value
            absolute = probeDistance(value, cpu)
            relative = (0..<3).map { abs(value[$0] - cpu[$0]) / max(1e-6, abs(cpu[$0])) }.max() ?? 0
            passed = within(value, cpu, absolute: 0.02, relative: 0.05)
        }
    }
}

private func directionalTiming(
    _ device: any MTLDevice, inputs: DirectionalInputs,
    width: Int, height: Int
) throws -> [String: [Double]] {
    let harness = try PrefilterHarness(
        device: device, width: width, height: height,
        readback: false, includeDirectional: true)
    let set = DirectionalTestSet.heldOut
    guard
        let sampler = DirectionalProbeSampling(
            device: device, fixture: inputs.fixture,
            materials: set.materials)
    else { throw PrefilterError.failed("directional sample buffer") }
    var frames = [String: [PrefilterFrame]]()
    let methods = DirectionalInputs.Method.allCases
    for i in 0..<40 {
        let view = set.views[i % set.views.count]
        for offset in methods.indices {
            let method = methods[(i + offset) % methods.count]
            let frame = try inputs.draw(
                harness, testSet: set, view: view, method: method, sampler: sampler)
            if i >= 8 { frames[method.rawValue, default: []].append(frame) }
        }
    }
    func statistics(_ values: [Double]) throws -> [Double] {
        guard let stats = FrameStatistics(milliseconds: values) else {
            throw PrefilterError.failed("timing")
        }
        return [
            stats.medianMilliseconds, stats.p95Milliseconds, stats.p99Milliseconds,
            stats.maxMilliseconds,
        ]
    }
    var result = [String: [Double]]()
    for method in methods {
        let samples = frames[method.rawValue, default: []]
        result[method.rawValue + "GPU"] = try statistics(samples.map(\.gpuMS))
        result[method.rawValue + "CPUEncode"] = try statistics(samples.map(\.cpuMS))
        result[method.rawValue + "CPUWait"] = try statistics(samples.map(\.waitMS))
    }
    return result
}

func runDirectionalProbeReport(evidenceDirectory: URL? = nil) throws {
    let output = evidenceDirectory?.appendingPathComponent("directional-probe-manifest.json")
    if let directory = evidenceDirectory, let output {
        var isDirectory: ObjCBool = false
        guard directory.path.utf8.count <= 4096,
            FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
            isDirectory.boolValue, !FileManager.default.fileExists(atPath: output.path)
        else {
            throw PrefilterError.failed(
                "evidence directory must exist and have no directional manifest")
        }
    }
    guard let device = MTLCreateSystemDefaultDevice() else {
        throw PrefilterError.failed("Metal unavailable")
    }
    let lookup = try makeBRDFLookup(device: device)
    let profiles = makeProfiles()
    let harness = try PrefilterHarness(
        device: device, width: 384, height: 128,
        readback: true, includeDirectional: true)
    let methods = DirectionalInputs.Method.allCases
    var measurements = [DirectionalMeasurement]()
    var timingInputs: DirectionalInputs?
    let setupStart = ProcessInfo.processInfo.systemUptime
    var samplePreparationMS = 0.0
    for fixture in ProbeFixture.allCases {
        let inputs = DirectionalInputs(
            fixture: fixture, source: try makeProbe(device: device, fixture: fixture),
            atlas: try makeFilteredProbe(device: device, fixture: fixture, profiles: profiles),
            lookup: lookup, diffuse: probeDiffuseIrradiance(fixture, count: 8192))
        if fixture == .offAxis { timingInputs = inputs }
        for set in [DirectionalTestSet.previous, DirectionalTestSet.heldOut] {
            let sampleStart = ProcessInfo.processInfo.systemUptime
            guard
                let sampler = DirectionalProbeSampling(
                    device: device, fixture: fixture,
                    materials: set.materials)
            else { throw PrefilterError.failed("directional sample buffer") }
            samplePreparationMS += (ProcessInfo.processInfo.systemUptime - sampleStart) * 1000
            for view in set.views {
                let captures = try methods.map {
                    try inputs.draw(harness, testSet: set, view: view, method: $0, sampler: sampler)
                }
                for (index, material) in set.materials.enumerated() {
                    let cpu = viewOracle(fixture, material, view, count: 131_072)
                    let coarse = viewOracle(fixture, material, view, count: 32_768)
                    guard within(coarse, cpu, absolute: 0.005, relative: 0.01) else {
                        throw PrefilterError.failed(
                            "CPU reference did not converge at \(fixture.rawValue)/\(view.name)/\(material.label)"
                        )
                    }
                    let outcomes = Dictionary(
                        uniqueKeysWithValues: zip(methods, captures).map { method, frame in
                            (
                                method.rawValue,
                                DirectionalMeasurement.Outcome(
                                    value: probePixel(frame.data, material: index), cpu: cpu)
                            )
                        })
                    guard
                        outcomes.values.allSatisfy({ $0.absolute.isFinite && $0.relative.isFinite })
                    else {
                        throw PrefilterError.failed("nonfinite directional comparison")
                    }
                    measurements.append(
                        DirectionalMeasurement(
                            fixture: fixture.rawValue, testSet: set.label, view: view.name,
                            viewDirection: view.vector,
                            material: material.label, roughness: material.roughness, cpu: cpu,
                            convergenceError: probeDistance(coarse, cpu), outcomes: outcomes))
                }
            }
        }
    }
    guard let inputs = timingInputs else { throw PrefilterError.failed("timing fixture missing") }
    let qualityWallMS = (ProcessInfo.processInfo.systemUptime - setupStart) * 1000
    let timing720 = try directionalTiming(device, inputs: inputs, width: 1280, height: 720)
    let timing4K = try directionalTiming(device, inputs: inputs, width: 3840, height: 2160)
    for set in [DirectionalTestSet.previous, DirectionalTestSet.heldOut] {
        for method in methods {
            let outcomes = measurements.filter { $0.testSet == set.label }.compactMap {
                $0.outcomes[method.rawValue]
            }
            let failures = outcomes.filter { !$0.passed }.count
            print(
                "\(set.label) \(method.rawValue) misses \(failures)/\(outcomes.count), "
                    + "max absolute \(outcomes.map(\.absolute).max() ?? 0), max relative \(outcomes.map(\.relative).max() ?? 0)"
            )
        }
    }
    let misses = measurements.filter { $0.outcomes["directional"]?.passed == false }
    for m in misses {
        print("Directional quality miss at \(m.fixture)/\(m.testSet)/\(m.view)/\(m.material)")
    }
    print(
        "Device \(device.name), \(DirectionalProbeSampling.samplesPerProposal) samples per proposal, "
            + "\(DirectionalProbeSampling.logicalSampleBytes) logical sample bytes plus \(lookupBytes) shared LUT bytes."
    )
    print("1280x720 GPU/CPU p50/p95/p99/max ms \(timing720)")
    print("3840x2160 GPU/CPU p50/p95/p99/max ms \(timing4K)")
    print(
        "Directional quality \(misses.isEmpty ? "PASSED" : "FAILED") on \(measurements.count) offscreen cases."
    )
    if let output {
        let rows = try JSONSerialization.jsonObject(with: JSONEncoder().encode(measurements))
        let data: [String: Any] = [
            "device": device.name, "measurements": rows, "directionalFailures": misses.count,
            "samplesPerProposal": DirectionalProbeSampling.samplesPerProposal,
            "sampleBytes": DirectionalProbeSampling.logicalSampleBytes,
            "brdfLookupBytes": lookupBytes, "referenceImageBytes": probeBytes,
            "atlasBytes": filteredBytes,
            "samplePreparationMilliseconds": samplePreparationMS,
            "qualityWallMilliseconds": qualityWallMS,
            "timing720": timing720, "timing4K": timing4K,
        ]
        let json = try JSONSerialization.data(
            withJSONObject: data, options: [.prettyPrinted, .sortedKeys])
        try json.write(to: output, options: .withoutOverwriting)
    }
}
