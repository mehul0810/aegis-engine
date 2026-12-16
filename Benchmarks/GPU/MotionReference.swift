import AegisCore
import AegisMetal
import Foundation
import Metal
import simd

private enum MotionReferenceError: Error, CustomStringConvertible {
    case failed(String)
    var description: String { switch self { case .failed(let message): "Motion reference failed: \(message)" } }
}

final class MotionHarness {
    let renderer: StreetRenderer
    let probe: StreetMotionDiagnostic?
    let colorFormat: MTLPixelFormat
    let colorBytesPerPixel: Int
    var width: Int, height: Int
    var color: any MTLTexture
    var depth: any MTLTexture
    var colorBytes: any MTLBuffer
    var motionBytes: any MTLBuffer

    init(layout: StreetLayout, diagnostic: Bool, decoration: SceneMesh? = nil, width: Int = 256, height: Int = 256,
         hdr: Bool = false, validateStaticHistory: Bool = false,
         historySampling: StreetStaticHistorySampling = .strictNearest) throws {
        colorFormat = hdr ? ToneMapPass.sceneFormat : .bgra8Unorm_srgb
        colorBytesPerPixel = hdr ? 8 : 4
        renderer = try StreetRenderer(color: colorFormat, layout: layout, decoration: decoration,
                                      enableMotionDiagnostics: diagnostic)
        probe = diagnostic ? try renderer.makeMotionDiagnostic(width: width, height: height,
                                                                validateStaticHistory: validateStaticHistory,
                                                                historySampling: historySampling) : nil
        self.width = width; self.height = height
        let targets = try Self.targets(renderer.device, width: width, height: height, format: colorFormat,
                                       colorBytesPerPixel: colorBytesPerPixel)
        color = targets.0; depth = targets.1; colorBytes = targets.2; motionBytes = targets.3
    }

    private static func targets(_ device: any MTLDevice, width: Int, height: Int, format: MTLPixelFormat,
                                colorBytesPerPixel: Int)
        throws -> (any MTLTexture, any MTLTexture, any MTLBuffer, any MTLBuffer) {
        guard width > 0, height > 0, width <= 1280, height <= 720, width.isMultiple(of: 64) else {
            throw MotionReferenceError.failed("fixture dimensions")
        }
        let c = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        c.usage = .renderTarget; c.storageMode = .private
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: StreetRenderer.depthFormat, width: width, height: height, mipmapped: false)
        d.usage = .renderTarget; d.storageMode = .private
        guard let color = device.makeTexture(descriptor: c), let depth = device.makeTexture(descriptor: d),
              let colorBytes = device.makeBuffer(length: width * height * colorBytesPerPixel, options: .storageModeShared),
              let motionBytes = device.makeBuffer(length: width * height * 16, options: .storageModeShared)
        else { throw MotionReferenceError.failed("fixture resources") }
        return (color, depth, colorBytes, motionBytes)
    }

    func resize(width: Int, height: Int, resizeProbe: Bool = true) throws {
        if resizeProbe { try probe?.resize(width: width, height: height) }
        let targets = try Self.targets(renderer.device, width: width, height: height, format: colorFormat,
                                       colorBytesPerPixel: colorBytesPerPixel)
        self.width = width; self.height = height
        color = targets.0; depth = targets.1; colorBytes = targets.2; motionBytes = targets.3
    }

    func descriptor() -> MTLRenderPassDescriptor {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = StreetRenderer.sky
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear; pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
        return pass
    }

    func encode(_ scene: SceneSnapshot, aspect: Float? = nil, useProbe: Bool = true) throws -> any MTLCommandBuffer {
        guard let command = renderer.queue.makeCommandBuffer(),
              renderer.encode(scene: scene, aspect: aspect ?? Float(width) / Float(height), pass: descriptor(),
                              command: command, motionDiagnostic: useProbe ? probe : nil) else {
            throw MotionReferenceError.failed("fixture encode")
        }
        return command
    }

    func draw(_ scene: SceneSnapshot, useProbe: Bool = true) throws -> (color: Data, motion: Data?, frame: StreetMotionFrame?) {
        let command = try encode(scene, useProbe: useProbe)
        guard let blit = command.makeBlitCommandEncoder() else { throw MotionReferenceError.failed("readback") }
        let size = MTLSize(width: width, height: height, depth: 1)
        blit.copy(from: color, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                  sourceSize: size, to: colorBytes, destinationOffset: 0,
                  destinationBytesPerRow: width * colorBytesPerPixel, destinationBytesPerImage: width * height * colorBytesPerPixel)
        if useProbe, let probe {
            blit.copy(from: probe.texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                      sourceSize: size, to: motionBytes, destinationOffset: 0,
                      destinationBytesPerRow: width * 16, destinationBytesPerImage: width * height * 16)
        }
        blit.endEncoding()
        command.commit(); command.waitUntilCompleted()
        guard command.status == .completed else { throw MotionReferenceError.failed("command completion") }
        if let probe, !probe.finishPending() { throw MotionReferenceError.failed("diagnostic completion") }
        return (Data(bytes: colorBytes.contents(), count: width * height * colorBytesPerPixel),
                useProbe && probe != nil ? Data(bytes: motionBytes.contents(), count: width * height * 16) : nil,
                useProbe ? probe?.completedFrame : nil)
    }
}

