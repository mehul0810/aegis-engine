import AegisCore
import AegisMetal
import Foundation
import Metal
import simd

private struct RegisteredOverlapCapture {
    let command: any MTLCommandBuffer
    let color: any MTLBuffer
    let vectors: any MTLBuffer
}

func runRegisteredMotionOverlap() throws {
    guard let device = MTLCreateSystemDefaultDevice(), let gate = device.makeSharedEvent() else {
        throw RenderError.unavailable
    }
    let side = 128
    let positions: [SIMD3<Float>] = [[-1, 1, 0], [1, 1, 0], [1, 3, 0], [-1, 3, 0]]
    let handle = SceneMeshResourceTable.Handle(rawValue: 1)
    guard let mesh = SceneMesh(vertices: positions.map { .init(position: $0, normal: [0, 0, 1]) },
                               indices: [0, 1, 2, 0, 2, 3], linearColor: [1, 0, 0]),
          let table = SceneMeshResourceTable([.init(handle: handle, mesh: mesh)]),
          let plan = OffscreenFramePlan(width: side, height: side, maximumBufferBytes: device.maxBufferLength,
                                         budgetBytes: 1024 * 1024) else { throw RenderError.resources }
    let renderer = try StreetRenderer(device: device, color: ToneMapPass.outputFormat, meshTable: table)
    let otherRenderer = try StreetRenderer(device: device, color: ToneMapPass.outputFormat, meshTable: table)
    let diagnostic = try makeProbe(device: device, side: side, framesInFlight: 2)
    let serial = try makeProbe(device: device, side: side, framesInFlight: 1)
    let targets = try (0..<2).map { _ in try StreetOffscreenBindings.allocate(plan: plan, device: device) }
    let firstScene = try makeOverlapScene(handle: handle, x: 0)
    let laterScene = try makeOverlapScene(handle: handle, x: 0.9)
    defer { gate.signaledValue = 1 }

    func capture(_ renderer: StreetRenderer) throws -> RegisteredOverlapCapture {
        guard let command = renderer.queue.makeCommandBuffer(),
              let color = device.makeBuffer(length: side * side * 4, options: .storageModeShared),
              let vectors = device.makeBuffer(length: side * side * 16, options: .storageModeShared) else {
            throw RenderError.resources
        }
        return RegisteredOverlapCapture(command: command, color: color, vectors: vectors)
    }

    func encode(_ scene: BoxSceneSnapshot, capture: RegisteredOverlapCapture, target: StreetOffscreenBindings,
                previous: RegisteredMeshMotionDiagnostic.Frame?, probe: RegisteredMeshMotionDiagnostic,
                using renderer: StreetRenderer) throws -> RegisteredMeshMotionDiagnostic.Frame? {
        let pass = target.makeScenePass()
        pass.depthAttachment.storeAction = .store
        guard let frame = renderer.encodeRegisteredMeshMotion(snapshot: scene, pass: pass, command: capture.command,
                                                               diagnostic: probe, previous: previous) else { return nil }
        guard let copy = capture.command.makeBlitCommandEncoder() else { throw RenderError.resources }
        let origin = MTLOrigin(x: 0, y: 0, z: 0)
        let size = MTLSize(width: side, height: side, depth: 1)
        func read(_ texture: any MTLTexture, into buffer: any MTLBuffer, bytes: Int) {
            let row = bytes * side
            copy.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: origin, sourceSize: size,
                      to: buffer, destinationOffset: 0, destinationBytesPerRow: row, destinationBytesPerImage: row * side)
        }
        read(target.output, into: capture.color, bytes: 4)
        read(probe.texture, into: capture.vectors, bytes: 16)
        copy.endEncoding()
        return frame
    }

    func completed(_ frame: RegisteredOverlapCapture) throws {
        frame.command.waitUntilCompleted()
        guard frame.command.status == .completed else { throw RenderError.badCommand("Registered overlap command failed") }
    }

    func bytes(_ buffer: any MTLBuffer) -> Data { Data(bytes: buffer.contents(), count: buffer.length) }
    func historyCount(_ buffer: any MTLBuffer) -> Int {
        let values = buffer.contents().bindMemory(to: SIMD4<Float>.self, capacity: side * side)
        return UnsafeBufferPointer(start: values, count: side * side).filter { $0.w == 1 }.count
    }

    let first = try capture(renderer)
    guard let firstFrame = try encode(firstScene, capture: first, target: targets[0], previous: nil,
                                       probe: diagnostic, using: renderer) else { throw RenderError.resources }
    first.command.commit()
    try completed(first)
    let second = try capture(renderer), third = try capture(renderer)
    second.command.encodeWaitForEvent(gate, value: 1)
    guard let secondFrame = try encode(firstScene, capture: second, target: targets[1], previous: firstFrame,
                                        probe: diagnostic, using: renderer),
          try encode(laterScene, capture: third, target: targets[0], previous: secondFrame,
                     probe: diagnostic, using: renderer) == nil else {
        throw RenderError.badCommand("Registered overlap advanced past an uncommitted predecessor")
    }
    second.command.commit()
    let foreign = try capture(otherRenderer)
    guard try encode(firstScene, capture: foreign, target: targets[0], previous: secondFrame,
                     probe: diagnostic, using: otherRenderer) == nil else {
        throw RenderError.badCommand("Registered overlap accepted a second queue")
    }
    guard let thirdFrame = try encode(laterScene, capture: third, target: targets[0], previous: secondFrame,
                                       probe: diagnostic, using: renderer) else {
        throw RenderError.badCommand("Registered overlap rejected a committed predecessor")
    }
    third.command.commit()
    let excess = try capture(renderer)
    guard try encode(laterScene, capture: excess, target: targets[1], previous: thirdFrame,
                     probe: diagnostic, using: renderer) == nil else {
        throw RenderError.badCommand("Registered overlap exceeded the in-flight bound")
    }

    gate.signaledValue = 1
    try completed(second)
    try completed(third)
    let secondColor = bytes(second.color), thirdColor = bytes(third.color)
    let secondVectors = bytes(second.vectors), thirdVectors = bytes(third.vectors)
    guard secondColor != thirdColor, historyCount(second.vectors) > 1000,
          thirdVectors.allSatisfy({ $0 == 0 }) else {
        throw RenderError.badCommand("Registered overlap completed/pending controls failed")
    }

    func serialCapture(_ scene: BoxSceneSnapshot, prior: RegisteredMeshMotionDiagnostic.Frame?) throws
    -> (RegisteredOverlapCapture, RegisteredMeshMotionDiagnostic.Frame) {
        let capture = try capture(renderer)
        guard let frame = try encode(scene, capture: capture, target: targets[0], previous: prior,
                                     probe: serial, using: renderer) else { throw RenderError.resources }
        capture.command.commit()
        try completed(capture)
        return (capture, frame)
    }
    let (_, serialFirst) = try serialCapture(firstScene, prior: nil)
    let (serialSecond, _) = try serialCapture(firstScene, prior: serialFirst)
    let (serialThird, _) = try serialCapture(laterScene, prior: nil)
    guard bytes(serialSecond.color) == secondColor, bytes(serialSecond.vectors) == secondVectors,
          bytes(serialThird.color) == thirdColor, bytes(serialThird.vectors) == thirdVectors else {
        throw RenderError.badCommand("Registered overlap differs from matched serial commands")
    }

    let recovered = try capture(renderer)
    guard try encode(laterScene, capture: recovered, target: targets[1], previous: thirdFrame,
                     probe: diagnostic, using: renderer) != nil else { throw RenderError.resources }
    recovered.command.commit()
    try completed(recovered)
    guard historyCount(recovered.vectors) > 1000, bytes(recovered.color) == thirdColor,
          bytes(second.vectors) == secondVectors, bytes(third.vectors) == thirdVectors else {
        throw RenderError.badCommand("Registered overlap failed to recover history or changed an earlier readback")
    }
    print("\(device.name): mixed-motion overlap matched serial color and vectors at \(side) × \(side). "
          + "\(historyCount(second.vectors)) historical samples from a completed predecessor; zero with a pending predecessor.")
}

private func makeProbe(device: any MTLDevice, side: Int, framesInFlight: Int) throws -> RegisteredMeshMotionDiagnostic {
    try RegisteredMeshMotionDiagnostic(device: device, width: side, height: side, encoding: .unpackedReference,
                                      includeStaticProjections: true, validateStaticHistory: true,
                                      staticHistorySampling: .conservativeSubpixel, framesInFlight: framesInFlight)
}

private func makeOverlapScene(handle: SceneMeshResourceTable.Handle, x: Float) throws -> BoxSceneSnapshot {
    guard let placement = BoxSceneSnapshot.MeshPlacement(translation: [x, 0, 1], resource: handle, actorID: .init(rawValue: 1)),
          let scene = BoxSceneSnapshot(eye: [0.6, 2.5, 8], target: [0, 1, -4], boxes: [],
                                        meshPlacements: [placement]) else { throw RenderError.resources }
    return scene
}
