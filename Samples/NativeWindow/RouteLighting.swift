import AegisCore
import AegisMetal
import CryptoKit
import Foundation
import Metal
import QuartzCore
import simd

/// Project the route's two panels and moving actor into the existing explicit
/// street path for passes that the generic snapshot renderer doesn't expose.
@MainActor
struct RouteLighting {
    let device: any MTLDevice
    let plan: OffscreenFramePlan
    let targets: StreetOffscreenBindings
    let tone: ToneMapPass
    let scene: BoxSceneSnapshot
    let layout = StreetLayout(footprint: Bounds([-8, 120], [8, 136]), buildings: [],
                              playerStart: [0, 125], carStart: [0, 126], goal: [0, 130])

    init(device: any MTLDevice, snapshot: RenderSceneSnapshot) throws {
        self.device = device
        guard let plan = OffscreenFramePlan(width: 640, height: 360, maximumBufferBytes: device.maxBufferLength,
            budgetBytes: 8 << 20, hdr: true) else { throw RenderError.resources }
        self.plan = plan
        targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        tone = try ToneMapPass(device: device, style: .pbrNeutral(exposure: .init(stops: 0)!))
        func point(_ id: UInt64) throws -> SIMD3<Float> {
            guard let p = snapshot.instances.first(where: { $0.entityIdentifier.rawValue == id })?.currentPose.position
                .relative(to: ContinuityRoute.base, maximumAxisOffsetMeters: 32) else { throw RenderError.resources }
            return p
        }
        let panels = try (0...1).map { i -> BoxSceneSnapshot.MeshPlacement in
            guard let panel = BoxSceneSnapshot.MeshPlacement(translation: try point(UInt64(140 + i)),
                resource: .init(rawValue: UInt16(i + 1))) else { throw RenderError.resources }
            return panel
        }
        guard let player = BoxSceneSnapshot.Box(center: try point(103), size: [0.86, 1.75, 0.86],
                linearColor: [0.4, 0.24, 0.11], actorID: .init(rawValue: 103)),
              let floor = BoxSceneSnapshot.Box(center: [0, -1.35, -4], size: [18, 0.2, 12],
                linearColor: [0.54, 0.51, 0.45]),
              let scene = BoxSceneSnapshot(eye: [0, 1.5, 7.5], target: [0, 0, -5.75],
                boxes: [floor, player], meshPlacements: panels) else { throw RenderError.resources }
        self.scene = scene
    }

    func renderer(coat: Float = 1, shadow: StreetDirectionalShadow? = nil,
                  probe: StreetDiffuseEnvironmentProbe? = nil) throws -> StreetRenderer {
        var entries = try RouteInterior.meshes(alternate: true, coat: coat).enumerated().map {
            SceneMeshResourceTable.Entry(handle: .init(rawValue: UInt16($0.offset + 1)), mesh: $0.element.mesh)
        }
        let lab = try SnapshotLabScene.makeMeshes()
        entries.append(.init(handle: .init(rawValue: 3), mesh: lab[0].mesh))
        entries.append(.init(handle: .init(rawValue: 4), mesh: lab[2].mesh))
        guard let table = SceneMeshResourceTable(entries, shareIdenticalTextures: true) else { throw RenderError.resources }
        let renderer = try StreetRenderer(device: device, color: ToneMapPass.sceneFormat, layout: layout,
            directionalShadow: shadow, diffuseProbe: probe, meshTable: table)
        guard renderer.meshTextureUploads.requests == 2, renderer.meshTextureUploads.uploads == 1
        else { throw RenderError.badCommand("Trim upload sharing") }
        return renderer
    }

