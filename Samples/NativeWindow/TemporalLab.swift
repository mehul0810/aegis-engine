import AegisCore
import AegisMetal
import AegisPlatform
import Foundation
import Metal
import simd

enum TemporalLab {
    static let layout = StreetLayout(footprint: Bounds([-25, -44], [25, 16]), buildings: [Bounds([9, -12], [16, 12])],
                                     playerStart: [2, 0], carStart: [-20, 14], goal: [0, -32])
    private static let handle = SceneMeshResourceTable.Handle(rawValue: 1)

    struct WindowOptions {
        var smoke = false
        var currentOnly = false
        var frameRate = NativeStreetFrameRate.thirty
        var intervalsURL: URL?

        init(_ arguments: ArraySlice<String>) throws {
            var arguments = arguments
            var frameRateSet = false
            while let option = arguments.popFirst() {
                switch option {
                case "--window-smoke" where !smoke: smoke = true
                case "--current-only" where !currentOnly: currentOnly = true
                case "--fps" where !frameRateSet:
                    guard let token = arguments.popFirst(), let value = Int(token),
                          let rate = NativeStreetFrameRate(rawValue: value) else { throw DemoArgumentsError.usage }
                    frameRate = rate
                    frameRateSet = true
                case "--record-presentation" where intervalsURL == nil:
                    guard let path = arguments.popFirst(), !path.isEmpty, !path.hasPrefix("--"), path.utf8.count <= 4096
                    else { throw DemoArgumentsError.usage }
                    intervalsURL = URL(fileURLWithPath: path)
                default: throw DemoArgumentsError.usage
                }
            }
        }
    }

    static func material() throws -> StreetFrontageMaterial {
        var color: [UInt8] = []
        var factors: [UInt8] = []
        for y in 0..<64 {
            for x in 0..<64 {
                let value: UInt8 = (x / 4 + y / 5).isMultiple(of: 2) ? 230 : 25
                color += [value, value, value, 255]
                factors += [0, 220, 0, 255]
            }
        }
        guard let base = SceneMesh.BaseColor(width: 64, height: 64, rgba: color),
              let data = SceneMesh.LinearTexture(width: 64, height: 64, rgba: factors),
              let scale = SceneMesh.MetallicRoughness(metallic: 1, roughness: 1),
              let material = StreetFrontageMaterial(buildingIndex: 0, baseColor: base, metallicRoughnessMap: data,
                                                     factors: scale, metersPerTile: 2) else { throw RenderError.resources }
        return material
    }

    static func snapshot(position: Float) -> BoxSceneSnapshot? {
        let pan = (position + 0.68) * 0.1
        guard let mesh = BoxSceneSnapshot.MeshPlacement(translation: [6, 2.2, position],
                                                         resource: handle, actorID: .init(rawValue: 1)) else { return nil }
        return BoxSceneSnapshot(eye: [2, 2.2, pan], target: [9, 2.2, pan], boxes: [], meshPlacements: [mesh])
    }

    static func scene(temporal: Bool = true) throws -> NativeStreetScene {
        let vertices: [SIMD3<Float>] = [[0, -0.75, -0.55], [0, 0.75, -0.55], [0, 0.75, 0.55], [0, -0.75, 0.55]]
        guard let mesh = SceneMesh(vertices: vertices.map { .init(position: $0, normal: [-1, 0, 0]) },
                                   indices: [0, 1, 2, 0, 2, 3], linearColor: [1, 0, 0]),
              let table = SceneMeshResourceTable([.init(handle: handle, mesh: mesh)]),
              let initial = snapshot(position: -0.68),
              let scene = NativeStreetScene(meshTable: table, snapshot: initial, update: { previous, input in
                  if input.reset { return snapshot(position: -0.68) }
                  let old = previous.meshPlacements?.first?.translation.z ?? -0.68
                  let next = min(1.5, max(-1.5, old + input.horizontal * Float(input.elapsedSeconds) * 1.4))
                  return snapshot(position: next)
              }) else { throw RenderError.resources }
        return temporal ? try scene.enablingTemporalReference() : scene
    }

