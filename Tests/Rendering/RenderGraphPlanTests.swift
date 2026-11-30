import XCTest
import Metal
import AegisCore
@testable import AegisMetal

final class RenderGraphPlanTests: XCTestCase {
    func testResourceDependenciesProduceStableOrderAndInclusiveLifetimes() throws {
        let plan = try RenderGraphPlan.compile(
            resources: [
                RenderGraphResourceDescriptor(identifier: "source", allocationByteCount: nil, initiallyAvailable: true),
                RenderGraphResourceDescriptor(identifier: "scratch", allocationByteCount: 64),
                RenderGraphResourceDescriptor(identifier: "output", allocationByteCount: nil, initiallyAvailable: true)
            ],
            passes: [
                RenderGraphPassDescriptor(identifier: "compose", reads: ["scratch"], writes: ["output"]),
                RenderGraphPassDescriptor(identifier: "produce", reads: ["source"], writes: ["scratch"])
            ],
            allocationBudgetBytes: 64
        )

        XCTAssertEqual(plan.orderedPassIdentifiers, ["produce", "compose"])
        XCTAssertEqual(plan.declaredAllocationByteCount, 64)
        XCTAssertEqual(plan.resourceLifetimes["scratch"], RenderGraphResourceLifetime(firstPassIndex: 0, lastPassIndex: 1))
        XCTAssertEqual(plan.resourceLifetimes["source"], RenderGraphResourceLifetime(firstPassIndex: 0, lastPassIndex: 0))
        XCTAssertEqual(plan.resourceLifetimes["output"], RenderGraphResourceLifetime(firstPassIndex: 1, lastPassIndex: 1))

        var execution = plan.makeExecution()
        XCTAssertFalse(execution.enter("compose"))
        XCTAssertTrue(execution.enter("produce"))
        XCTAssertTrue(execution.enter("compose"))
        XCTAssertTrue(execution.isComplete)
    }

    func testCyclesAndReadsBeforeInitializationAreRejected() {
        XCTAssertThrowsError(try RenderGraphPlan.compile(
            resources: [],
            passes: [
                RenderGraphPassDescriptor(identifier: "first", dependencies: ["second"]),
                RenderGraphPassDescriptor(identifier: "second", dependencies: ["first"])
            ],
            allocationBudgetBytes: 0
        )) {
            XCTAssertEqual($0 as? RenderGraphError, .dependencyCycle)
        }

        XCTAssertThrowsError(try RenderGraphPlan.compile(
            resources: [RenderGraphResourceDescriptor(identifier: "uninitialized", allocationByteCount: nil)],
            passes: [RenderGraphPassDescriptor(identifier: "consume", reads: ["uninitialized"])],
            allocationBudgetBytes: 0
        )) {
            XCTAssertEqual($0 as? RenderGraphError, .resourceReadBeforeWrite("uninitialized"))
        }
    }

    func testUnknownReferencesMultipleWritersAndUnusedResourcesAreRejected() {
        XCTAssertThrowsError(try RenderGraphPlan.compile(
            resources: [RenderGraphResourceDescriptor(identifier: "declared", allocationByteCount: nil,
                                                        initiallyAvailable: true)],
            passes: [RenderGraphPassDescriptor(identifier: "read", reads: ["missing"])],
            allocationBudgetBytes: 0
        )) {
            XCTAssertEqual($0 as? RenderGraphError, .unknownResource("missing"))
        }

        XCTAssertThrowsError(try RenderGraphPlan.compile(
            resources: [RenderGraphResourceDescriptor(identifier: "target", allocationByteCount: 16)],
            passes: [
                RenderGraphPassDescriptor(identifier: "first", writes: ["target"]),
                RenderGraphPassDescriptor(identifier: "second", writes: ["target"])
            ],
            allocationBudgetBytes: 32
        )) {
            XCTAssertEqual($0 as? RenderGraphError, .multipleWriters("target"))
        }

        XCTAssertThrowsError(try RenderGraphPlan.compile(
            resources: [RenderGraphResourceDescriptor(identifier: "unused", allocationByteCount: nil)],
            passes: [RenderGraphPassDescriptor(identifier: "empty")],
            allocationBudgetBytes: 0
        )) {
            XCTAssertEqual($0 as? RenderGraphError, .unusedResource("unused"))
        }
    }

