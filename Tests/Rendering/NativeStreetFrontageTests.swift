import AegisAssets
import AegisCore
import AegisMetal
@testable import AegisPlatform
import Metal
import XCTest

final class NativeStreetFrontageTests: XCTestCase {
    private static func material(index: Int) -> StreetFrontageMaterial {
        StreetFrontageMaterial(buildingIndex: index,
            baseColor: SceneMesh.BaseColor(width: 2, height: 2,
                                           rgba: [230, 35, 20, 255, 180, 70, 20, 255,
                                                  200, 50, 20, 255, 220, 80, 30, 255])!,
            metallicRoughnessMap: SceneMesh.LinearTexture(width: 2, height: 2,
                                                          rgba: [0, 200, 0, 255, 0, 220, 0, 255,
                                                                 0, 190, 0, 255, 0, 210, 0, 255])!,
            factors: SceneMesh.MetallicRoughness(metallic: 1, roughness: 1)!, metersPerTile: 2)!
    }

    func testHostForwardsInvalidSelectionBeforeDeviceAllocation() async throws {
        try await MainActor.run {
            let invalid = Application(layout: .testStreet, title: "Test", presentation: nil, decoration: nil,
                                      pointLight: nil, frontageMaterial: Self.material(index: 10))
            XCTAssertThrowsError(try invalid.makeRenderer(device: nil)) { error in
                guard case RenderError.badCommand = error else { return XCTFail("Expected rejected frontage, got \(error)") }
            }
            let defaultHost = Application(layout: .testStreet, title: "Test", presentation: nil, decoration: nil,
                                          pointLight: nil)
            XCTAssertThrowsError(try defaultHost.makeRenderer(device: nil)) { error in
                guard case RenderError.unavailable = error else { return XCTFail("Expected unavailable device, got \(error)") }
            }
        }
    }

    func testPublicProbeForwardsRejectedSelectionWithoutCreatingWindow() async throws {
        try await MainActor.run {
            guard ProcessInfo.processInfo.environment["AEGIS_TEST_NATIVE_PROBE"] == "1" else {
                throw XCTSkip("Set AEGIS_TEST_NATIVE_PROBE=1 for the non-foreground AppKit integration probe")
            }
            guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal device unavailable") }
            do {
                _ = try NativeStreetApp.probeWindow(layout: .testStreet, title: "Test", frontageMaterial: Self.material(index: 10))
                XCTFail("The public probe silently dropped an invalid frontage selection")
            } catch {
                guard case RenderError.badCommand = error else { return XCTFail("Expected rejected frontage, got \(error)") }
            }
        }
    }

