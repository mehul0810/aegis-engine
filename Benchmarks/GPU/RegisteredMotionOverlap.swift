import AegisCore
import AegisMetal
import Foundation
import Metal
import simd

private struct RegisteredOverlapCapture {
    let command: any MTLCommandBuffer
    let color: any MTLBuffer
    let vectors: any MTLBuffer
    let resolved: any MTLBuffer
    let contribution: any MTLBuffer
}

func runRegisteredMotionOverlap() throws {
    guard let device = MTLCreateSystemDefaultDevice(), let gate = device.makeSharedEvent() else {
        throw RenderError.unavailable
    }
    let side = 128
    let (layout, material, table, handle) = try mixedFixture(oblique: false)
    guard let plan = OffscreenFramePlan(width: side, height: side, maximumBufferBytes: device.maxBufferLength,
                                        budgetBytes: 1024 * 1024, hdr: true) else { throw RenderError.resources }
    let renderer = try StreetRenderer(device: device, color: ToneMapPass.sceneFormat, layout: layout,
                                       frontageMaterial: material, meshTable: table)
    let otherRenderer = try StreetRenderer(device: device, color: ToneMapPass.sceneFormat, layout: layout,
                                            frontageMaterial: material, meshTable: table)
    let diagnostic = try RegisteredMeshMotionDiagnostic(device: device, width: side, height: side,
                                                        encoding: .unpackedReference, includeStaticProjections: true,
                                                        validateStaticHistory: true, staticHistorySampling: .conservativeSubpixel,
                                                        framesInFlight: 2)
    let control = try MixedTemporalHarness(device: device, layout: layout, material: material, table: table,
                                           historyPolicy: .copy)
    let resolve = try MixedTemporalResolve(device: device, width: side, height: side, policy: .rotate)
    let target = try StreetOffscreenBindings.allocate(plan: plan, device: device)
    guard let primary = target.radiance else { throw RenderError.resources }
    let raw = [primary, resolve.spareRaw]
    let scenes = try (0..<4).map { try mixedSnapshot(handle: handle, index: $0, oblique: false) }
    defer { gate.signaledValue = 1 }

    func capture(_ renderer: StreetRenderer) throws -> RegisteredOverlapCapture {
        guard let command = renderer.queue.makeCommandBuffer(),
              let color = device.makeBuffer(length: side * side * 8, options: .storageModeShared),
              let vectors = device.makeBuffer(length: side * side * 16, options: .storageModeShared),
              let resolved = device.makeBuffer(length: side * side * 8, options: .storageModeShared),
              let contribution = device.makeBuffer(length: side * side * 2, options: .storageModeShared) else {
            throw RenderError.resources
        }
        return RegisteredOverlapCapture(command: command, color: color, vectors: vectors,
                                        resolved: resolved, contribution: contribution)
    }

    func encode(index: Int, capture: RegisteredOverlapCapture, slot: Int,
                previous: RegisteredMeshMotionDiagnostic.Frame?, using renderer: StreetRenderer)
    throws -> RegisteredMeshMotionDiagnostic.Frame? {
        let shift = mixedShifts[index]
        let current = raw[slot], history = raw[1 - slot]
        let pass = target.makeScenePass()
        pass.colorAttachments[0].texture = current
        pass.depthAttachment.storeAction = .store
        guard let frame = renderer.encodeRegisteredMeshMotion(snapshot: scenes[index], pass: pass, command: capture.command,
                                                               diagnostic: diagnostic, previous: previous,
                                                               rasterShiftPixels: shift) else { return nil }
        try resolve.encodeColor(current: current, history: history, motion: diagnostic.texture, shift: shift,
                                useHistory: frame.hasPreviousFrame, command: capture.command)
        guard let copy = capture.command.makeBlitCommandEncoder() else { throw RenderError.resources }
        let origin = MTLOrigin(x: 0, y: 0, z: 0)
        let size = MTLSize(width: side, height: side, depth: 1)
        func read(_ texture: any MTLTexture, into buffer: any MTLBuffer, bytes: Int) {
            let row = bytes * side
            copy.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: origin, sourceSize: size,
                      to: buffer, destinationOffset: 0, destinationBytesPerRow: row, destinationBytesPerImage: row * side)
        }
        read(current, into: capture.color, bytes: 8)
        read(diagnostic.texture, into: capture.vectors, bytes: 16)
        read(resolve.output, into: capture.resolved, bytes: 8)
        read(resolve.contribution, into: capture.contribution, bytes: 2)
        copy.endEncoding()
        return frame
    }

    func completed(_ frame: RegisteredOverlapCapture) throws {
        frame.command.waitUntilCompleted()
        guard frame.command.status == .completed else { throw RenderError.badCommand("Registered overlap command failed") }
    }

    func bytes(_ buffer: any MTLBuffer) -> Data { Data(bytes: buffer.contents(), count: buffer.length) }
    func matches<T>(_ buffer: any MTLBuffer, _ values: [T]) -> Bool {
        values.withUnsafeBytes { bytes(buffer) == Data($0) }
    }
    func parity(_ queued: RegisteredOverlapCapture, _ serial: MixedCapture) -> Bool {
        matches(queued.color, serial.color) && matches(queued.vectors, serial.vectors)
            && matches(queued.resolved, serial.resolved) && matches(queued.contribution, serial.contribution)
    }
    func blended(_ buffer: any MTLBuffer) -> Int {
        let values = buffer.contents().bindMemory(to: UInt16.self, capacity: side * side)
        return UnsafeBufferPointer(start: values, count: side * side).filter { $0 == 1 }.count
    }

    let first = try capture(renderer)
    guard let firstFrame = try encode(index: 0, capture: first, slot: 0, previous: nil, using: renderer),
          !firstFrame.hasPreviousFrame else { throw RenderError.resources }
    first.command.commit()
    try completed(first)
    let second = try capture(renderer), third = try capture(renderer)
    second.command.encodeWaitForEvent(gate, value: 1)
    guard let secondFrame = try encode(index: 1, capture: second, slot: 1, previous: firstFrame, using: renderer),
          secondFrame.hasPreviousFrame,
          try encode(index: 2, capture: third, slot: 0, previous: secondFrame, using: renderer) == nil else {
        throw RenderError.badCommand("Registered overlap advanced past an uncommitted predecessor")
    }
    second.command.commit()
    let foreign = try capture(otherRenderer)
    guard try encode(index: 2, capture: foreign, slot: 0, previous: secondFrame, using: otherRenderer) == nil else {
        throw RenderError.badCommand("Registered overlap accepted a second queue")
    }
    guard let thirdFrame = try encode(index: 2, capture: third, slot: 0, previous: secondFrame, using: renderer),
          !thirdFrame.hasPreviousFrame else {
        throw RenderError.badCommand("Registered overlap failed to fall back without waiting")
    }
    third.command.commit()
    let excess = try capture(renderer)
    guard try encode(index: 3, capture: excess, slot: 1, previous: thirdFrame, using: renderer) == nil else {
        throw RenderError.badCommand("Registered overlap exceeded the in-flight bound")
    }

    gate.signaledValue = 1
    try completed(second)
    try completed(third)
    let count = blended(second.contribution)
    guard count > 100, bytes(second.color) != bytes(second.resolved),
          bytes(third.vectors).allSatisfy({ $0 == 0 }), blended(third.contribution) == 0,
          bytes(third.resolved) == bytes(third.color) else {
        throw RenderError.badCommand("Registered overlap completed/pending resolve controls failed")
    }

    let serialFirst = try control.draw(scenes[0], shift: mixedShifts[0], previous: nil, diagnostic: true)
    let serialSecond = try control.draw(scenes[1], shift: mixedShifts[1], previous: serialFirst.frame, diagnostic: true)
    let serialThird = try control.draw(scenes[2], shift: mixedShifts[2], previous: nil, diagnostic: true)
    guard parity(first, serialFirst), parity(second, serialSecond), parity(third, serialThird) else {
        throw RenderError.badCommand("Registered overlap differs from matched serial copy commands")
    }

    let recovered = try capture(renderer)
    guard let recoveredFrame = try encode(index: 3, capture: recovered, slot: 1, previous: thirdFrame, using: renderer),
          recoveredFrame.hasPreviousFrame else { throw RenderError.resources }
    recovered.command.commit()
    try completed(recovered)
    let serialRecovered = try control.draw(scenes[3], shift: mixedShifts[3], previous: serialThird.frame, diagnostic: true)
    guard blended(recovered.contribution) > 100, parity(recovered, serialRecovered),
          parity(second, serialSecond), parity(third, serialThird) else {
        throw RenderError.badCommand("Registered overlap failed to recover history or changed an earlier readback")
    }
    print("\(device.name): overlapping mixed motion and HDR resolve matched serial copy controls at \(side) × \(side). "
          + "\(count) contributed samples after a completed predecessor, zero while pending, \(blended(recovered.contribution)) on recovery.")
}