    func testAllocationAccountingChecksOverflowAndBudget() {
        let overflowResources = [
            RenderGraphResourceDescriptor(identifier: "large", allocationByteCount: Int.max),
            RenderGraphResourceDescriptor(identifier: "extra", allocationByteCount: 1)
        ]
        XCTAssertThrowsError(try RenderGraphPlan.compile(
            resources: overflowResources,
            passes: [RenderGraphPassDescriptor(identifier: "write", writes: ["large", "extra"])],
            allocationBudgetBytes: Int.max
        )) {
            XCTAssertEqual($0 as? RenderGraphError, .allocationOverflow)
        }

        XCTAssertThrowsError(try RenderGraphPlan.compile(
            resources: [RenderGraphResourceDescriptor(identifier: "target", allocationByteCount: 2)],
            passes: [RenderGraphPassDescriptor(identifier: "write", writes: ["target"])],
            allocationBudgetBytes: 1
        )) {
            XCTAssertEqual($0 as? RenderGraphError, .allocationBudgetExceeded(limit: 1))
        }
    }

    func testGraphBoundsAndIdentifierValidation() {
        let excessPasses = (0...RenderGraphPlan.maximumPasses).map {
            RenderGraphPassDescriptor(identifier: "pass-\($0)")
        }
        XCTAssertThrowsError(try RenderGraphPlan.compile(resources: [], passes: excessPasses,
                                                         allocationBudgetBytes: 0)) {
            XCTAssertEqual($0 as? RenderGraphError, .tooManyPasses)
        }

        let excessResources = (0...RenderGraphPlan.maximumResources).map { _ in
            RenderGraphResourceDescriptor(identifier: "resource", allocationByteCount: nil, initiallyAvailable: true)
        }
        XCTAssertThrowsError(try RenderGraphPlan.compile(
            resources: excessResources,
            passes: [RenderGraphPassDescriptor(identifier: "pass")],
            allocationBudgetBytes: 0
        )) {
            XCTAssertEqual($0 as? RenderGraphError, .tooManyResources)
        }

        let longIdentifier = String(repeating: "x", count: RenderGraphPlan.maximumIdentifierBytes + 1)
        XCTAssertThrowsError(try RenderGraphPlan.compile(
            resources: [RenderGraphResourceDescriptor(identifier: longIdentifier, allocationByteCount: nil,
                                                        initiallyAvailable: true)],
            passes: [RenderGraphPassDescriptor(identifier: "pass", reads: [longIdentifier])],
            allocationBudgetBytes: 0
        )) {
            XCTAssertEqual($0 as? RenderGraphError, .invalidIdentifier)
        }

        let excessiveDependencies = Set((0...1).map { "dependency-\($0)" })
        XCTAssertThrowsError(try RenderGraphPlan.compile(
            resources: [],
            passes: [RenderGraphPassDescriptor(identifier: "pass", dependencies: excessiveDependencies)],
            allocationBudgetBytes: 0
        )) {
            XCTAssertEqual($0 as? RenderGraphError, .tooManyPassDependencies)
        }

        let excessiveReferences = Set(["first", "second"])
        XCTAssertThrowsError(try RenderGraphPlan.compile(
            resources: [RenderGraphResourceDescriptor(identifier: "first", allocationByteCount: nil,
                                                        initiallyAvailable: true)],
            passes: [RenderGraphPassDescriptor(identifier: "pass", reads: excessiveReferences)],
            allocationBudgetBytes: 0
        )) {
            XCTAssertEqual($0 as? RenderGraphError, .tooManyResourceReferences)
        }
        XCTAssertThrowsError(try RenderGraphPlan.compile(
            resources: [RenderGraphResourceDescriptor(identifier: "first", allocationByteCount: nil,
                                                        initiallyAvailable: true)],
            passes: [RenderGraphPassDescriptor(identifier: "pass", writes: excessiveReferences)],
            allocationBudgetBytes: 0
        )) {
            XCTAssertEqual($0 as? RenderGraphError, .tooManyResourceReferences)
        }
    }

