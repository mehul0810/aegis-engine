import AegisMetal
import Metal
import simd

/// Isolates raw-color lifetime from the serial mixed-motion producer. All GPU
/// work and each private-to-shared readback stay ordered on one tracked queue.
private final class MixedQueuedRawHistory {
    enum Rejection: Error { case invalidCommand, capacity }
    private let queue: any MTLCommandQueue
    private let resolve: MixedTemporalResolve
    private let raw: [any MTLTexture]
    private var active: [any MTLCommandBuffer] = []
    private var previous: (any MTLCommandBuffer)?
    private var writeSlot = 0

    init(queue: any MTLCommandQueue, width: Int, height: Int) throws {
        self.queue = queue
        resolve = try MixedTemporalResolve(device: queue.device, width: width, height: height, policy: .rotate)
        let info = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width,
                                                              height: height, mipmapped: false)
        info.storageMode = .private
        info.hazardTrackingMode = .tracked
        info.usage = [.renderTarget, .shaderRead]
        guard let primary = queue.device.makeTexture(descriptor: info) else { throw RenderError.resources }
        raw = [primary, resolve.spareRaw]
    }

    @discardableResult
    func submit(command: any MTLCommandBuffer, motion: any MTLTexture, rawColor: SIMD4<Float>,
                readColor: any MTLBuffer, readContribution: any MTLBuffer, cut: Bool = false) throws -> Bool {
        guard command.commandQueue === queue, command.status == .notEnqueued, command.retainedReferences else {
            throw Rejection.invalidCommand
        }
        active.removeAll { $0.status == .completed || $0.status == .error }
        guard active.count < raw.count else { throw Rejection.capacity }
        let historyReady = !cut && previous?.status == .completed
        let current = raw[writeSlot], history = raw[1 - writeSlot]
        try clearMixedTarget(current, to: rawColor, command: command)
        try resolve.encodeColor(current: current, history: history, motion: motion, shift: [0.25, 0.25],
                                useHistory: historyReady, command: command)
        guard let copy = command.makeBlitCommandEncoder() else { throw RenderError.resources }
        let size = MTLSize(width: current.width, height: current.height, depth: 1)
        func read(_ source: any MTLTexture, to target: any MTLBuffer, bytes: Int) {
            let row = bytes * size.width
            copy.copy(from: source, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                      sourceSize: size, to: target, destinationOffset: 0, destinationBytesPerRow: row,
                      destinationBytesPerImage: row * size.height)
        }
        read(resolve.output, to: readColor, bytes: 8)
        read(resolve.contribution, to: readContribution, bytes: 2)
        copy.endEncoding()
        active.append(command)
        previous = command
        writeSlot = 1 - writeSlot
        command.commit()
        return historyReady
    }
}

private func clearMixedTarget(_ texture: any MTLTexture, to color: SIMD4<Float>,
                              command: any MTLCommandBuffer) throws {
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = texture
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].storeAction = .store
    pass.colorAttachments[0].clearColor = MTLClearColorMake(Double(color.x), Double(color.y), Double(color.z), Double(color.w))
    guard let clear = command.makeRenderCommandEncoder(descriptor: pass) else { throw RenderError.resources }
    clear.endEncoding()
}

/// GPU signals force the dependent frame to remain pending until after the
/// next command has committed. Each command copies its results into unique buffers.
func runMixedTemporalOverlap() throws {
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
          let otherQueue = device.makeCommandQueue(), let gate = device.makeSharedEvent() else { throw RenderError.unavailable }
    let side = 128, count = 128 * 128
    let info = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: side, height: side, mipmapped: false)
    info.storageMode = .private
    info.hazardTrackingMode = .tracked
    info.usage = [.renderTarget, .shaderRead]
    guard let motion = device.makeTexture(descriptor: info), let initialization = queue.makeCommandBuffer() else {
        throw RenderError.resources
    }
    // This displacement selects the same checked center with a complementary X phase.
    try clearMixedTarget(motion, to: [-0.375, 0, 1, 1], command: initialization)
    initialization.commit()
    initialization.waitUntilCompleted()
    guard initialization.status == .completed else { throw RenderError.badCommand("Mixed overlap motion initialization") }
    let session = try MixedQueuedRawHistory(queue: queue, width: side, height: side)
    defer { gate.signaledValue = 1 }

    typealias Capture = (command: any MTLCommandBuffer, color: any MTLBuffer, mask: any MTLBuffer)
    func capture(_ queue: any MTLCommandQueue) throws -> Capture {
        guard let command = queue.makeCommandBuffer(),
              let color = device.makeBuffer(length: count * 8, options: .storageModeShared),
              let mask = device.makeBuffer(length: count * 2, options: .storageModeShared) else { throw RenderError.resources }
        return (command, color, mask)
    }
    func submit(_ frame: Capture, _ value: Float, cut: Bool = false) throws -> Bool {
        try session.submit(command: frame.command, motion: motion, rawColor: [value, value, value, 1],
                           readColor: frame.color, readContribution: frame.mask, cut: cut)
    }
    func check(_ frame: Capture, _ expected: Float16, contributed: Bool) throws {
        frame.command.waitUntilCompleted()
        guard frame.command.status == .completed else { throw RenderError.badCommand("Mixed overlap command failed") }
        let colors = frame.color.contents().bindMemory(to: SIMD4<Float16>.self, capacity: count)
        let mask = frame.mask.contents().bindMemory(to: UInt16.self, capacity: count)
        let target = SIMD4(expected, expected, expected, 1)
        for pixel in 0..<count {
            guard colors[pixel] == target, mask[pixel] == (contributed ? 1 : 0) else {
                throw RenderError.badCommand("Mixed overlap output or contribution mismatch at pixel \(pixel)")
            }
        }
    }

    let first = try capture(queue)
    guard try !submit(first, 0.25) else { throw RenderError.badCommand("Mixed overlap initial history") }
    try check(first, 0.25, contributed: false)
    let second = try capture(queue), third = try capture(queue)
    second.command.encodeWaitForEvent(gate, value: 1)
    guard try submit(second, 0.5), try !submit(third, 0.75) else {
        throw RenderError.badCommand("Mixed overlap did not distinguish completed and pending raw history")
    }
    let excess = try capture(queue)
    do {
        _ = try submit(excess, 1)
        throw RenderError.badCommand("Mixed overlap exceeded two pending commands")
    } catch MixedQueuedRawHistory.Rejection.capacity {}
    let foreign = try capture(otherQueue)
    do {
        _ = try submit(foreign, 1)
        throw RenderError.badCommand("Mixed overlap accepted a foreign queue")
    } catch MixedQueuedRawHistory.Rejection.invalidCommand {}

    gate.signaledValue = 1
    try check(second, 0.375, contributed: true)
    try check(third, 0.75, contributed: false)
    let recovered = try capture(queue)
    guard try submit(recovered, 0.25) else { throw RenderError.badCommand("Mixed overlap failed to recover history") }
    try check(recovered, 0.5, contributed: true)
    let cut = try capture(queue)
    guard try !submit(cut, 1, cut: true) else { throw RenderError.badCommand("Mixed overlap accepted prior color across a cut") }
    try check(cut, 1, contributed: false)
    try check(second, 0.375, contributed: true)
    try check(third, 0.75, contributed: false)
    print("\(device.name): two gated raw HDR commands, \(count) pixels per capture. Completed history blended, pending history fell back, recovery and cut passed.")
}
