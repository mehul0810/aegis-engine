import AegisAssets
import AegisCore
import AegisMetal
import Foundation
import Metal

enum BenchmarkError: Error, CustomStringConvertible {
    case invalidArguments, noGeometry, incomplete, budgetExceeded, badToneMap, meshFormatMismatch
    var description: String {
        switch self {
        case .invalidArguments: "Usage: aegis-benchmark [width 320…4096] [height 200…2160] [frames 20…1200] [--hdr] [--camera-continuity] | --offscreen-overlap-check | --world-window-check | --world-stream-check | --world-crossing-check | --skinning-reference | --compile-static-gltf INPUT.gltf OUTPUT [--binary | --planar-lod] | --compile-static-gltf-mask INPUT.gltf OUTPUT | --compile-static-glb INPUT.glb OUTPUT [--binary | --planar-lod] | --compile-static-gltf-binary INPUT.gltf OUTPUT.agmesh [--planar-lod] | --compile-static-glb-binary INPUT.glb OUTPUT.agmesh [--planar-lod] | --room-frontage-check [--evidence-dir EXISTING_DIR] | --frontage-check [--evidence-dir EXISTING_DIR] | --material-check | --pbr-neutral-check | --exposure-meter-check | --exposure-sampling-check | --static-mesh-preflight PACK.json | --asset-pipeline-report INPUT [--planar-lod] [--share-identical-textures] [--share-material-pipelines] [--mesh-budget-bytes BYTES] | --normal-minification-report | --normal-distribution-report [--evidence-dir EXISTING_DIR] | --instanced-check | --shadow-check [--evidence-dir EXISTING_DIR] | --shadow-image-check [--evidence-dir EXISTING_DIR] | --environment-check | --ibl-probe-check [--evidence-dir EXISTING_DIR] | --ibl-prefilter-report [--evidence-dir EXISTING_DIR] | --ibl-directional-report [--evidence-dir EXISTING_DIR] | --ibl-image-sampling-report | --street-grain-check | --visibility-check [--hi-z] [--evidence-dir EXISTING_DIR] | --static-density-report [--evidence-dir EXISTING_DIR] | --motion-check [--evidence-dir EXISTING_DIR] | --subpixel-history-check [--evidence-dir EXISTING_DIR] | --history-check [--evidence-dir EXISTING_DIR] | --jitter-reference-check [--evidence-dir EXISTING_DIR] | --street-temporal-check [--evidence-dir EXISTING_DIR] | --serial-compute-report | --registered-mesh-motion-report | --combined-mesh-motion-report | --static-mesh-history-report | --static-mesh-subpixel-report | --mixed-temporal-reference | --mixed-temporal-gpu-report | --mixed-temporal-rotation-report | --mixed-temporal-overlap-check | --registered-motion-overlap-check | --rigid-motion-check [--evidence-dir EXISTING_DIR] | --mixed-metalfx-reference | --mixed-metalfx-motion [--stratified [--phase 0|1|2|3 | --reverse | --trajectory CAMERA_MM SLAT_MM [--evidence-dir EXISTING_DIR]]] | --mixed-metalfx-reveal | --mixed-metalfx-quality [--evidence-dir EXISTING_DIR] | --metalfx-capability-check | --metalfx-pilot [--evidence-dir EXISTING_DIR] | --convert-static-mesh-json INPUT.json OUTPUT.agmesh | --static-mesh-format-check | --scene-environment-check [--stage-timings|--local-light-occlusion] | --scene-snapshot-check | --scene-snapshot-scale-report | --scene-snapshot-lod-report [--engine-revision 40_HEX_SHA] | --scene-snapshot-culling-report | --ibl-hdr-importance-report | --ibl-hdr-heldout-report | --ibl-hdr-heldout-compensated-report | --ibl-hdr-heldout-product-report | --ibl-hdr-heldout-product-power-report | --ibl-hdr-heldout-owen-report | --ibl-hdr-heldout-tent-report | --ibl-hdr-moving-tent-report | --ibl-hdr-seam-tent-report | --ibl-hdr-storefront-report"
        case .badToneMap: "The HDR reference sample did not resolve correctly to sRGB."
        case .noGeometry: "Metal readback did not contain the expected rendered geometry."
        case .budgetExceeded: "The requested frame exceeds the lab memory budget or the device buffer limit."
        case .incomplete: "The scripted walk-to-drive route did not reach its destination."
        case .meshFormatMismatch: "JSON and binary mesh decodes did not produce identical SceneMesh values."
        }
    }
}