    func testStreetPassPlansDescribeShadowSceneAndMotionLifetimes() throws {
        let withoutShadow = try StreetRenderGraph.makePlans(shadowEnabled: false)
        XCTAssertEqual(withoutShadow[false]?.orderedPassIdentifiers, [StreetRenderPassID.scene.rawValue])
        XCTAssertEqual(withoutShadow[true]?.orderedPassIdentifiers,
                       [StreetRenderPassID.scene.rawValue, StreetRenderPassID.motion.rawValue])

        let withShadow = try StreetRenderGraph.makePlans(shadowEnabled: true)
        XCTAssertEqual(withShadow[false]?.orderedPassIdentifiers,
                       [StreetRenderPassID.shadow.rawValue, StreetRenderPassID.scene.rawValue])
        XCTAssertEqual(withShadow[true]?.orderedPassIdentifiers,
                       [StreetRenderPassID.shadow.rawValue, StreetRenderPassID.scene.rawValue,
                        StreetRenderPassID.motion.rawValue])
        XCTAssertEqual(withShadow[false]?.resourceLifetimes["shadow.depth"],
                       RenderGraphResourceLifetime(firstPassIndex: 0, lastPassIndex: 1))
        XCTAssertEqual(withShadow[true]?.resourceLifetimes["motion.vectors"],
                       RenderGraphResourceLifetime(firstPassIndex: 2, lastPassIndex: 2))
        XCTAssertEqual(withShadow[false]?.declaredAllocationByteCount, StreetDirectionalShadow.logicalTextureBytes)
        XCTAssertEqual(withShadow[false]?.allocationBudgetBytes, StreetRenderGraph.allocationBudgetBytes)
        XCTAssertGreaterThan(StreetRenderGraph.allocationBudgetBytes,
                             StreetDirectionalShadow.logicalTextureBytes,
                             "The logical texture budget must leave room for Metal heap allocation overhead.")
        XCTAssertEqual(withShadow[false]?.textureDescriptors["shadow.depth"],
                       RenderGraphTextureDescriptor(width: 512, height: 512, format: .depth32Float,
                                                    usage: [.renderTarget, .shaderRead]))
    }

    func testStreetRenderGraphBudgetsFullDirectionalShadowAtlas() throws {
        let noShadow = try StreetRenderGraph.makePlans(shadowMapCount: 0)
        XCTAssertNil(noShadow[false]?.textureDescriptors["shadow.depth"])
        XCTAssertEqual(noShadow[false]?.declaredAllocationByteCount, 0)
        XCTAssertEqual(noShadow[false]?.allocationBudgetBytes, 0)

        let oneMap = try StreetRenderGraph.makePlans(shadowMapCount: 1)
        XCTAssertEqual(oneMap[false]?.textureDescriptors["shadow.depth"],
                       RenderGraphTextureDescriptor(width: 512, height: 512, format: .depth32Float,
                                                    usage: [.renderTarget, .shaderRead]))
        XCTAssertEqual(oneMap[false]?.declaredAllocationByteCount, StreetDirectionalShadow.logicalTextureBytes)
        XCTAssertEqual(oneMap[false]?.allocationBudgetBytes, StreetRenderGraph.allocationBudgetBytes)

        let twoMaps = try StreetRenderGraph.makePlans(shadowMapCount: 2)
        XCTAssertEqual(twoMaps[false]?.textureDescriptors["shadow.depth"],
                       RenderGraphTextureDescriptor(width: 1_024, height: 512, format: .depth32Float,
                                                    usage: [.renderTarget, .shaderRead]))
        XCTAssertEqual(twoMaps[false]?.declaredAllocationByteCount, StreetDirectionalShadow.logicalTextureBytes * 2)
        XCTAssertEqual(twoMaps[false]?.allocationBudgetBytes, StreetRenderGraph.allocationBudgetBytes * 2)
    }