func runMotionReference(evidenceDirectory: URL? = nil) throws {
    let evidenceNames = ["initial.rgba32f", "stationary.rgba32f", "translated.rgba32f", "forward.rgba32f", "rotation.rgba32f", "actor.rgba32f",
                         "disocclusion.rgba32f", "cut.rgba32f", "resize.rgba32f", "translated-color.ppm",
                         "actor-color.ppm", "disocclusion-color.ppm", "manifest.json"]
    if let directory = evidenceDirectory {
        var isDirectory: ObjCBool = false
        guard directory.path.utf8.count <= 4096,
              FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue,
              evidenceNames.allSatisfy({ !FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) })
        else { throw MotionReferenceError.failed("evidence directory must exist and contain none of the output names") }
    }
    let layout = StreetLayout(footprint: Bounds([-25, -44], [25, 16]), buildings: [],
                              playerStart: [0, 0], carStart: [2, 0], goal: [0, -30])
    let harness = try MotionHarness(layout: layout, diagnostic: true)
    guard let probe = harness.probe else { throw MotionReferenceError.failed("diagnostic unavailable") }
    let baseline = try MotionHarness(layout: layout, diagnostic: false)
    do {
        _ = try baseline.renderer.makeMotionDiagnostic(width: 256, height: 256)
        throw MotionReferenceError.failed("diagnostic enabled on the default renderer")
    } catch StreetMotionDiagnosticError.disabled { }
    do {
        _ = try harness.renderer.makeMotionDiagnostic(width: 256, height: 256)
        throw MotionReferenceError.failed("second diagnostic accepted")
    } catch StreetMotionDiagnosticError.alreadyCreated { }
    let sizingRenderer = try StreetRenderer(color: .bgra8Unorm_srgb, layout: layout, enableMotionDiagnostics: true)
    do {
        _ = try sizingRenderer.makeMotionDiagnostic(width: 4097, height: 1)
        throw MotionReferenceError.failed("oversized diagnostic accepted")
    } catch StreetMotionDiagnosticError.invalidSize { }
    var scene = StreetSimulation(layout: layout).snapshot
    func component(_ bytes: Data, _ pixel: Int, _ channel: Int) -> Float {
        let i = pixel * 16 + channel * 4
        let bits = UInt32(bytes[i]) | UInt32(bytes[i+1]) << 8 | UInt32(bytes[i+2]) << 16 | UInt32(bytes[i+3]) << 24
        return Float(bitPattern: bits)
    }
    func assertInvalid(_ bytes: Data, _ label: String) throws {
        guard bytes.allSatisfy({ $0 == 0 }) else { throw MotionReferenceError.failed("\(label) was not fully invalid") }
    }
    let first = try harness.draw(scene)
    guard first.frame?.status == .noPrevious(.initial), let firstMotion = first.motion else {
        throw MotionReferenceError.failed("initial status")
    }
    try assertInvalid(firstMotion, "initial frame")
    let still = try harness.draw(scene)
    let reference = try baseline.draw(scene)
    guard still.color == reference.color, still.frame?.status == .paired, let stillMotion = still.motion else {
        throw MotionReferenceError.failed("default color or stationary pair")
    }
    var staticPixels = 0, maximumStill: Float = 0
    for i in 0..<(256 * 256) {
        let x = component(stillMotion, i, 0), y = component(stillMotion, i, 1)
        let valid = component(stillMotion, i, 2), history = component(stillMotion, i, 3)
        guard x.isFinite, y.isFinite, valid == 0 || valid == 1, history == 0 else {
            throw MotionReferenceError.failed("invalid stationary channel")
        }
        if valid == 1 { staticPixels += 1; maximumStill = max(maximumStill, abs(x), abs(y)) }
        else if x != 0 || y != 0 { throw MotionReferenceError.failed("unsupported pixel emitted a vector") }
    }
    guard staticPixels > 100, maximumStill < 0.005 else {
        throw MotionReferenceError.failed("stationary static vectors: \(staticPixels), \(maximumStill)")
    }
    print("Stationary static vectors: \(staticPixels) available pixels, max absolute component \(maximumStill); history-valid channel always zero.")
    let hdrDiagnostic = try MotionHarness(layout: layout, diagnostic: true, hdr: true)
    let hdrBaseline = try MotionHarness(layout: layout, diagnostic: false, hdr: true)
    _ = try hdrDiagnostic.draw(scene)
    let hdrWithMotion = try hdrDiagnostic.draw(scene), hdrWithoutMotion = try hdrBaseline.draw(scene)
    guard hdrWithMotion.color == hdrWithoutMotion.color, hdrWithMotion.frame?.status == .paired else {
        throw MotionReferenceError.failed("HDR main color changed with motion diagnostic")
    }
    print("Main SDR and raw HDR colors match diagnostic-off controls byte-for-byte.")

    scene.player.position.x += 0.5
    let moved = try harness.draw(scene)
    guard let motion = moved.motion, let frame = moved.frame, frame.status == .paired,
          let previous = frame.previousViewProjection else { throw MotionReferenceError.failed("translated pair") }
    func groundComparison(_ motion: Data, _ frame: StreetMotionFrame) throws -> (count: Int, error: Float, positiveX: Int, positiveY: Int) {
        guard frame.status == .paired, let previous = frame.previousViewProjection else { throw MotionReferenceError.failed("unpaired reference") }
        let inverse = simd_inverse(frame.currentViewProjection)
        var compared = 0, maximumError: Float = 0, positiveX = 0, positiveY = 0
        for z: Float in [-6, -9, -13, -18] { for x: Float in [-6, -4, 4, 6] {
            let projected = frame.currentViewProjection * SIMD4<Float>(x, 0.035, z, 1)
            guard projected.w > 0 else { continue }
            let px = Int((projected.x / projected.w * 0.5 + 0.5) * 256)
            let py = Int((0.5 - projected.y / projected.w * 0.5) * 256)
            guard (0..<256).contains(px), (0..<256).contains(py) else { continue }
            let i = py * 256 + px
            guard component(motion, i, 2) == 1 else { continue }
            let ndc = SIMD2<Float>((Float(px) + 0.5) / 256 * 2 - 1, 1 - (Float(py) + 0.5) / 256 * 2)
            let nearH = inverse * SIMD4<Float>(ndc.x, ndc.y, 0, 1)
            let farH = inverse * SIMD4<Float>(ndc.x, ndc.y, 1, 1)
            let a = SIMD3(nearH.x, nearH.y, nearH.z) / nearH.w
            let b = SIMD3(farH.x, farH.y, farH.z) / farH.w
            let world = a + (b - a) * ((0.035 - a.y) / (b.y - a.y))
            let old = previous * SIMD4(world, 1)
            guard old.w > 0 else { continue }
            let oldPixel = SIMD2<Float>((old.x / old.w * 0.5 + 0.5) * 256, (0.5 - old.y / old.w * 0.5) * 256)
            let expected = oldPixel - SIMD2<Float>(Float(px) + 0.5, Float(py) + 0.5)
            let observed = SIMD2<Float>(component(motion, i, 0), component(motion, i, 1))
            maximumError = max(maximumError, abs(expected.x - observed.x), abs(expected.y - observed.y))
            if observed.x > 0 { positiveX += 1 }
            if observed.y > 0 { positiveY += 1 }
            compared += 1
        }}
        return (compared, maximumError, positiveX, positiveY)
    }
    let horizontal = try groundComparison(motion, frame)
    guard horizontal.count >= 4, horizontal.error < 0.03, horizontal.positiveX == horizontal.count else {
        throw MotionReferenceError.failed("horizontal translation reference: \(horizontal)")
    }
    print("Lateral camera: \(horizontal.count) road samples match independent reprojection, max error \(horizontal.error) px; horizontal sign correct.")
    scene.player.position.x -= 0.5
    _ = try harness.draw(scene)
    scene.player.position.y += 0.5
    let forward = try harness.draw(scene)
    guard let forwardMotion = forward.motion, let forwardFrame = forward.frame else { throw MotionReferenceError.failed("forward motion") }
    let forwardResult = try groundComparison(forwardMotion, forwardFrame)
    guard forwardResult.count >= 4, forwardResult.error < 0.03, forwardResult.positiveY == forwardResult.count else {
        throw MotionReferenceError.failed("forward translation reference: \(forwardResult)")
    }
    print("Depth camera translation: \(forwardResult.count) samples, max error \(forwardResult.error) px; vertical sign correct.")
    scene.player.position.y -= 0.5
    _ = try harness.draw(scene)
    scene.player.heading = 0.15
    let rotated = try harness.draw(scene)
    guard let rotationMotion = rotated.motion, let rotationFrame = rotated.frame else { throw MotionReferenceError.failed("rotation motion") }
    let rotationResult = try groundComparison(rotationMotion, rotationFrame)
    guard rotationResult.count >= 4, rotationResult.error < 0.03 else { throw MotionReferenceError.failed("rotation reference: \(rotationResult)") }
    print("Rotated camera: \(rotationResult.count) samples, max error \(rotationResult.error) px.")
    scene.player.heading = 0

    // A changed car silhouette must write unsupported, not camera-only motion.
    var absent = scene; absent.car.position = [0, 100]
    _ = try harness.draw(absent)
    let noCar = try harness.draw(absent)
    let withCar = try harness.draw(scene)
    guard let actorMotion = withCar.motion else { throw MotionReferenceError.failed("actor motion") }
    var actorPixels = 0, actorLeaks = 0
    for i in 0..<(256 * 256) where noCar.color[i*4..<i*4+4] != withCar.color[i*4..<i*4+4] {
        actorPixels += 1
        if component(actorMotion, i, 2) != 0 || component(actorMotion, i, 3) != 0 {
            actorLeaks += 1
            if actorLeaks <= 5 { print("Actor mask mismatch at \(i % 256),\(i / 256): \(component(actorMotion, i, 2))/\(component(actorMotion, i, 3)).") }
        }
    }
    guard actorPixels > 20, actorLeaks == 0 else {
        throw MotionReferenceError.failed("actor control: \(actorPixels) changed pixels, \(actorLeaks) mask mismatches")
    }
    print("Unsupported moving actor: \(actorPixels) changed silhouette pixels marked invalid.")
    let revealed = try harness.draw(absent)
    guard let revealedMotion = revealed.motion else { throw MotionReferenceError.failed("disocclusion motion") }
    var revealedStatic = 0
    for i in 0..<(256 * 256) where withCar.color[i*4..<i*4+4] != revealed.color[i*4..<i*4+4] {
        guard component(revealedMotion, i, 3) == 0 else { throw MotionReferenceError.failed("disocclusion claimed reusable history") }
        if component(revealedMotion, i, 2) == 1 { revealedStatic += 1 }
    }
    guard revealedStatic > 20 else { throw MotionReferenceError.failed("disocclusion control lacks revealed static pixels") }
    print("Disocclusion: \(revealedStatic) newly revealed static-vector pixels keep temporal history invalid.")

    let normal: SIMD3<Float> = [0, 0, 1]
    let vertices = [SceneMesh.Vertex(position: [-4, 0.2, -7], normal: normal),
                    SceneMesh.Vertex(position: [-2, 0.2, -7], normal: normal),
                    SceneMesh.Vertex(position: [-2, 2.5, -7], normal: normal),
                    SceneMesh.Vertex(position: [-4, 2.5, -7], normal: normal)]
    guard let mesh = SceneMesh(vertices: vertices, indices: [0, 1, 2, 0, 2, 3], linearColor: [0.9, 0.15, 0.05]) else {
        throw MotionReferenceError.failed("decorative fixture")
    }
    let decorated = try MotionHarness(layout: layout, diagnostic: true, decoration: mesh)
    let undecorated = try MotionHarness(layout: layout, diagnostic: true)
    _ = try decorated.draw(scene); _ = try undecorated.draw(scene)
    let decorationFrame = try decorated.draw(scene), plainFrame = try undecorated.draw(scene)
    guard let decorationMotion = decorationFrame.motion else { throw MotionReferenceError.failed("decoration motion") }
    var decorationPixels = 0
    for i in 0..<(256 * 256) where decorationFrame.color[i*4..<i*4+4] != plainFrame.color[i*4..<i*4+4] {
        decorationPixels += 1
        guard component(decorationMotion, i, 2) == 0, component(decorationMotion, i, 3) == 0 else {
            throw MotionReferenceError.failed("unsupported decoration supplied a static or temporal mask")
        }
    }
    guard decorationPixels > 20 else { throw MotionReferenceError.failed("decoration control lacks visible pixels") }
    print("Unsupported decorative mesh: \(decorationPixels) changed pixels marked invalid.")

    probe.cameraCut()
    let cut = try harness.draw(scene)
    guard cut.frame?.status == .noPrevious(.cameraCut), let cutMotion = cut.motion else { throw MotionReferenceError.failed("cut status") }
    try assertInvalid(cutMotion, "cut frame")
    _ = try harness.draw(scene)
    harness.renderer.resetCamera()
    let reset = try harness.draw(scene)
    guard reset.frame?.status == .noPrevious(.cameraReset), let resetMotion = reset.motion else { throw MotionReferenceError.failed("reset status") }
    try assertInvalid(resetMotion, "reset frame")
    let untracked = try harness.encode(scene, useProbe: false)
    guard probe.hasPendingFrame, let whileUntracked = harness.renderer.queue.makeCommandBuffer(),
          !harness.renderer.encode(scene: scene, aspect: 1, pass: harness.descriptor(), command: whileUntracked,
                                   motionDiagnostic: probe) else { throw MotionReferenceError.failed("untracked frame was not serialized") }
    untracked.commit(); untracked.waitUntilCompleted()
    guard untracked.status == .completed, probe.finishPending(), probe.completedFrame == nil else {
        throw MotionReferenceError.failed("untracked frame completion")
    }
    let skipped = try harness.draw(scene)
    guard skipped.frame?.status == .noPrevious(.skippedFrame), let skippedMotion = skipped.motion else { throw MotionReferenceError.failed("skipped status") }
    try assertInvalid(skippedMotion, "skipped frame")

    let pending = try harness.encode(scene)
    do {
        try probe.resize(width: 128, height: 128)
        throw MotionReferenceError.failed("resize accepted while pending")
    } catch StreetMotionDiagnosticError.pending { }
    guard probe.hasPendingFrame, !probe.finishPending(),
          let second = harness.renderer.queue.makeCommandBuffer(),
          !harness.renderer.encode(scene: scene, aspect: 1, pass: harness.descriptor(), command: second,
                                   motionDiagnostic: probe),
          let plain = harness.renderer.queue.makeCommandBuffer(),
          !harness.renderer.encode(scene: scene, aspect: 1, pass: harness.descriptor(), command: plain)
    else { throw MotionReferenceError.failed("pending submission") }
    harness.renderer.resetCamera()
    pending.commit(); pending.waitUntilCompleted()
    guard pending.status == .completed, !probe.finishPending(), probe.completedFrame == nil else {
        throw MotionReferenceError.failed("reset during pending frame restored history")
    }
    let afterPendingReset = try harness.draw(scene)
    guard afterPendingReset.frame?.status == .noPrevious(.cameraReset) else { throw MotionReferenceError.failed("pending reset status") }
    print("Cut, reset, skipped submission and reset during pending completion all invalidate transform history.")

    try harness.resize(width: 128, height: 128, resizeProbe: false)
    guard let mismatch = harness.renderer.queue.makeCommandBuffer(),
          !harness.renderer.encode(scene: scene, aspect: 1, pass: harness.descriptor(), command: mismatch,
                                   motionDiagnostic: probe) else { throw MotionReferenceError.failed("resize mismatch accepted") }
    try probe.resize(width: 128, height: 128)
    let resized = try harness.draw(scene)
    guard resized.frame?.status == .noPrevious(.resize), let resizedMotion = resized.motion else { throw MotionReferenceError.failed("resize status") }
    try assertInvalid(resizedMotion, "resize frame")
    guard let invalid = harness.renderer.queue.makeCommandBuffer(),
          !harness.renderer.encode(scene: scene, aspect: .nan, pass: harness.descriptor(), command: invalid,
                                   motionDiagnostic: probe) else { throw MotionReferenceError.failed("invalid aspect accepted") }
    let recovered = try harness.draw(scene)
    guard recovered.frame?.status == .noPrevious(.invalidInput), let recoveredMotion = recovered.motion else {
        throw MotionReferenceError.failed("invalid-input recovery")
    }
    try assertInvalid(recoveredMotion, "invalid-input recovery")
    do {
        try probe.resize(width: 0, height: 128)
        throw MotionReferenceError.failed("invalid resize accepted")
    } catch StreetMotionDiagnosticError.invalidSize { }
    let afterInvalidResize = try harness.draw(scene)
    guard afterInvalidResize.frame?.status == .noPrevious(.invalidInput) else {
        throw MotionReferenceError.failed("invalid resize did not clear history")
    }
    _ = try harness.draw(scene)
    var malformed = scene; malformed.player.position.x = .nan
    guard let invalidMatrix = harness.renderer.queue.makeCommandBuffer(),
          !harness.renderer.encode(scene: malformed, aspect: 1, pass: harness.descriptor(), command: invalidMatrix,
                                   motionDiagnostic: probe) else { throw MotionReferenceError.failed("invalid camera accepted") }
    let afterInvalidCamera = try harness.draw(scene)
    guard afterInvalidCamera.frame?.status == .noPrevious(.invalidInput) else { throw MotionReferenceError.failed("invalid camera did not clear history") }
    _ = try harness.draw(scene)
    guard let foreignQueue = harness.renderer.device.makeCommandQueue(), let foreign = foreignQueue.makeCommandBuffer(),
          !harness.renderer.encode(scene: scene, aspect: 1, pass: harness.descriptor(), command: foreign,
                                   motionDiagnostic: probe) else { throw MotionReferenceError.failed("foreign queue accepted") }
    let afterForeign = try harness.draw(scene)
    guard afterForeign.frame?.status == .noPrevious(.invalidInput) else { throw MotionReferenceError.failed("foreign queue did not clear history") }
    _ = try harness.draw(scene)
    guard let wrongOwner = baseline.renderer.queue.makeCommandBuffer(),
          !baseline.renderer.encode(scene: scene, aspect: 1, pass: baseline.descriptor(), command: wrongOwner,
                                    motionDiagnostic: probe) else { throw MotionReferenceError.failed("foreign renderer accepted") }
    let afterWrongOwner = try harness.draw(scene)
    guard afterWrongOwner.frame?.status == .noPrevious(.invalidInput) else { throw MotionReferenceError.failed("foreign renderer did not clear history") }
    _ = try harness.draw(scene)
    let loadedPass = harness.descriptor()
    loadedPass.depthAttachment.loadAction = .load
    guard let loaded = harness.renderer.queue.makeCommandBuffer(),
          !harness.renderer.encode(scene: scene, aspect: 1, pass: loadedPass, command: loaded,
                                   motionDiagnostic: probe) else { throw MotionReferenceError.failed("loaded external depth accepted") }
    let afterLoaded = try harness.draw(scene)
    guard afterLoaded.frame?.status == .noPrevious(.invalidInput) else { throw MotionReferenceError.failed("loaded depth did not clear history") }
    _ = try harness.draw(scene)
    for widthOnly in [true, false] {
        let partialPass = harness.descriptor()
        if widthOnly { partialPass.renderTargetWidth = 64 }
        else { partialPass.renderTargetHeight = 64 }
        guard let partialTarget = harness.renderer.queue.makeCommandBuffer(),
              !harness.renderer.encode(scene: scene, aspect: 1, pass: partialPass, command: partialTarget,
                                       motionDiagnostic: probe) else { throw MotionReferenceError.failed("partial viewport accepted") }
        let afterPartialTarget = try harness.draw(scene)
        guard afterPartialTarget.frame?.status == .noPrevious(.resize), let vectors = afterPartialTarget.motion else {
            throw MotionReferenceError.failed("partial viewport did not clear history")
        }
        try assertInvalid(vectors, "partial viewport")
        guard try harness.draw(scene).frame?.status == .paired else {
            throw MotionReferenceError.failed("partial viewport did not recover")
        }
    }
    var driving = scene; driving.driving = true
    let modeChange = try harness.draw(driving)
    guard modeChange.frame?.status == .noPrevious(.cameraCut), let modeMotion = modeChange.motion else {
        throw MotionReferenceError.failed("mode-change history")
    }
    try assertInvalid(modeMotion, "mode-change frame")
    print("Resize, invalid-input recovery and mode changes emit no previous-frame vectors.")

    let timedOff = try MotionHarness(layout: layout, diagnostic: false, width: 1280, height: 720)
    let timedOn = try MotionHarness(layout: layout, diagnostic: true, width: 1280, height: 720)
    var offGPU: [Double] = [], onGPU: [Double] = [], offCPU: [Double] = [], onCPU: [Double] = []
    var offWall: [Double] = [], onWall: [Double] = []
    for i in 0..<130 {
        let pair: [(MotionHarness, Bool)] = i.isMultiple(of: 2) ? [(timedOff, false), (timedOn, true)] : [(timedOn, true), (timedOff, false)]
        for (h, enabled) in pair {
            let start = ProcessInfo.processInfo.systemUptime
            let command = try h.encode(scene)
            let encoded = ProcessInfo.processInfo.systemUptime
            command.commit(); command.waitUntilCompleted()
            guard command.status == .completed, h.probe == nil || h.probe!.finishPending() else {
                throw MotionReferenceError.failed("timed completion")
            }
            if i >= 10 {
                let gpu = (command.gpuEndTime - command.gpuStartTime) * 1000
                let cpu = (encoded - start) * 1000
                let wall = (ProcessInfo.processInfo.systemUptime - start) * 1000
                if enabled { onGPU.append(gpu); onCPU.append(cpu); onWall.append(wall) }
                else { offGPU.append(gpu); offCPU.append(cpu); offWall.append(wall) }
            }
        }
    }
    guard let fg = FrameStatistics(milliseconds: offGPU), let ng = FrameStatistics(milliseconds: onGPU),
          let fc = FrameStatistics(milliseconds: offCPU), let nc = FrameStatistics(milliseconds: onCPU),
          let fw = FrameStatistics(milliseconds: offWall), let nw = FrameStatistics(milliseconds: onWall) else {
        throw MotionReferenceError.failed("timing")
    }
    print("Equal 1280×720 synthetic scene, diagnostic off → on; 10 warmup pairs + 120 alternating measured pairs.")
    func report(_ name: String, _ a: FrameStatistics, _ b: FrameStatistics) {
        print(String(format: "%@ p50/p95 ms: %.4f/%.4f → %.4f/%.4f", name,
                     a.medianMilliseconds, a.p95Milliseconds, b.medianMilliseconds, b.p95Milliseconds))
    }
    report("GPU", fg, ng); report("CPU command + encode", fc, nc); report("CPU submission + GPU wait", fw, nw)
    if let directory = evidenceDirectory {
        for (name, data, side) in [("initial.rgba32f", firstMotion, 256), ("stationary.rgba32f", stillMotion, 256),
                                    ("translated.rgba32f", motion, 256), ("forward.rgba32f", forwardMotion, 256),
                                    ("rotation.rgba32f", rotationMotion, 256), ("actor.rgba32f", actorMotion, 256),
                                    ("disocclusion.rgba32f", revealedMotion, 256), ("cut.rgba32f", cutMotion, 256),
                                    ("resize.rgba32f", resizedMotion, 128)] {
            guard data.count == side * side * 16 else { throw MotionReferenceError.failed("evidence size") }
            try data.write(to: directory.appendingPathComponent(name), options: .withoutOverwriting)
        }
        func writeColor(_ name: String, _ pixels: Data) throws {
            guard pixels.count == 256 * 256 * 4 else { throw MotionReferenceError.failed("color evidence size") }
            var ppm = Data("P6\n256 256\n255\n".utf8)
            ppm.reserveCapacity(ppm.count + 256 * 256 * 3)
            for i in stride(from: 0, to: pixels.count, by: 4) {
                ppm.append(pixels[i + 2]); ppm.append(pixels[i + 1]); ppm.append(pixels[i])
            }
            try ppm.write(to: directory.appendingPathComponent(name), options: .withoutOverwriting)
        }
        try writeColor("translated-color.ppm", moved.color)
        try writeColor("actor-color.ppm", withCar.color)
        try writeColor("disocclusion-color.ppm", revealed.color)
        func columns(_ matrix: simd_float4x4) -> [Float] { (0..<4).flatMap { c in (0..<4).map { r in matrix[c][r] } } }
        guard let forwardPrevious = forwardFrame.previousViewProjection, let rotationPrevious = rotationFrame.previousViewProjection
        else { throw MotionReferenceError.failed("evidence matrices") }
        let manifest: [String: Any] = ["version": 1, "content": "original synthetic offscreen fixture",
            "encoding": "little-endian RGBA32Float", "dimensions": [256, 256], "resizeDimensions": [128, 128],
            "rg": "previous minus current, pixels, x right and y down", "b": "static projection available",
            "a": "temporal reuse invalid (always zero)", "jitterPixels": [0, 0],
            "currentWorldToMetalClipColumns": columns(frame.currentViewProjection),
            "previousWorldToMetalClipColumns": columns(previous),
            "forwardCurrentWorldToMetalClipColumns": columns(forwardFrame.currentViewProjection),
            "forwardPreviousWorldToMetalClipColumns": columns(forwardPrevious),
            "rotationCurrentWorldToMetalClipColumns": columns(rotationFrame.currentViewProjection),
            "rotationPreviousWorldToMetalClipColumns": columns(rotationPrevious)]
        let json = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
        try json.write(to: directory.appendingPathComponent("manifest.json"), options: .withoutOverwriting)
        print("Saved bounded synthetic motion buffers to \(directory.path).")
    }
    print("Motion diagnostic passed. Static projection only; no per-pixel temporal history or reconstruction claim.")
}