func run() throws {
    var args = Array(CommandLine.arguments.dropFirst())
    if args == ["--serial-compute-report"] { try runSerialComputeReport(); return }
    if args == ["--registered-mesh-motion-report"] { try runRegisteredMeshMotionReport(); return }
    if args == ["--combined-mesh-motion-report"] { try runRegisteredMeshMotionReport(comparison: .staticProjection); return }
    if args == ["--static-mesh-history-report"] { try runRegisteredMeshMotionReport(comparison: .staticHistory); return }
    if args == ["--mixed-temporal-reference"] { try runMixedTemporalReference(); return }
    if args == ["--mixed-temporal-gpu-report"] { try runMixedTemporalGPUReport(); return }
    if args == ["--mixed-temporal-overlap-check"] { try runMixedTemporalOverlap(); return }
    if args == ["--mixed-metalfx-reference"] { try runMixedMetalFXReference(); return }
    if args == ["--production-pipeline-report"] { try runProductionPipelineReport(); return }
    if args == ["--production-pipeline-4k-report"] { try runProductionPipeline4KReport(); return }
    if args == ["--production-pipeline-mfx4k-report"] { try runProductionPipelineMFX4KReport(); return }
    if args == ["--mixed-metalfx-motion"] || args == ["--mixed-metalfx-motion", "--stratified"] {
        try runMixedFXMotion(stratified: args.count == 2)
        return
    }
    if args == ["--mixed-metalfx-motion", "--stratified", "--reverse"] {
        try runMixedFXMotion(stratified: true, reverse: true)
        return
    }
    if args.count == 4, args.prefix(3) == ["--mixed-metalfx-motion", "--stratified", "--phase"] {
        guard let phase = ["0", "1", "2", "3"].firstIndex(of: args[3]) else { throw BenchmarkError.invalidArguments }
        try runMixedFXMotion(stratified: true, phase: phase)
        return
    }
    if args.count >= 3, args.prefix(3) == ["--mixed-metalfx-motion", "--stratified", "--trajectory"] {
        guard args.count == 5 || args.count == 7,
              let travel = MixedMotionTravel(camera: args[3], slats: args[4]) else {
            throw BenchmarkError.invalidArguments
        }
        var directory: URL?
        if args.count == 7 {
            guard args[5] == "--evidence-dir", !args[6].isEmpty, !args[6].hasPrefix("--"),
                  args[6].utf8.count <= 4_000 else { throw BenchmarkError.invalidArguments }
            directory = URL(fileURLWithPath: args[6], isDirectory: true)
        }
        try runMixedFXMotion(stratified: true, travel: travel, evidenceDirectory: directory)
        return
    }
    if args == ["--mixed-metalfx-reveal"] { try runMixedMetalFXReference(compareImageQuality: true, localReveal: true); return }
    if args == ["--mixed-metalfx-quality"] { try runMixedMetalFXReference(compareImageQuality: true); return }
    if args.count == 3, args[0] == "--mixed-metalfx-quality", args[1] == "--evidence-dir",
       !args[2].isEmpty, !args[2].hasPrefix("--"), args[2].utf8.count <= 4096 {
        try runMixedMetalFXReference(compareImageQuality: true,
                                     evidenceDirectory: URL(fileURLWithPath: args[2], isDirectory: true)); return
    }
    if args == ["--registered-motion-overlap-check"] { try runRegisteredMotionOverlap(); return }
    if args == ["--mixed-temporal-rotation-report"] { try runMixedTemporalGPUReport(compareRotation: true); return }
    if args == ["--static-mesh-subpixel-report"] { try runRegisteredMeshMotionReport(comparison: .staticSubpixel); return }
    if args == ["--exposure-sampling-check"] { try runExposureSamplingReference(); return }
    if args == ["--exposure-meter-check"] { try runExposureReference(); return }
    if args == ["--pbr-neutral-check"] { try runNeutralToneMapReference(); return }
    if args == ["--skinning-reference"] { try runSkinningReference(); return }
    if args == ["--ibl-image-sampling-report"] { try runImageProbeSamplingReport(); return }
    if args == ["--world-crossing-check"] { try runWorldCrossingReference(); return }
    if args == ["--world-window-check"] { try runWorldWindowReference(); return }
    if args == ["--offscreen-overlap-check"] { try runOffscreenOverlapReference(); return }
    if let first = args.first,
       ["--compile-static-gltf", "--compile-static-glb", "--compile-static-gltf-mask",
        "--compile-static-gltf-binary", "--compile-static-glb-binary"].contains(first) {
        let legacyCommand = first == "--compile-static-gltf" || first == "--compile-static-glb"
        let legacyBinary = legacyCommand && args.count == 4 && args[3] == "--binary"
        let binaryOutput = first.hasSuffix("-binary")
        let planarLOD = (legacyCommand || binaryOutput) && args.count == 4 && args[3] == "--planar-lod"
        guard (args.count == 3 || legacyBinary || planarLOD), !args[1].isEmpty, !args[2].isEmpty,
              !args[1].hasPrefix("--"), !args[2].hasPrefix("--"),
              args[1].utf8.count <= 4096, args[2].utf8.count <= 4096 else {
            throw BenchmarkError.invalidArguments
        }
        if first == "--compile-static-gltf-mask" {
            try StaticGLTFCompileCommand.compileMask(sourcePath: args[1], destinationPath: args[2])
            return
        }
        try StaticGLTFCompileCommand.run(sourcePath: args[1], destinationPath: args[2],
                                         isGLB: first.contains("glb"), binary: legacyBinary,
                                         binaryOutput: binaryOutput, planarLOD: planarLOD)
        return
    }
    if args.first == "--convert-static-mesh-json" {
        guard args.count == 3, !args[1].isEmpty, !args[2].isEmpty,
              !args[1].hasPrefix("--"), !args[2].hasPrefix("--"),
              args[1].utf8.count <= 4096, args[2].utf8.count <= 4096 else {
            throw BenchmarkError.invalidArguments
        }
        try StaticGLTFCompileCommand.convertJSONPack(sourcePath: args[1], destinationPath: args[2])
        return
    }
    if args.first == "--asset-pipeline-report" {
        let planarLOD = args.count > 2 && args[2] == "--planar-lod"
        let shareIndex = planarLOD ? 3 : 2
        let share = args.count > shareIndex && args[shareIndex] == "--share-identical-textures"
        let pipelineIndex = shareIndex + (share ? 1 : 0)
        let sharePipelines = args.count > pipelineIndex && args[pipelineIndex] == "--share-material-pipelines"
        let budgetIndex = pipelineIndex + (sharePipelines ? 1 : 0)
        let hasBudget = args.count == budgetIndex + 2 && args[budgetIndex] == "--mesh-budget-bytes"
        guard args.count == budgetIndex || hasBudget,
              !args[1].isEmpty, !args[1].hasPrefix("--"), args[1].utf8.count <= 4096 else {
            throw BenchmarkError.invalidArguments
        }
        let budget = hasBudget ? Int(args[budgetIndex + 1]) : SceneMeshResourceTable.maximumLogicalBytes
        guard let budget, budget >= 0 else { throw BenchmarkError.invalidArguments }
        try runAssetPipelineReport(path: args[1], shareIdenticalTextures: share,
                                   shareMaterialPipelines: sharePipelines, logicalByteBudget: budget, planarLOD: planarLOD)
        return
    }
    if args.first == "--static-mesh-preflight" {
        guard args.count == 2, !args[1].isEmpty, !args[1].hasPrefix("--"), args[1].utf8.count <= 4096 else {
            throw BenchmarkError.invalidArguments
        }
        try runStaticMeshPreflight(path: args[1])
        return
    }
    if args == ["--static-mesh-format-check"] {
        try runStaticMeshFormatReference()
        return
    }
    if args == ["--metalfx-capability-check"] { try runFXCapabilityCheck(); return }
    if args == ["--metalfx-pilot"] { try runFXPilot(); return }
    if args.count == 3, args[0] == "--metalfx-pilot", args[1] == "--evidence-dir",
       !args[2].isEmpty, !args[2].hasPrefix("--"), args[2].utf8.count <= 4096 {
        try runFXPilot(evidenceDirectory:URL(fileURLWithPath:args[2],isDirectory:true)); return
    }
    if args == ["--rigid-motion-check"] { try runRigidMotionReference(); return }
    if args.count == 3, args[0] == "--rigid-motion-check", args[1] == "--evidence-dir",
       !args[2].isEmpty, !args[2].hasPrefix("--"), args[2].utf8.count <= 4096 {
        try runRigidMotionReference(evidenceDirectory: URL(fileURLWithPath: args[2], isDirectory: true)); return
    }
    if args == ["--street-temporal-check"] { try runStreetTemporalReference(); return }
    if args.count == 3, args[0] == "--street-temporal-check", args[1] == "--evidence-dir",
       !args[2].isEmpty, !args[2].hasPrefix("--"), args[2].utf8.count <= 4096 {
        try runStreetTemporalReference(evidenceDirectory: URL(fileURLWithPath: args[2], isDirectory: true)); return
    }
    if args == ["--jitter-reference-check"] { try runJitterReference(); return }
    if args.count == 3, args[0] == "--jitter-reference-check", args[1] == "--evidence-dir",
       !args[2].isEmpty, !args[2].hasPrefix("--"), args[2].utf8.count <= 4096 {
        try runJitterReference(evidenceDirectory: URL(fileURLWithPath: args[2], isDirectory: true)); return
    }
    if args == ["--room-frontage-check"] { try runRoomFrontageReference(); return }
    if args.count == 3, args[0] == "--room-frontage-check", args[1] == "--evidence-dir",
       !args[2].isEmpty, !args[2].hasPrefix("--"), args[2].utf8.count <= 4096 {
        try runRoomFrontageReference(evidenceDirectory: URL(fileURLWithPath: args[2], isDirectory: true)); return
    }
    if args == ["--frontage-check"] { try runFrontageReference(); return }
    if args.count == 3, args[0] == "--frontage-check", args[1] == "--evidence-dir",
       !args[2].isEmpty, !args[2].hasPrefix("--"), args[2].utf8.count <= 4096 {
        try runFrontageReference(evidenceDirectory: URL(fileURLWithPath: args[2], isDirectory: true)); return
    }
    if args == ["--material-check"] { try runMaterialReference(); return }
    if args == ["--scene-environment-check"] { try runSceneEnvironmentReference(); return }
    if args == ["--scene-environment-check", "--local-light-occlusion"] {
        try runSceneEnvironmentReference(measureLocalOcclusion: true); return
    }
    if args == ["--scene-environment-check", "--stage-timings"] {
        try runSceneEnvironmentReference(measureStages: true)
        return
    }
    if args == ["--scene-snapshot-check"] { try runSceneSnapshotReference(); return }
    if args == ["--scene-snapshot-scale-report"] { try runSceneSnapshotScaleReport(); return }
    if args == ["--scene-snapshot-lod-report"] { try runSceneSnapshotLODReport(); return }
    if args.count == 3, args[0] == "--scene-snapshot-lod-report", args[1] == "--engine-revision",
       args[2].count == 40, args[2].allSatisfy({ $0.isHexDigit }) {
        try runSceneSnapshotLODReport(engineRevision: args[2]); return
    }
    if args == ["--scene-snapshot-culling-report"] { try runSceneSnapshotCullingReport(); return }
    if args == ["--scene-snapshot-graph-check"] { try runSceneSnapshotGraphReference(); return }
    if args == ["--normal-distribution-report"] { try runNormalDistributionReport(); return }
    if args.count == 3, args[0] == "--normal-distribution-report", args[1] == "--evidence-dir",
       !args[2].isEmpty, !args[2].hasPrefix("--"), args[2].utf8.count <= 4096 {
        try runNormalDistributionReport(evidenceDirectory: URL(fileURLWithPath: args[2], isDirectory: true)); return
    }
    if args == ["--normal-minification-report"] { try runMaterialReference(normalMinificationOnly: true); return }
    if args == ["--instanced-check"] { try runInstancedReference(); return }
    if args == ["--shadow-check"] { try runShadowReference(); return }
    if args.count == 3, args[0] == "--shadow-check", args[1] == "--evidence-dir",
       !args[2].isEmpty, !args[2].hasPrefix("--"), args[2].utf8.count <= 4096 {
        try runShadowReference(evidenceDirectory: URL(fileURLWithPath: args[2], isDirectory: true)); return
    }
    if args == ["--shadow-image-check"] { try runShadowReference(qualityOnly: true); return }
    if args.count == 3, args[0] == "--shadow-image-check", args[1] == "--evidence-dir",
       !args[2].isEmpty, !args[2].hasPrefix("--"), args[2].utf8.count <= 4096 {
        try runShadowReference(evidenceDirectory: URL(fileURLWithPath: args[2], isDirectory: true), qualityOnly: true); return
    }
    if args == ["--environment-check"] { try runEnvironmentReference(); return }
    if args == ["--ibl-directional-report"] { try runDirectionalProbeReport(); return }
    if args.count == 3, args[0] == "--ibl-directional-report", args[1] == "--evidence-dir",
       !args[2].isEmpty, !args[2].hasPrefix("--"), args[2].utf8.count <= 4096 {
        try runDirectionalProbeReport(evidenceDirectory: URL(fileURLWithPath: args[2], isDirectory: true)); return
    }
    if args == ["--ibl-prefilter-report"] { try runPrefilterReport(); return }
    if args.count == 3, args[0] == "--ibl-prefilter-report", args[1] == "--evidence-dir",
       !args[2].isEmpty, !args[2].hasPrefix("--"), args[2].utf8.count <= 4096 {
        try runPrefilterReport(evidenceDirectory: URL(fileURLWithPath: args[2], isDirectory: true)); return
    }
    if args == ["--ibl-probe-check"] { try runProbeReference(); return }
    if args == ["--ibl-hdr-importance-report"] { try runArbitraryHDRImportanceReport(); return }
    if args == ["--ibl-hdr-heldout-report"] { try runHeldOutHDRSpecularReport(); return }
    if args == ["--ibl-hdr-heldout-compensated-report"] {
        try runHeldOutHDRSpecularReport(mode: .misCompensated); return
    }
    if args == ["--ibl-hdr-heldout-product-report"] {
        try runHeldOutHDRSpecularReport(mode: .product); return
    }
    if args == ["--ibl-hdr-heldout-product-power-report"] {
        try runHeldOutHDRSpecularReport(mode: .productPower); return
    }
    if args == ["--ibl-hdr-heldout-tent-report"] { try runHeldOutHDRSpecularReport(mode: .tent); return }
    if args == ["--ibl-hdr-moving-tent-report"] { try runHeldOutHDRSpecularReport(mode: .movingTent); return }
    if args == ["--ibl-hdr-storefront-report"] { try runStorefrontSpecularReport(); return }
    if args == ["--ibl-hdr-seam-tent-report"] { try runHeldOutHDRSpecularReport(mode: .seamTent); return }
    if args == ["--ibl-hdr-heldout-owen-report"] {
        try runHeldOutHDRSpecularReport(mode: .owenScrambled); return
    }
    if args.count == 3, args[0] == "--ibl-probe-check", args[1] == "--evidence-dir",
       !args[2].isEmpty, !args[2].hasPrefix("--"), args[2].utf8.count <= 4096 {
        try runProbeReference(evidenceDirectory: URL(fileURLWithPath: args[2], isDirectory: true)); return
    }
    if args == ["--motion-check"] { try runMotionReference(); return }
    if args == ["--subpixel-history-check"] { try runSubpixelHistoryReference(); return }
    if args.count == 3, args[0] == "--subpixel-history-check", args[1] == "--evidence-dir",
       !args[2].isEmpty, !args[2].hasPrefix("--"), args[2].utf8.count <= 4096 {
        try runSubpixelHistoryReference(evidenceDirectory: URL(fileURLWithPath: args[2], isDirectory: true)); return
    }
    if args == ["--history-check"] { try runHistoryReference(); return }
    if args.count == 3, args[0] == "--history-check", args[1] == "--evidence-dir",
       !args[2].isEmpty, !args[2].hasPrefix("--"), args[2].utf8.count <= 4096 {
        try runHistoryReference(evidenceDirectory: URL(fileURLWithPath: args[2], isDirectory: true)); return
    }
    if args.count == 3, args[0] == "--motion-check", args[1] == "--evidence-dir",
       !args[2].isEmpty, !args[2].hasPrefix("--"), args[2].utf8.count <= 4096 {
        try runMotionReference(evidenceDirectory: URL(fileURLWithPath: args[2], isDirectory: true)); return
    }
    if args == ["--static-density-report"] { try runStaticDensityReport(); return }
    if args.count == 3, args[0] == "--static-density-report", args[1] == "--evidence-dir",
       !args[2].isEmpty, !args[2].hasPrefix("--"), args[2].utf8.count <= 4096 {
        try runStaticDensityReport(evidenceDirectory: URL(fileURLWithPath: args[2], isDirectory: true)); return
    }
    if args == ["--street-grain-check"] { try runStreetGrainReference(); return }
    if args.starts(with: ["--visibility-check", "--hi-z"]) {
        if args.count == 2 { try runDepthVisibilityReference(); return }
        guard args.count == 4, args[2] == "--evidence-dir", !args[3].isEmpty,
              !args[3].hasPrefix("--"), args[3].utf8.count <= 4_000 else { throw BenchmarkError.invalidArguments }
        try runDepthVisibilityReference(evidenceDirectory: URL(fileURLWithPath: args[3], isDirectory: true))
        return
    }
    if args == ["--visibility-check"] { try runVisibilityReference(); return }
    if args.count == 3, args[0] == "--visibility-check", args[1] == "--evidence-dir",
       !args[2].isEmpty, !args[2].hasPrefix("--"), args[2].utf8.count <= 4096 {
        try runVisibilityReference(evidenceDirectory: URL(fileURLWithPath: args[2], isDirectory: true)); return
    }
    var hdr = false
    var continuity = false
    while let last = args.last, last.hasPrefix("--") {
        switch last {
        case "--hdr" where !hdr: hdr = true
        case "--camera-continuity" where !continuity: continuity = true
        default: throw BenchmarkError.invalidArguments
        }
        args.removeLast()
    }
    func integer(_ index: Int, default fallback: Int, range: ClosedRange<Int>) throws -> Int {
        guard index < args.count else { return fallback }
        guard let n = Int(args[index]), range.contains(n) else { throw BenchmarkError.invalidArguments }
        return n
    }
    guard args.count <= 3 else { throw BenchmarkError.invalidArguments }
    let w = try integer(0, default: 1280, range: 320...4096)
    let h = try integer(1, default: 720, range: 200...2160)
    let frames = try integer(2, default: 240, range: 20...1200)
    // Validate both variants once, outside the measured encode loop.
    let renderPlan = try StreetFramePass.plan(hdr: hdr, readback: false)
    let capturePlan = try StreetFramePass.plan(hdr: hdr, readback: true)
    let fmt = MTLPixelFormat.bgra8Unorm_srgb
    let layout = try StreetPack.bundledLab()
    let camera = continuity ? StreetCameraContinuityOptions(
        proxy: CameraVisibilityProxy(lower: [-0.275, 0, -0.17], upper: [0.275, 1.815, 0.17])!,
        anticipation: 6.5, speed: 6) : nil
    let renderer = try StreetRenderer(color: hdr ? ToneMapPass.sceneFormat : fmt, layout: layout,
                                      cameraContinuity: camera)
    let toneMap = hdr ? try ToneMapPass(device: renderer.device) : nil
    let factory = renderer.device
    let profile = RenderDeviceProfile(device: factory)
    // Bound the lab separately from the device-wide recommendation.
    let labBudget = (hdr ? 192 : 128) * 1024 * 1024
    guard let plan = OffscreenFramePlan(width: w, height: h, maximumBufferBytes: profile.maximumBufferBytes,
                                       budgetBytes: labBudget, hdr: hdr)
    else { throw BenchmarkError.budgetExceeded }
    let stride = plan.readbackStride
    let targets = try StreetOffscreenBindings.allocate(plan: plan, device: factory)
    let pass = targets.makeScenePass()

    if let radiance = targets.radiance, let toneMap {
        guard let command = renderer.queue.makeCommandBuffer() else { throw RenderError.resources }
        let calibration = MTLRenderPassDescriptor()
        calibration.colorAttachments[0].texture = radiance
        calibration.colorAttachments[0].loadAction = .clear
        calibration.colorAttachments[0].storeAction = .store
        calibration.colorAttachments[0].clearColor = MTLClearColor(red: 2, green: 0.5, blue: 0, alpha: 1)
        guard let clear = command.makeRenderCommandEncoder(descriptor: calibration) else { throw RenderError.resources }
        clear.endEncoding()
        guard toneMap.encode(source: radiance, output: targets.output, command: command) else { throw BenchmarkError.badToneMap }
        try targets.encodeReadback(command)
        command.commit()
        command.waitUntilCompleted()
        let pixel = targets.readback.contents().assumingMemoryBound(to: UInt8.self)
        // BGRA after sRGB conversion of the known linear inputs: 0, 1/3, 2/3, 1.
        guard command.status == .completed, pixel[0] <= 1, abs(Int(pixel[1]) - 156) <= 2,
              abs(Int(pixel[2]) - 213) <= 2, pixel[3] == 255 else { throw BenchmarkError.badToneMap }
        print("HDR calibration: radiance above 1.0 resolved to the expected sRGB pixel.")
    }

    func render(_ snapshot: SceneSnapshot, copyPixels: Bool) throws -> Double {
        guard let command = renderer.queue.makeCommandBuffer() else { throw RenderError.resources }
        let passes = copyPixels ? capturePlan.orderedPasses : renderPlan.orderedPasses
        for step in passes {
            switch step {
            case .scene:
                guard renderer.encode(scene: snapshot, aspect: Float(w) / Float(h), pass: pass, command: command,
                                      elapsed: 1.0 / 30.0) else { throw RenderError.resources }
            case .toneMap:
                guard let radiance = targets.radiance, let toneMap, toneMap.encode(source: radiance, output: targets.output, command: command) else {
                    throw BenchmarkError.badToneMap
                }
            case .readback:
                try targets.encodeReadback(command)
            }
        }
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else {
            throw RenderError.badCommand(command.error?.localizedDescription ?? "unknown")
        }
        return (command.gpuEndTime - command.gpuStartTime) * 1000
    }

    func samplePixels() -> [UInt32] {
        let p = targets.readback.contents().assumingMemoryBound(to: UInt32.self)
        return (0..<20).flatMap { y in
            (0..<30).map { x in p[((2*y+1)*h/40)*(stride/4) + (2*x+1)*w/60] }
        }
    }

    let repeatableRoute: [SceneSnapshot] = {
        var s = StreetSimulation(layout: layout)
        return (0..<240).map { tick in
            let control = Controls(throttle: tick < 205 ? 1 : 0, interact: tick == 24)
            s.advance(elapsed: 1.0 / 30.0, controls: control)
            return s.snapshot
        }
    }()
    guard repeatableRoute.last?.goalReached == true else { throw BenchmarkError.incomplete }
    _ = try render(repeatableRoute[0], copyPixels: true)
    let first = samplePixels()
    renderer.resetCamera() // The readback samples deliberately jump to a different route position.
    _ = try render(repeatableRoute[130], copyPixels: true)
    let later = samplePixels()
    guard Set(first).count > 24, Set(later).count > 24,
          zip(first, later).filter({ $0.0 != $0.1 }).count > 100 else { throw BenchmarkError.noGeometry }

    renderer.resetCamera()
    for i in 0..<10 { _ = try render(repeatableRoute[i], copyPixels: false) }
    var gpu: [Double] = []
    var wall: [Double] = []
    gpu.reserveCapacity(frames)
    wall.reserveCapacity(frames)
    renderer.resetCamera()
    for i in 0..<frames {
        if i > 0 && i % repeatableRoute.count == 0 { renderer.resetCamera() }
        let start = ProcessInfo.processInfo.systemUptime
        gpu.append(try render(repeatableRoute[i % repeatableRoute.count], copyPixels: false))
        wall.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
    }
    guard let gpuStats = FrameStatistics(milliseconds: gpu), let wallStats = FrameStatistics(milliseconds: wall),
          gpuStats.maxMilliseconds > 0 else { throw RenderError.badCommand("No valid GPU timing") }
    func stats(_ label: String, _ s: FrameStatistics) {
        print(String(format: "%@: median %.2f ms | p95 %.2f | p99 %.2f | max %.2f | over 33.33 ms: %d/%d",
                     label, s.medianMilliseconds, s.p95Milliseconds, s.p99Milliseconds, s.maxMilliseconds,
                     s.overBudget, s.count))
    }
    print("AEGIS native offscreen smoke benchmark | \(factory.name) | \(w)×\(h)")
    print("Path: \(hdr ? "HDR scene + SDR resolve" : "direct SDR")")
    print("Camera: \(continuity ? "continuity" : "legacy")")
    print("Offscreen allocation estimate: \(plan.estimatedTotalBytes) bytes (lab cap \(labBudget); device working-set recommendation \(profile.recommendedWorkingSetBytes)).")
    print("Walk → enter → drive → goal: passed. Metal readback: nonempty and changed with view.")
    stats("GPU", gpuStats)
    stats("CPU submission + GPU wait", wallStats)
    print("This is a serial offscreen engineering test, not display cadence, thermal, or production-art proof.")
}

do {
    if Array(CommandLine.arguments.dropFirst()) == ["--world-stream-check"] {
        try await runWorldStreamReference()
    } else {
        try run()
    }
} catch {
    print("AEGIS benchmark failed: \(error)")
    exit(1)
}