    func testStreetRenderGraphRejectsUnsupportedShadowMapCounts() {
        for count in [-1, StreetRenderGraph.maximumShadowMapCount + 1] {
            XCTAssertThrowsError(try StreetRenderGraph.makePlans(shadowMapCount: count)) {
                XCTAssertEqual($0 as? RenderGraphError, .invalidShadowMapCount(count))
            }
        }
    }

    func testTextureDescriptorsBoundDimensionsFormatsAndUsage() {
        let shadow = RenderGraphTextureDescriptor(width: 512, height: 512, format: .depth32Float,
                                                  usage: [.renderTarget, .shaderRead])
        XCTAssertEqual(shadow.logicalByteCount, 1_048_576)
        XCTAssertEqual(RenderGraphTextureDescriptor(width: 128, height: 64, format: .rgba16Float,
                                                    usage: .renderTarget).logicalByteCount, 65_536)
        XCTAssertEqual(RenderGraphTextureDescriptor(width: 128, height: 64, format: .rgba8UnormSRGB,
                                                    usage: .renderTarget).logicalByteCount, 32_768)
        XCTAssertEqual(RenderGraphTextureDescriptor(width: 8, height: 8, format: .r16Uint,
                                                    usage: .renderTarget).logicalByteCount, 128)
        XCTAssertNil(RenderGraphTextureDescriptor(width: 0, height: 1, format: .depth32Float,
                                                  usage: .renderTarget).logicalByteCount)
        XCTAssertNil(RenderGraphTextureDescriptor(width: 1, height: RenderGraphTextureDescriptor.maximumDimension + 1,
                                                  format: .rgba8Unorm, usage: .renderTarget).logicalByteCount)
        XCTAssertNil(RenderGraphTextureDescriptor(width: 8, height: 8, format: .depth32Float,
                                                  usage: .shaderRead).logicalByteCount)
        XCTAssertNil(RenderGraphTextureDescriptor(width: 8, height: 8, format: .rgba8Unorm,
                                                  usage: RenderGraphTextureUsage(rawValue: 0x80)).logicalByteCount)
    }

    func testTextureBytesAreIncludedInGraphBudgetBeforeAllocation() throws {
        let resource = RenderGraphResourceDescriptor(
            identifier: "target", allocationByteCount: nil,
            textureDescriptor: RenderGraphTextureDescriptor(width: 512, height: 512, format: .depth32Float,
                                                             usage: .renderTarget)
        )
        let plan = try RenderGraphPlan.compile(resources: [resource],
                                              passes: [RenderGraphPassDescriptor(identifier: "write", writes: ["target"])],
                                              allocationBudgetBytes: 1_048_576)
        XCTAssertEqual(plan.declaredAllocationByteCount, 1_048_576)
        XCTAssertEqual(plan.declaredNonTextureAllocationByteCount, 0)

        let mixedPlan = try RenderGraphPlan.compile(
            resources: [
                RenderGraphResourceDescriptor(identifier: "buffer", allocationByteCount: 128),
                RenderGraphResourceDescriptor(identifier: "texture", allocationByteCount: nil,
                                               textureDescriptor: RenderGraphTextureDescriptor(
                                                   width: 64, height: 64, format: .depth32Float,
                                                   usage: .renderTarget))
            ],
            passes: [RenderGraphPassDescriptor(identifier: "write", writes: ["buffer", "texture"])],
            allocationBudgetBytes: 16_512
        )
        XCTAssertEqual(mixedPlan.declaredAllocationByteCount, 16_512)
        XCTAssertEqual(mixedPlan.declaredNonTextureAllocationByteCount, 128)

        XCTAssertThrowsError(try RenderGraphPlan.compile(
            resources: [resource],
            passes: [RenderGraphPassDescriptor(identifier: "write", writes: ["target"])],
            allocationBudgetBytes: 1_048_575
        )) {
            XCTAssertEqual($0 as? RenderGraphError, .allocationBudgetExceeded(limit: 1_048_575))
        }
    }