    @MainActor
    static func verify() throws -> Data {
        guard let device = MTLCreateSystemDefaultDevice(), let second = snapshot(position: -0.34) else {
            throw RenderError.unavailable
        }
        let scene = try scene()
        let renderer = try StreetRenderer(device: device, color: ToneMapPass.sceneFormat, layout: layout,
                                           frontageMaterial: material(), meshTable: scene.meshTable)
        let encoder = try NativeStreetPassEncoder(path: .linearHDRToSDR, device: device, queue: renderer.queue,
                                                   enableTemporalReference: true)
        func bindings(_ width: Int) throws -> StreetOffscreenBindings {
            guard let plan = OffscreenFramePlan(width: width, height: 128, maximumBufferBytes: device.maxBufferLength,
                                                budgetBytes: 1024 * 1024) else { throw RenderError.resources }
            return try StreetOffscreenBindings.allocate(plan: plan, device: device)
        }
        let small = try bindings(128), resized = try bindings(256)
        func draw(_ snapshot: BoxSceneSnapshot, to targets: StreetOffscreenBindings,
                  abandon: Bool = false) throws -> (paired: Bool, pixels: Data, contributed: Int) {
            guard let command = renderer.queue.makeCommandBuffer(),
                  let frame = NativeStreetFrameAttachments(pass: targets.makeScenePass(), drawableTexture: targets.output,
                                                           device: device),
                  encoder.encode(renderer: renderer, input: .explicit(snapshot), frame: frame, slot: 0,
                                 command: command, elapsed: 1 / 60) == .scene,
                  let mask = encoder.temporalContribution else { throw RenderError.resources }
            let paired = encoder.usedTemporalPreviousFrame
            if abandon {
                encoder.abandonUnsubmitted(command)
                return (paired, Data(), 0)
            }
            try targets.encodeReadback(command)
            let count = mask.width * mask.height
            guard let buffer = device.makeBuffer(length: count * 2, options: .storageModeShared),
                  let copy = command.makeBlitCommandEncoder() else { throw RenderError.resources }
            copy.copy(from: mask, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                      sourceSize: .init(width: mask.width, height: mask.height, depth: 1), to: buffer, destinationOffset: 0,
                      destinationBytesPerRow: mask.width * 2, destinationBytesPerImage: count * 2)
            copy.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            guard command.status == .completed else { throw RenderError.badCommand("Native temporal Metal command failed") }
            let values = buffer.contents().bindMemory(to: UInt16.self, capacity: count)
            let contributed = UnsafeBufferPointer(start: values, count: count).filter { $0 == 1 }.count
            return (paired, Data(bytes: targets.readback.contents(), count: targets.readback.length), contributed)
        }

        let first = try draw(scene.snapshot, to: small)
        let blended = try draw(second, to: small)
        encoder.resetTemporalHistory()
        let reset = try draw(scene.snapshot, to: small)
        let abandoned = try draw(second, to: small, abandon: true)
        let recovered = try draw(scene.snapshot, to: small)
        let newSize = try draw(scene.snapshot, to: resized)
        let pairedResize = try draw(second, to: resized)
        guard !first.paired, first.contributed == 0, blended.paired, blended.contributed > 100,
              !reset.paired, reset.contributed == 0, reset.pixels == first.pixels, abandoned.paired,
              !recovered.paired, recovered.contributed == 0, recovered.pixels == first.pixels,
              !newSize.paired, newSize.contributed == 0, pairedResize.paired, pairedResize.contributed > 100 else {
            throw RenderError.badCommand("Native temporal reset, resize, or contribution control failed")
        }
        guard let gate = device.makeSharedEvent(), let pending = renderer.queue.makeCommandBuffer(),
              let blocked = renderer.queue.makeCommandBuffer(),
              let smallFrame = NativeStreetFrameAttachments(pass: small.makeScenePass(), drawableTexture: small.output,
                                                            device: device),
              let largeFrame = NativeStreetFrameAttachments(pass: resized.makeScenePass(), drawableTexture: resized.output,
                                                            device: device) else { throw RenderError.resources }
        defer { gate.signaledValue = 1 }
        pending.encodeWaitForEvent(gate, value: 1)
        guard encoder.encode(renderer: renderer, input: .explicit(scene.snapshot), frame: smallFrame, slot: 0,
                             command: pending, elapsed: 1 / 60) == .scene else { throw RenderError.resources }
        pending.commit()
        // The first command cannot finish until the gate opens. Encode the
        // next frame on the same queue without waiting or reusing its jitter.
        guard let overlap = renderer.queue.makeCommandBuffer(),
              let overlapFrame = NativeStreetFrameAttachments(pass: small.makeScenePass(),
                  drawableTexture: small.output, device: device),
              encoder.encode(renderer: renderer, input: .explicit(scene.snapshot), frame: overlapFrame,
                  slot: 1, command: overlap, elapsed: 1 / 60) == .scene,
              !encoder.usedTemporalPreviousFrame else {
            throw RenderError.badCommand("Pending predecessor supplied temporal history")
        }
        try small.encodeReadback(overlap)
        overlap.commit()
        guard encoder.encode(renderer: renderer, input: .explicit(scene.snapshot), frame: largeFrame, slot: 1,
                             command: blocked, elapsed: 1 / 60) == .rejected else {
            throw RenderError.badCommand("Native temporal resize reused resources with pending GPU work")
        }
        encoder.abandonUnsubmitted(blocked)
        gate.signaledValue = 1
        pending.waitUntilCompleted()
        overlap.waitUntilCompleted()
        guard pending.status == .completed, overlap.status == .completed,
              Data(bytes: small.readback.contents(), count: small.readback.length) == first.pixels else {
            throw RenderError.badCommand("Pending predecessor did not restart temporal jitter")
        }
        let resumedResize = try draw(scene.snapshot, to: resized)
        guard !resumedResize.paired, resumedResize.contributed == 0, resumedResize.pixels == newSize.pixels else {
            throw RenderError.badCommand("Native temporal resize did not recover after GPU completion")
        }
        // Present an ordinary gameplay frame at the same dimensions, then
        // return to the explicit route without a caller-issued reset.
        guard let bypass = renderer.queue.makeCommandBuffer(),
              let bypassFrame = NativeStreetFrameAttachments(pass: resized.makeScenePass(),
                  drawableTexture: resized.output, device: device),
              encoder.encode(renderer: renderer, input: .gameplay(StreetSimulation(layout: layout).snapshot),
                  frame: bypassFrame, slot: 0, command: bypass, elapsed: 1 / 60) == .scene else { throw RenderError.resources }
        bypass.commit()
        bypass.waitUntilCompleted()
        guard bypass.status == .completed else { throw RenderError.resources }
        let resumed = try draw(scene.snapshot, to: resized)
        guard !resumed.paired, resumed.contributed == 0, resumed.pixels == newSize.pixels else {
            throw RenderError.badCommand("Native temporal history crossed a gameplay frame")
        }
        return try JSONSerialization.data(withJSONObject: [
            "pendingPredecessorExact": true, "gameplayBypassExact": true,
            "initialContributed": first.contributed, "pairedContributed": blended.contributed,
            "resetExact": reset.pixels == first.pixels, "abandonedExact": recovered.pixels == first.pixels,
            "resizeInitialContributed": newSize.contributed, "resizePairedContributed": pairedResize.contributed,
            "resizeWaitedForPending": true
        ], options: .sortedKeys)
    }
}