    func capture(_ renderer: StreetRenderer, view: BoxSceneSnapshot? = nil, stops: Float = 0,
                 presentation: RoutePresentation? = nil) async throws -> Data {
        guard let command = renderer.queue.makeCommandBuffer(), let hdr = targets.radiance,
              let exposure = ToneMapPass.Exposure(stops: stops), (-2...2).contains(stops),
              renderer.encode(snapshot: view ?? scene, aspect: 16.0 / 9, pass: targets.makeScenePass(), command: command),
              tone.encode(source: hdr, output: targets.output, command: command, exposureOverride: exposure)
        else { throw RenderError.badCommand("Route SDR capture") }
        let ticket = try await presentation?.acquire(width: targets.output.width, height: targets.output.height)
        if let ticket {
            guard let blit = command.makeBlitCommandEncoder() else { throw RenderError.resources }
            blit.copy(from: targets.output, to: ticket.drawable.texture)
            blit.copy(from: ticket.drawable.texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(),
                      sourceSize: .init(width: targets.output.width, height: targets.output.height, depth: 1),
                      to: targets.readback, destinationOffset: 0, destinationBytesPerRow: plan.readbackStride,
                      destinationBytesPerImage: plan.readbackBytes)
            blit.endEncoding()
            command.present(ticket.drawable)
        } else {
            try targets.encodeReadback(command)
        }
        command.commit()
        Self.finish(command)
        guard command.status == .completed else { throw RenderError.resources }
        if let ticket { try await presentation?.confirm(ticket) }
        return Data(bytes: targets.readback.contents(), count: plan.readbackBytes)
    }

    private static func finish(_ command: any MTLCommandBuffer) { command.waitUntilCompleted() }

    func exposure(presentation: RoutePresentation?) async throws {
        let fixed = try renderer()
        let baseline = try await capture(fixed, presentation: presentation)
        guard try await capture(fixed) == baseline, try await capture(renderer(coat: 0)) != baseline
        else { throw RenderError.badCommand("Coat or fixed exposure reference") }
        var previous = baseline
        for i in 1...8 {
            let image = try await capture(fixed, stops: Float(i) / 8, presentation: presentation)
            guard image != previous else { throw RenderError.badCommand("Unchanged exposure step") }
            previous = image
        }
        guard try await capture(fixed, presentation: presentation) == baseline else { throw RenderError.resources }
        print("Fixed SDR", SHA256.hash(data: baseline), "8 exposure steps, 2 trim requests, 1 upload")
    }
}

extension RouteLighting {
    func shadows() async throws {
        let center = scene.boxes[1].center
        guard let slices = StreetDirectionalShadow.DepthSlices(splitMeters: 13, farMeters: 32),
              let dual = StreetDirectionalShadow(center: center, radius: 10, biasMeters: 0.05,
                  filtering: .filtered, anchor: .cameraDepth(slices)),
              let fixed = StreetDirectionalShadow(center: center, radius: 10, biasMeters: 0.05, filtering: .filtered)
        else { throw RenderError.resources }
        let reference = try renderer(shadow: fixed), candidate = try renderer(shadow: dual)
        var ratios: [Double] = []
        for depth: Float in [9, 12.99, 13, 13.01, 17] {
            let eye = center + simd_normalize(SIMD3<Float>(0, 0.32, 1)) * depth
            guard let view = BoxSceneSnapshot(eye: eye, target: center, boxes: scene.boxes, meshPlacements: scene.meshPlacements),
                  let clear = BoxSceneSnapshot(eye: eye, target: center, boxes: [scene.boxes[0]], meshPlacements: scene.meshPlacements)
            else { throw RenderError.resources }
            func mask(_ renderer: StreetRenderer) async throws -> Set<Int> {
                let lit = try await capture(renderer, view: clear)
                let cast = try await capture(renderer, view: view)
                // The camera is centred on the box. Exclude the full projected
                // silhouette and compare receiver darkening to its right.
                let edge = 320 + Int(ceil(0.5 * 312 / (depth - 1)))
                var result = Set<Int>()
                for y in 180..<360 {
                    for x in edge..<640 {
                        let index = (640 * y + x) * 4
                        if Int(lit[index + 1]) - Int(cast[index + 1]) >= 8 { result.insert(index) }
                    }
                }
                return result
            }
            let a = try await mask(reference), b = try await mask(candidate)
            let overlap = a.intersection(b).count
            print("Shadow receiver", depth, a.count, b.count, overlap)
            guard min(a.count, b.count) >= 16, overlap * 2 >= max(a.count, b.count)
            else { throw RenderError.badCommand("Missing receiver shadow") }
            if abs(depth - 13) < 0.1 { ratios.append(Double(b.count) / Double(a.count)) }
        }
        guard ratios.max()! - ratios.min()! <= 0.25 else { throw RenderError.badCommand("Shadow split jump") }
    }
}