    func testHeapSizeAlignmentIsChecked() {
        XCTAssertEqual(RenderGraphTextureAllocationMath.aligned(1024, to: 256), 1024)
        XCTAssertEqual(RenderGraphTextureAllocationMath.aligned(1025, to: 256), 1280)
        XCTAssertEqual(RenderGraphTextureAllocationMath.plannedHeapBytes([(4096, 4096), (16_384, 16_384)]), 32_768)
        XCTAssertNil(RenderGraphTextureAllocationMath.aligned(0, to: 256))
        XCTAssertNil(RenderGraphTextureAllocationMath.aligned(64, to: 0))
        XCTAssertNil(RenderGraphTextureAllocationMath.aligned(Int.max, to: Int.max - 1))
        XCTAssertNil(RenderGraphTextureAllocationMath.plannedHeapBytes([(Int.max, 1), (1, 1)]))
        XCTAssertEqual(RenderGraphTextureAllocationMath.combinedTotal(16_384, 32_768), 49_152)
        XCTAssertNil(RenderGraphTextureAllocationMath.combinedTotal(Int.max, 1))
    }

    func testRenderTargetSubresourceBoundsWithoutMetalDevice() {
        func valid(_ type: MTLTextureType, arrayLength: Int = 1, depth: Int = 1,
                   mipCount: Int = 1, level: Int = 0, slice: Int = 0, plane: Int = 0) -> Bool {
            RenderTargetSubresource.isValid(textureType: type, arrayLength: arrayLength, depth: depth,
                                            mipLevelCount: mipCount, level: level,
                                            slice: slice, depthPlane: plane)
        }

        XCTAssertTrue(valid(.typeCube, slice: 5))
        XCTAssertFalse(valid(.typeCube, slice: 6))
        XCTAssertFalse(valid(.typeCube, plane: 1))
        XCTAssertTrue(valid(.typeCubeArray, arrayLength: 2, slice: 11))
        XCTAssertFalse(valid(.typeCubeArray, arrayLength: 2, slice: 12))
        XCTAssertFalse(valid(.typeCubeArray, arrayLength: 2, plane: 1))
        XCTAssertFalse(valid(.typeCubeArray, arrayLength: Int.max, slice: Int.max))
        XCTAssertTrue(valid(.type3D, depth: 5, mipCount: 3, level: 1, plane: 1))
        XCTAssertFalse(valid(.type3D, depth: 5, mipCount: 3, level: 1, plane: 2))
        XCTAssertTrue(valid(.type3D, depth: 5, mipCount: 3, level: 2, plane: 0))
        XCTAssertFalse(valid(.type3D, depth: 5, mipCount: 3, level: 3, plane: 0))
        XCTAssertFalse(valid(.type2D, slice: 1))
        XCTAssertFalse(valid(.type2D, plane: 1))
        XCTAssertFalse(valid(.type2DArray, arrayLength: 2, plane: 1))
        XCTAssertFalse(valid(.type1D, plane: 1))
        XCTAssertTrue(RenderTargetSubresource.supportsActiveLayerCount(0))
        XCTAssertTrue(RenderTargetSubresource.supportsActiveLayerCount(1))
        XCTAssertFalse(RenderTargetSubresource.supportsActiveLayerCount(2))
        XCTAssertFalse(RenderTargetSubresource.supportsActiveLayerCount(-1))
    }