    func testHostRendererActuallyRendersMappedFrontage() async throws {
        try await MainActor.run {
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
            let option = Self.material(index: 5)
            // The renderer owns its textures after the temporary delegate is gone.
            let hostDefault = try Application(layout: .testStreet, title: "Test", presentation: nil,
                                              decoration: nil, pointLight: nil).makeRenderer(device: device)
            let hostMapped = try Application(layout: .testStreet, title: "Test", presentation: nil,
                                             decoration: nil, pointLight: nil, frontageMaterial: option)
                .makeRenderer(device: device)
            let directDefault = try StreetRenderer(device: device, color: .bgra8Unorm_srgb, layout: .testStreet)
            let directMapped = try StreetRenderer(device: device, color: .bgra8Unorm_srgb, layout: .testStreet,
                                                  frontageMaterial: option)
            var scene = StreetSimulation(layout: .testStreet).snapshot
            scene.player.heading = .pi / 2

            func render(_ renderer: StreetRenderer, scene: SceneSnapshot) throws -> Data {
                let size = 256, row = size * 4
                let color = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
                                                                       width: size, height: size, mipmapped: false)
                color.usage = .renderTarget; color.storageMode = .private
                let depth = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: StreetRenderer.depthFormat,
                                                                       width: size, height: size, mipmapped: false)
                depth.usage = .renderTarget; depth.storageMode = .private
                let target = try XCTUnwrap(device.makeTexture(descriptor: color))
                let depthTarget = try XCTUnwrap(device.makeTexture(descriptor: depth))
                let buffer = try XCTUnwrap(device.makeBuffer(length: row * size, options: .storageModeShared))
                let command = try XCTUnwrap(renderer.queue.makeCommandBuffer())
                let pass = MTLRenderPassDescriptor()
                pass.colorAttachments[0].texture = target; pass.colorAttachments[0].loadAction = .clear
                pass.colorAttachments[0].storeAction = .store; pass.colorAttachments[0].clearColor = StreetRenderer.sky
                pass.depthAttachment.texture = depthTarget; pass.depthAttachment.loadAction = .clear
                pass.depthAttachment.storeAction = .dontCare; pass.depthAttachment.clearDepth = 1
                XCTAssertTrue(renderer.encode(scene: scene, aspect: 1, pass: pass, command: command))
                let blit = try XCTUnwrap(command.makeBlitCommandEncoder())
                blit.copy(from: target, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                          sourceSize: .init(width: size, height: size, depth: 1), to: buffer, destinationOffset: 0,
                          destinationBytesPerRow: row, destinationBytesPerImage: row * size)
                blit.endEncoding(); command.commit(); command.waitUntilCompleted()
                XCTAssertEqual(command.status, .completed)
                return Data(bytes: buffer.contents(), count: row * size)
            }
            let defaultPixels = try render(hostDefault, scene: scene), mappedPixels = try render(hostMapped, scene: scene)
            XCTAssertEqual(defaultPixels, try render(directDefault, scene: scene))
            XCTAssertEqual(mappedPixels, try render(directMapped, scene: scene))
            let changed = stride(from: 0, to: defaultPixels.count, by: 4).reduce(0) { count, i in
                count + (defaultPixels[i..<(i + 4)] == mappedPixels[i..<(i + 4)] ? 0 : 1)
            }
            XCTAssertGreaterThan(changed, 1000, "The selected frontage must affect real offscreen pixels")
            let hostFiltered = try Application(layout: .testStreet, title: "Test", presentation: nil,
                                               decoration: nil, pointLight: nil, frontageMaterial: option,
                                               filterStreetGrain: true).makeRenderer(device: device)
            let directFiltered = try StreetRenderer(device: device, color: .bgra8Unorm_srgb,
                                                    layout: .testStreet, frontageMaterial: option,
                                                    filterStreetGrain: true)
            let filteredPixels = try render(hostFiltered, scene: scene)
            XCTAssertEqual(filteredPixels, try render(directFiltered, scene: scene))
            XCTAssertNotEqual(filteredPixels, mappedPixels)
            XCTAssertEqual(mappedPixels, try render(hostMapped, scene: scene))
            let probePixels = (0..<512).map { index in
                index / 32 < 8 ? SIMD3<Float>(3.0, 1.2, 0.4) : SIMD3<Float>(0.08, 0.12, 0.22)
            }
            let probe = try XCTUnwrap(StreetDiffuseEnvironmentProbe(width: 32, height: 16, linearRGB: probePixels))
            let hostProbe = try Application(layout: .testStreet, title: "Test", presentation: nil,
                                            decoration: nil, pointLight: nil,
                                            frontageMaterial: option, diffuseProbe: probe).makeRenderer(device: device)
            let directProbe = try StreetRenderer(device: device, color: .bgra8Unorm_srgb, layout: .testStreet,
                                                 frontageMaterial: option, diffuseProbe: probe)
            let probeOutput = try render(hostProbe, scene: scene)
            XCTAssertEqual(probeOutput, try render(directProbe, scene: scene))
            let probeChanged = stride(from: 0, to: probeOutput.count, by: 4).reduce(0) { count, i in
                count + (mappedPixels[i..<(i + 4)] == probeOutput[i..<(i + 4)] ? 0 : 1)
            }
            XCTAssertGreaterThan(probeChanged, 1000, "Image diffuse lighting must reach the selected mapped frontage")
            // Match the bundled lab's initial camera and the CLI's synthetic tile.
            let labOption = StreetFrontageMaterial(buildingIndex: 4,
                baseColor: SceneMesh.BaseColor(width: 2, height: 2,
                                               rgba: [180, 140, 110, 255, 155, 120, 95, 255,
                                                      165, 128, 100, 255, 190, 150, 120, 255])!,
                metallicRoughnessMap: SceneMesh.LinearTexture(width: 2, height: 2,
                                                              rgba: [0, 180, 0, 255, 0, 220, 0, 255,
                                                                     0, 190, 0, 255, 0, 210, 0, 255])!,
                factors: SceneMesh.MetallicRoughness(metallic: 1, roughness: 1)!, metersPerTile: 2)!
            let labHost = try Application(layout: .testStreet, title: "Test", presentation: nil,
                                          decoration: nil, pointLight: nil, frontageMaterial: labOption)
                .makeRenderer(device: device)
            let labDirect = try StreetRenderer(device: device, color: .bgra8Unorm_srgb, layout: .testStreet,
                                               frontageMaterial: labOption)
            let labScene = StreetSimulation(layout: .testStreet).snapshot
            let labBase = try render(hostDefault, scene: labScene), labPixels = try render(labHost, scene: labScene)
            XCTAssertEqual(labPixels, try render(labDirect, scene: labScene))
            let labChanged = stride(from: 0, to: labBase.count, by: 4).reduce(0) { count, i in
                count + (labBase[i..<(i + 4)] == labPixels[i..<(i + 4)] ? 0 : 1)
            }
            XCTAssertGreaterThan(labChanged, 100, "The native lab's initial view must show the mapped frontage")
            let roomBounds = Bounds([9, -6], [16, 6])
            let room = try XCTUnwrap(StreetInterior(bounds: roomBounds, doorCenter: 0, doorWidth: 2.2))
            let roomLayout = StreetLayout(footprint: Bounds([-25, -44], [25, 16]), buildings: [roomBounds],
                                          playerStart: [4, 0], carStart: [-20, 14], goal: [0, -32], interiors: [0: room])
            let roomOption = Self.material(index: 0)
            let roomHost = try Application(layout: roomLayout, title: "Test", presentation: nil,
                                           decoration: nil, pointLight: nil, frontageMaterial: roomOption)
                .makeRenderer(device: device)
            let roomDirect = try StreetRenderer(device: device, color: .bgra8Unorm_srgb, layout: roomLayout,
                                                 frontageMaterial: roomOption)
            let roomBase = try StreetRenderer(device: device, color: .bgra8Unorm_srgb, layout: roomLayout)
            var roomScene = StreetSimulation(layout: roomLayout).snapshot
            roomScene.player.heading = .pi / 2
            let roomPixels = try render(roomHost, scene: roomScene)
            XCTAssertEqual(roomPixels, try render(roomDirect, scene: roomScene))
            let roomPlain = try render(roomBase, scene: roomScene)
            let roomChanged = stride(from: 0, to: roomPlain.count, by: 4).reduce(0) { count, i in
                count + (roomPlain[i..<(i + 4)] == roomPixels[i..<(i + 4)] ? 0 : 1)
            }
            XCTAssertGreaterThan(roomChanged, 100, "The native host must render the selected room frontage")
            print("Native host mapped frontage integration: \(changed) solid, \(labChanged) lab and \(roomChanged) room pixels changed; direct controls match.")
        }
    }

    func testNativeHostRendersDiffuseProbeMaterial() async throws {
        try await MainActor.run {
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
            var file = Data("#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 4 +X 8\n".utf8)
            for _ in 0..<4 {
                file.append(contentsOf: [2, 2, 0, 8, 136, 192, 136, 192, 136, 192, 136, 129])
            }
            let image = try RadianceEnvironmentImage.decodeLinearSRGB(file)
            let probe = try XCTUnwrap(StreetDiffuseEnvironmentProbe(
                width: image.width, height: image.height, linearRGB: image.linearRGB))
            let expected = try XCTUnwrap(StreetDiffuseEnvironmentProbe(
                width: 8, height: 4, linearRGB: [SIMD3<Float>](repeating: .init(repeating: 1.50390625), count: 32)))
            let vertices = [SceneMesh.Vertex(position: [-4, -1, 9], normal: [0, 0, 1]),
                            SceneMesh.Vertex(position: [4, -1, 9], normal: [0, 0, 1]),
                            SceneMesh.Vertex(position: [4, 6, 9], normal: [0, 0, 1]),
                            SceneMesh.Vertex(position: [-4, 6, 9], normal: [0, 0, 1])]
            let factors = try XCTUnwrap(SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.8))
            let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2, 0, 2, 3],
                                               linearColor: [0.7, 0.7, 0.7], metallicRoughness: factors))
            let host = try Application(layout: .testStreet, title: "Test", presentation: nil,
                                       decoration: mesh, pointLight: nil, diffuseProbe: probe)
                .makeRenderer(device: device)
            let direct = try StreetRenderer(device: device, color: .bgra8Unorm_srgb, layout: .testStreet,
                                            decoration: mesh, diffuseProbe: expected)
            let baseline = try StreetRenderer(device: device, color: .bgra8Unorm_srgb,
                                              layout: .testStreet, decoration: mesh)
            let scene = StreetSimulation(layout: .testStreet).snapshot
            func render(_ renderer: StreetRenderer) throws -> Data {
                let size = 256, rowBytes = size * 4
                let colorDescriptor = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .bgra8Unorm_srgb, width: size, height: size, mipmapped: false)
                colorDescriptor.usage = .renderTarget; colorDescriptor.storageMode = .private
                let depthDescriptor = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: StreetRenderer.depthFormat, width: size, height: size, mipmapped: false)
                depthDescriptor.usage = .renderTarget; depthDescriptor.storageMode = .private
                let color = try XCTUnwrap(device.makeTexture(descriptor: colorDescriptor))
                let depth = try XCTUnwrap(device.makeTexture(descriptor: depthDescriptor))
                let readback = try XCTUnwrap(device.makeBuffer(length: rowBytes * size, options: .storageModeShared))
                let command = try XCTUnwrap(renderer.queue.makeCommandBuffer())
                let pass = MTLRenderPassDescriptor()
                pass.colorAttachments[0].texture = color
                pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
                pass.colorAttachments[0].clearColor = StreetRenderer.sky
                pass.depthAttachment.texture = depth
                pass.depthAttachment.loadAction = .clear; pass.depthAttachment.storeAction = .dontCare
                pass.depthAttachment.clearDepth = 1
                XCTAssertTrue(renderer.encode(scene: scene, aspect: 1, pass: pass, command: command))
                let copy = try XCTUnwrap(command.makeBlitCommandEncoder())
                copy.copy(from: color, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                          sourceSize: .init(width: size, height: size, depth: 1), to: readback,
                          destinationOffset: 0, destinationBytesPerRow: rowBytes,
                          destinationBytesPerImage: rowBytes * size)
                copy.endEncoding(); command.commit(); command.waitUntilCompleted()
                XCTAssertEqual(command.status, .completed)
                return Data(bytes: readback.contents(), count: rowBytes * size)
            }
            let hostPixels = try render(host)
            XCTAssertEqual(hostPixels, try render(direct))
            let baselinePixels = try render(baseline)
            let changed = stride(from: 0, to: hostPixels.count, by: 4).reduce(0) { count, index in
                count + (hostPixels[index..<(index + 4)] == baselinePixels[index..<(index + 4)] ? 0 : 1)
            }
            XCTAssertGreaterThan(changed, 100, "The native host must forward the diffuse probe to its renderer")
        }
    }
}
