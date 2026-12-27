import AegisCore

/// A local lattice of cosine-convolved, linear RGB probes in a common world basis.
/// A caller chooses a connected lighting region and a receiver within that region.
/// Trilinear interpolation alone cannot tell that an opaque wall separates two points.
public struct DiffuseIrradianceVolume: Sendable {
    public static let nodeCountPerAxis = 2...16
    public let dimensions: SIMD3<Int>
    public let logicalCoefficientBytes: Int
    private let xAxis: Axis
    private let yAxis: Axis
    private let zAxis: Axis
    private let probes: [StreetDiffuseEnvironmentProbe]

    /// Preflight the logical SH payload before creating the probes. This excludes
    /// Swift container overhead, source images, and any caller-owned residency.
    public static func requiredCoefficientBytes(dimensions: SIMD3<Int>) -> Int? {
        guard nodeCountPerAxis.contains(dimensions.x),
              nodeCountPerAxis.contains(dimensions.y),
              nodeCountPerAxis.contains(dimensions.z) else { return nil }
        return dimensions.x * dimensions.y * dimensions.z * StreetDiffuseEnvironmentProbe.logicalUniformBytes
    }

    /// Both corners are inclusive. Supply one probe per node, with X varying
    /// fastest, then Y, then Z. Distinct nodes must be representable in metres.
    public init?(minimum: WorldPosition, maximum: WorldPosition, dimensions: SIMD3<Int>,
                 probes: [StreetDiffuseEnvironmentProbe], coefficientBudgetBytes: Int) {
        guard let bytes = Self.requiredCoefficientBytes(dimensions: dimensions),
              bytes <= coefficientBudgetBytes,
              probes.count == dimensions.x * dimensions.y * dimensions.z,
              let x = Axis(minimum.meters.x, maximum.meters.x, dimensions.x),
              let y = Axis(minimum.meters.y, maximum.meters.y, dimensions.y),
              let z = Axis(minimum.meters.z, maximum.meters.z, dimensions.z) else { return nil }
        self.dimensions = dimensions
        logicalCoefficientBytes = bytes
        xAxis = x
        yAxis = y
        zAxis = z
        // Avoid retaining a caller's potentially oversized reserved array capacity.
        self.probes = probes.withUnsafeBufferPointer { Array($0) }
    }

    /// Samples at most eight neighbours before the shader's nonnegative clamp.
    /// Outside points return nil so the caller can choose another volume or sky.
    public func sample(at receiver: WorldPosition) -> StreetDiffuseEnvironmentProbe? {
        guard let x = xAxis.interval(at: receiver.meters.x),
              let y = yAxis.interval(at: receiver.meters.y),
              let z = zAxis.interval(at: receiver.meters.z) else { return nil }
        let row = dimensions.x
        let plane = row * dimensions.y
        let start = x.lower + y.lower * row + z.lower * plane
        func samplePlane(_ offset: Int) -> StreetDiffuseEnvironmentProbe? {
            guard let bottom = probes[offset].interpolated(to: probes[offset + 1], weight: x.weight),
                  let top = probes[offset + row].interpolated(to: probes[offset + row + 1], weight: x.weight)
            else { return nil }
            return bottom.interpolated(to: top, weight: y.weight)
        }
        guard let near = samplePlane(start), let far = samplePlane(start + plane) else { return nil }
        return near.interpolated(to: far, weight: z.weight)
    }

    private struct Axis: Sendable {
        let nodes: [Double]

        init?(_ minimum: Double, _ maximum: Double, _ count: Int) {
            let span = maximum - minimum
            guard span.isFinite, span > 0 else { return nil }
            var values = [minimum]
            for i in 1..<(count - 1) {
                let value = minimum.addingProduct(span, Double(i) / Double(count - 1))
                guard value > values[i - 1], value < maximum else { return nil }
                values.append(value)
            }
            values.append(maximum)
            nodes = values
        }

        func interval(at value: Double) -> (lower: Int, weight: Float)? {
            guard value >= nodes[0],
                  let upper = nodes.dropFirst().firstIndex(where: { $0 >= value }) else { return nil }
            let lower = upper - 1
            let weight = (value - nodes[lower]) / (nodes[upper] - nodes[lower])
            return (lower, Float(weight))
        }
    }
}

public extension StreetRenderer {
    /// On the renderer owner, select one diffuse probe for subsequent encodes.
    /// Requires the existing diffuseProbe initializer option. An out-of-volume
    /// receiver or a disabled pipeline leaves the current lighting unchanged.
    @discardableResult
    func updateDiffuseProbe(from volume: DiffuseIrradianceVolume, at receiver: WorldPosition) -> Bool {
        guard let sample = volume.sample(at: receiver) else { return false }
        return updateDiffuseProbe(sample)
    }
}

public extension SceneRenderView {
    /// Returns a value copy with the caller-selected local-volume sample.
    /// Outside points return nil; this view and its current probe stay unchanged.
    func withDiffuseIrradianceProbe(from volume: DiffuseIrradianceVolume,
                                    at receiver: WorldPosition) -> SceneRenderView? {
        guard let probe = volume.sample(at: receiver)?.sceneDiffuseIrradiance else { return nil }
        return replacingDiffuseIrradianceProbe(probe)
    }

    /// Returns a value copy with two connected-region samples blended in linear
    /// coefficient space. Endpoints require only the selected volume; interior
    /// weights require both samples. Missing samples leave this view untouched.
    func withBlendedDiffuseIrradianceProbe(from volume: DiffuseIrradianceVolume,
                                           to otherVolume: DiffuseIrradianceVolume,
                                           at receiver: WorldPosition,
                                           weight: Float) -> SceneRenderView? {
        guard weight.isFinite, (0...1).contains(weight) else { return nil }
        if weight == 0 { return withDiffuseIrradianceProbe(from: volume, at: receiver) }
        if weight == 1 { return withDiffuseIrradianceProbe(from: otherVolume, at: receiver) }
        guard let first = volume.sample(at: receiver)?.sceneDiffuseIrradiance,
              let second = otherVolume.sample(at: receiver)?.sceneDiffuseIrradiance,
              let blended = first.interpolated(to: second, weight: weight) else { return nil }
        return replacingDiffuseIrradianceProbe(blended)
    }

    private func replacingDiffuseIrradianceProbe(_ probe: SceneDiffuseIrradianceProbe) -> SceneRenderView? {
        SceneRenderView(identifier: identifier, previousCameraPose: previousCameraPose,
            currentCameraPose: currentCameraPose, projection: projection, worldOrigin: worldOrigin,
            maximumAxisOffsetMeters: maximumAxisOffsetMeters, visibilityMask: visibilityMask,
            directionalLight: directionalLight, diffuseIrradianceProbe: probe)?.withSpecularResponse(specularResponse)
    }
}