extension RouteLighting {
    func skyBlend() async throws -> Bool {
        func probe(zenith: SIMD3<Float>, ground: SIMD3<Float>) throws -> StreetDiffuseEnvironmentProbe {
            let delta: SIMD3<Float> = zenith - ground
            let sky: [SIMD3<Float>] = (0..<32).map { i in
                let weight: Float = 1 - Float(i / 8) / 3
                return ground + delta * weight
            }
            guard let probe = StreetDiffuseEnvironmentProbe(width: 8, height: 4, linearRGB: sky)
            else { throw RenderError.resources }
            return probe
        }
        let morning = try probe(zenith: [0.12, 0.26, 0.6], ground: [0.04, 0.04, 0.04])
        let sunset = try probe(zenith: [1, 0.48, 0.12], ground: [0.22, 0.12, 0.08])
        let shift: SIMD3<Float> = [4, 0, 0]
        // Use the PBR meshes for the floor and actor. The legacy procedural
        // box shader seeds its colour noise from local coordinates.
        func projected(_ offset: SIMD3<Float>) throws -> BoxSceneSnapshot {
            var panels = scene.meshPlacements?.compactMap { BoxSceneSnapshot.MeshPlacement(
                translation: $0.translation - offset, resource: $0.resource) } ?? []
            guard panels.count == 2, let floor = BoxSceneSnapshot.MeshPlacement(translation: -offset,
                resource: .init(rawValue: 3)), let actor = BoxSceneSnapshot.MeshPlacement(
                translation: scene.boxes[1].center - offset, uniformScale: 0.86, resource: .init(rawValue: 4))
            else { throw RenderError.resources }
            panels += [floor, actor]
            guard let view = BoxSceneSnapshot(eye: scene.eye - offset, target: scene.target - offset,
                                              boxes: [], meshPlacements: panels) else { throw RenderError.resources }
            return view
        }
        // Fixed street lamps are generated at absolute lab coordinates even
        // for an empty layout. Keep this projected room beyond the last lamp.
        let roomOffset: SIMD3<Float> = [0, 0, 64]
        let primary = try projected(roomOffset), rebased = try projected(roomOffset + shift)
        let renderer = try renderer(probe: morning)
        let initial = try await capture(renderer, view: primary)
        var matches = try await capture(renderer, view: rebased) == initial
        var prior = initial
        var changes: [Int] = []
        for step in 1...8 {
            let t = Float(step) / 8
            guard let current = morning.interpolated(to: sunset, weight: t),
                  renderer.updateDiffuseProbe(current) else { throw RenderError.resources }
            for axis: SIMD3<Float> in [[0, 1, 0], [0, 0, 1], [-1, 0, 0]] {
                guard let a = morning.diffuseRadiance(normal: axis), let b = sunset.diffuseRadiance(normal: axis),
                      let value = current.diffuseRadiance(normal: axis),
                      simd_distance(value, a + (b - a) * t) <= 0.00001 else { throw RenderError.resources }
            }
            let pixels = try await capture(renderer, view: primary)
            let other = try await capture(renderer, view: rebased)
            if other != pixels {
                print("Probe step", step, "changed channels", zip(other, pixels).filter { $0 != $1 }.count)
                matches = false
            }
            let delta = pixels.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                prior.withUnsafeBytes { (old: UnsafeRawBufferPointer) in
                    var sum = 0
                    for i in bytes.indices { sum += abs(Int(bytes[i]) - Int(old[i])) }
                    return sum
                }
            }
            changes.append(delta)
            prior = pixels
        }
        print("Diffuse probe deltas", changes)
        guard changes.min()! > 0, changes.max()! * 4 <= changes.reduce(0, +),
              renderer.updateDiffuseProbe(morning), try await capture(renderer, view: primary) == initial
        else { throw RenderError.badCommand("Sky fade discontinuity") }
        return matches
    }
}