    func testMetalTextureAllocationUsesValidatedTrackedHeap() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable for render-graph heap allocation")
        }
        let descriptor = RenderGraphTextureDescriptor(width: 64, height: 64, format: .depth32Float,
                                                      usage: [.renderTarget, .shaderRead])
        let plan = try RenderGraphPlan.compile(
            resources: [RenderGraphResourceDescriptor(identifier: "depth", allocationByteCount: nil,
                                                       textureDescriptor: descriptor)],
            passes: [RenderGraphPassDescriptor(identifier: "shadow", writes: ["depth"])],
            allocationBudgetBytes: 1_048_576
        )
        let allocation = try XCTUnwrap(try plan.allocateTextures(device: device))
        let texture = try XCTUnwrap(allocation.texture(identifier: "depth"))
        XCTAssertTrue(descriptor.matches(texture))
        XCTAssertEqual(allocation.heap.hazardTrackingMode, .tracked)
        XCTAssertLessThanOrEqual(allocation.plannedHeapBytes, 1_048_576)
        XCTAssertLessThanOrEqual(allocation.actualHeapBytes, 1_048_576)
        XCTAssertLessThanOrEqual(texture.allocatedSize, allocation.actualHeapBytes)

        let shadowPlan = try XCTUnwrap(StreetRenderGraph.makePlans(shadowEnabled: true)[false])
        let shadowAllocation = try XCTUnwrap(try shadowPlan.allocateTextures(device: device))
        let shadowTexture = try XCTUnwrap(shadowAllocation.texture(identifier: "shadow.depth"))
        XCTAssertEqual(shadowTexture.width, StreetDirectionalShadow.resolution)
        XCTAssertEqual(shadowTexture.height, StreetDirectionalShadow.resolution)
        XCTAssertLessThanOrEqual(shadowAllocation.actualHeapBytes, shadowPlan.allocationBudgetBytes)
    }

    func testMetalTargetBindingsValidateMipSliceDepthAndAttachments() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable for render-target binding validation")
        }
        let renderer = try StreetRenderer(device: device, color: .bgra8Unorm_srgb)
        let scene = StreetSimulation(layout: .testStreet).snapshot

        func texture(format: MTLPixelFormat, mipmapped: Bool = false, arrayLength: Int = 1,
                     type: MTLTextureType = .type2D, depth: Int = 1) throws -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: 64, height: 64,
                                                                       mipmapped: mipmapped)
            descriptor.textureType = type
            descriptor.arrayLength = arrayLength
            descriptor.depth = depth
            descriptor.storageMode = .private
            descriptor.usage = .renderTarget
            return try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        }

        func pass(color: any MTLTexture, depth: any MTLTexture, level: Int = 0, slice: Int = 0,
                  colorDepthPlane: Int = 0, depthDepthPlane: Int = 0,
                  arrayLength: Int = 0, width: Int = 0, height: Int = 0) -> MTLRenderPassDescriptor {
            let descriptor = MTLRenderPassDescriptor()
            descriptor.colorAttachments[0].texture = color
            descriptor.colorAttachments[0].level = level
            descriptor.colorAttachments[0].slice = slice
            descriptor.colorAttachments[0].depthPlane = colorDepthPlane
            descriptor.colorAttachments[0].loadAction = .clear
            descriptor.colorAttachments[0].storeAction = .store
            descriptor.depthAttachment.texture = depth
            descriptor.depthAttachment.level = level
            descriptor.depthAttachment.slice = slice
            descriptor.depthAttachment.depthPlane = depthDepthPlane
            descriptor.depthAttachment.loadAction = .clear
            descriptor.depthAttachment.storeAction = .dontCare
            descriptor.depthAttachment.clearDepth = 1
            descriptor.renderTargetArrayLength = arrayLength
            descriptor.renderTargetWidth = width
            descriptor.renderTargetHeight = height
            return descriptor
        }

        let mipColor = try texture(format: .bgra8Unorm_srgb, mipmapped: true)
        let mipDepth = try texture(format: StreetRenderer.depthFormat, mipmapped: true)
        let mipCommand = try XCTUnwrap(renderer.queue.makeCommandBuffer())
        let mipPass = pass(color: mipColor, depth: mipDepth, level: 1, width: 32, height: 32)
        XCTAssertTrue(StreetRenderer.hasCompatibleRenderTargets(mipPass, colorFormat: .bgra8Unorm_srgb))
        XCTAssertTrue(renderer.encode(scene: scene, aspect: 1, pass: mipPass, command: mipCommand))
        mipCommand.commit()
        mipCommand.waitUntilCompleted()
        XCTAssertEqual(mipCommand.status, .completed)

        let arrayColor = try texture(format: .bgra8Unorm_srgb, arrayLength: 2, type: .type2DArray)
        let arrayDepth = try texture(format: StreetRenderer.depthFormat, arrayLength: 2, type: .type2DArray)
        let arrayCommand = try XCTUnwrap(renderer.queue.makeCommandBuffer())
        let arrayPass = pass(color: arrayColor, depth: arrayDepth, slice: 1, arrayLength: 1,
                             width: 64, height: 64)
        XCTAssertTrue(StreetRenderer.hasCompatibleRenderTargets(arrayPass, colorFormat: .bgra8Unorm_srgb))
        XCTAssertTrue(renderer.encode(scene: scene, aspect: 1, pass: arrayPass, command: arrayCommand))
        arrayCommand.commit()
        arrayCommand.waitUntilCompleted()
        XCTAssertEqual(arrayCommand.status, .completed)

        let invalidColorPlane = pass(color: arrayColor, depth: arrayDepth, colorDepthPlane: 1,
                                      width: 64, height: 64)
        XCTAssertFalse(StreetRenderer.hasCompatibleRenderTargets(invalidColorPlane,
                                                                 colorFormat: .bgra8Unorm_srgb))
        let invalidDepthAttachmentPlane = pass(color: arrayColor, depth: arrayDepth, depthDepthPlane: 1,
                                               width: 64, height: 64)
        XCTAssertFalse(StreetRenderer.hasCompatibleRenderTargets(invalidDepthAttachmentPlane,
                                                                 colorFormat: .bgra8Unorm_srgb))

        let outOfRangeSlice = pass(color: arrayColor, depth: arrayDepth, slice: 2, arrayLength: 1,
                                   width: 64, height: 64)
        XCTAssertFalse(StreetRenderer.hasCompatibleRenderTargets(outOfRangeSlice, colorFormat: .bgra8Unorm_srgb))
        let unsupportedLayeredPass = pass(color: arrayColor, depth: arrayDepth, slice: 0, arrayLength: 2,
                                          width: 64, height: 64)
        XCTAssertFalse(StreetRenderer.hasCompatibleRenderTargets(unsupportedLayeredPass,
                                                                  colorFormat: .bgra8Unorm_srgb))

        let volumeColor = try texture(format: .bgra8Unorm_srgb, type: .type3D, depth: 2)
        let volumeDepth = try texture(format: StreetRenderer.depthFormat)
        let volumePass = pass(color: volumeColor, depth: volumeDepth, colorDepthPlane: 1, width: 64, height: 64)
        XCTAssertTrue(StreetRenderer.hasCompatibleRenderTargets(volumePass, colorFormat: .bgra8Unorm_srgb))
        let invalidDepthPlane = pass(color: volumeColor, depth: volumeDepth, colorDepthPlane: 2,
                                     width: 64, height: 64)
        XCTAssertFalse(StreetRenderer.hasCompatibleRenderTargets(invalidDepthPlane,
                                                                  colorFormat: .bgra8Unorm_srgb))

        let baseColor = try texture(format: .bgra8Unorm_srgb)
        let baseDepth = try texture(format: StreetRenderer.depthFormat)
        let extraColor = try texture(format: .bgra8Unorm_srgb)
        let extraAttachmentPass = pass(color: baseColor, depth: baseDepth)
        extraAttachmentPass.colorAttachments[1].texture = extraColor
        XCTAssertFalse(StreetRenderer.hasCompatibleRenderTargets(extraAttachmentPass, colorFormat: .bgra8Unorm_srgb))
        let stencilPass = pass(color: baseColor, depth: baseDepth)
        stencilPass.stencilAttachment.texture = baseDepth
        XCTAssertFalse(StreetRenderer.hasCompatibleRenderTargets(stencilPass, colorFormat: .bgra8Unorm_srgb))
    }
}
