import AegisCore
import AegisMetal
import Foundation
import Metal
import simd
import XCTest

final class RegisteredMeshMotionTests: XCTestCase {
    func testProjectionUsesCameraAndRigidPoseWithConservativeControls() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let side = 128
        let rect: [SIMD3<Float>] = [[-1, 1, 0], [1, 1, 0], [1, 3, 0], [-1, 3, 0]]
        let mesh = try XCTUnwrap(SceneMesh(vertices: rect.map { .init(position: $0, normal: [0, 0, 1]) },
                                           indices: [0, 1, 2, 0, 2, 3], linearColor: [1, 0, 0]))
        let handle = SceneMeshResourceTable.Handle(rawValue: 1)
        let table = try XCTUnwrap(SceneMeshResourceTable([.init(handle: handle, mesh: mesh)]))
        let occluderMesh = try XCTUnwrap(SceneMesh(vertices: mesh.vertices, indices: mesh.indices, linearColor: [0, 1, 0]))
        let renderer = try StreetRenderer(device: device, color: ToneMapPass.outputFormat,
                                          decoration: occluderMesh, meshTable: table)
        XCTAssertThrowsError(try RegisteredMeshMotionDiagnostic(device: device, width: Int.max, height: 1))
        let diagnostic = try RegisteredMeshMotionDiagnostic(device: device, width: side, height: side)
        let plan = try XCTUnwrap(OffscreenFramePlan(width: side, height: side, maximumBufferBytes: device.maxBufferLength,
                                                    budgetBytes: 1024 * 1024))
        let bindings = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        let count = side * side
        let vectorStride = side * MemoryLayout<SIMD4<Float>>.stride
        let readback = try XCTUnwrap(device.makeBuffer(length: vectorStride * side, options: .storageModeShared))

        typealias Placement = BoxSceneSnapshot.MeshPlacement
        typealias Frame = RegisteredMeshMotionDiagnostic.Frame
        func scene(x: Float, heading: Float, eye: SIMD3<Float>, id: UInt64 = 9,
                   boxes: [BoxSceneSnapshot.Box] = []) throws -> BoxSceneSnapshot {
            let placement = try XCTUnwrap(Placement(translation: [x, 0, 90], headingRadians: heading,
                                                      resource: handle, actorID: .init(rawValue: id)))
            return try XCTUnwrap(BoxSceneSnapshot(eye: eye, target: [0, 2, 90], boxes: boxes,
                                                  meshPlacements: [placement]))
        }
        func render(_ scene: BoxSceneSnapshot, previous: Frame?,
                    probe: RegisteredMeshMotionDiagnostic? = nil,
                    alternateRenderer: StreetRenderer? = nil) throws -> (Frame, [SIMD4<Float>], Data) {
            let active = probe ?? diagnostic
            let drawRenderer = alternateRenderer ?? renderer
            let pass = bindings.makeScenePass()
            pass.depthAttachment.storeAction = .store
            let command = try XCTUnwrap(drawRenderer.queue.makeCommandBuffer())
            let frame = try XCTUnwrap(drawRenderer.encodeRegisteredMeshMotion(snapshot: scene, pass: pass, command: command,
                                                                          diagnostic: active, previous: previous))
            let blit = try XCTUnwrap(command.makeBlitCommandEncoder())
            blit.copy(from: active.texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                      sourceSize: .init(width: side, height: side, depth: 1), to: readback,
                      destinationOffset: 0, destinationBytesPerRow: vectorStride,
                      destinationBytesPerImage: vectorStride * side)
            blit.endEncoding()
            try bindings.encodeReadback(command)
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            let vec = readback.contents().bindMemory(to: SIMD4<Float>.self, capacity: count)
            let pixels = Data(bytes: bindings.readback.contents(), count: plan.readbackBytes)
            return (frame, Array(UnsafeBufferPointer(start: vec, count: count)), pixels)
        }
        let oldScene = try scene(x: -0.65, heading: -0.1, eye: [0, 2, 96])
        let newScene = try scene(x: 0.45, heading: 0.4, eye: [0.8, 2.3, 96.4])
        let (old, initial, _) = try render(oldScene, previous: nil)
        XCTAssertTrue(initial.allSatisfy { $0 == .zero })
        let (current, vectors, pixels) = try render(newScene, previous: old)
        let eligible = vectors.indices.filter { vectors[$0].z == 1 }
        XCTAssertGreaterThan(eligible.count, 700)
        XCTAssertTrue(vectors.allSatisfy { ($0.z == 1 && ($0.w == 0 || $0.w == 1)) || $0 == .zero })

        let oldPlacement = try XCTUnwrap(oldScene.meshPlacements?.first)
        let newPlacement = try XCTUnwrap(newScene.meshPlacements?.first)
        let previousCamera = OracleCamera(oldScene, side: side)
        let currentCamera = OracleCamera(newScene, side: side)
        let planeOrigin = double(newPlacement.translation)
        let newAngle = Double(newPlacement.headingRadians), oldAngle = Double(oldPlacement.headingRadians)
        let planeNormal = SIMD3<Double>(-sin(newAngle), 0, cos(newAngle))
        var maximumError = 0.0
        for index in eligible {
            let pixel = SIMD2<Double>(Double(index % side) + 0.5, Double(index / side) + 0.5)
            let ray = currentCamera.ray(pixel)
            let distance = simd_dot(planeOrigin - currentCamera.eye, planeNormal) / simd_dot(ray, planeNormal)
            let local = rotate(currentCamera.eye + distance * ray - planeOrigin, angle: -newAngle)
            let priorPoint = double(oldPlacement.translation) + rotate(local, angle: oldAngle)
            let expected = previousCamera.project(priorPoint) - pixel
            let actual = SIMD2<Double>(Double(vectors[index].x), Double(vectors[index].y))
            maximumError = max(maximumError, simd_length(actual - expected))
        }
        XCTAssertLessThan(maximumError, 0.005)
        let (_, stationary, _) = try render(newScene, previous: current)
        XCTAssertEqual(stationary.filter { $0.z == 1 }.count, eligible.count)
        let historyCount = stationary.filter { $0.w == 1 }.count
        XCTAssertGreaterThan(historyCount, 900)
        let shape = Set(eligible)
        let interior = eligible.filter { index in
            (-1...1).allSatisfy { y in (-1...1).allSatisfy { x in shape.contains(index + y * side + x) } }
        }
        XCTAssertEqual(stationary.indices.filter { stationary[$0].w == 1 }, interior)
        XCTAssertLessThan(stationary.map { simd_length(SIMD2($0.x, $0.y)) }.max() ?? .infinity, 0.005)
        let reference = try RegisteredMeshMotionDiagnostic(device: device, width: side, height: side,
                                                            encoding: .unpackedReference)
        let (referenceOld, _, _) = try render(oldScene, previous: nil, probe: reference)
        let (referenceCurrent, referenceVectors, referenceColor) = try render(newScene, previous: referenceOld,
                                                                             probe: reference)
        XCTAssertEqual(vectors, referenceVectors)
        XCTAssertEqual(pixels, referenceColor)
        XCTAssertEqual(stationary, try render(newScene, previous: referenceCurrent, probe: reference).1)
        XCTAssertEqual(RegisteredMeshMotionDiagnostic.SurfaceEncoding.packed.logicalBytesPerPixel, 26)
        XCTAssertEqual(RegisteredMeshMotionDiagnostic.SurfaceEncoding.unpackedReference.logicalBytesPerPixel, 34)

        let outside = try scene(x: 50, heading: 0, eye: oldScene.eye)
        let (outsideFrame, _, _) = try render(outside, previous: nil)
        XCTAssertTrue(try render(newScene, previous: outsideFrame).1.allSatisfy { $0 == .zero })
        XCTAssertTrue(try render(newScene, previous: current).1.allSatisfy { $0 == .zero }, "Stale receipt")
        func seed() throws -> Frame { try render(newScene, previous: nil).0 }
        let newActor = try scene(x: 0.45, heading: 0.4, eye: newScene.eye, id: 10)
        XCTAssertTrue(try render(newActor, previous: seed()).1.allSatisfy { $0 == .zero })
        let recreated = try RegisteredMeshMotionDiagnostic(device: device, width: side, height: side)
        XCTAssertTrue(try render(newScene, previous: current, probe: recreated).1.allSatisfy { $0 == .zero })

        let cover = try XCTUnwrap(BoxSceneSnapshot.Box(center: [0, 2, 92], size: [5, 5, 0.3], linearColor: [0, 1, 0]))
        let covered = try scene(x: 0.45, heading: 0.4, eye: newScene.eye, boxes: [cover])
        let (coveredFrame, hidden, _) = try render(covered, previous: seed())
        XCTAssertTrue(hidden.allSatisfy { $0 == .zero })
        let (_, reveal, _) = try render(newScene, previous: coveredFrame)
        XCTAssertEqual(reveal.filter { $0.z == 1 }.count, eligible.count)
        XCTAssertTrue(reveal.allSatisfy { $0.w == 0 })

        func plainPixels(_ scene: BoxSceneSnapshot) throws -> Data {
            let command = try XCTUnwrap(renderer.queue.makeCommandBuffer())
            XCTAssertTrue(renderer.encode(snapshot: scene, aspect: 1, pass: bindings.makeScenePass(), command: command))
            try bindings.encodeReadback(command)
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            return Data(bytes: bindings.readback.contents(), count: plan.readbackBytes)
        }
        XCTAssertEqual(pixels, try plainPixels(newScene))
        let emptyScene = try XCTUnwrap(BoxSceneSnapshot(eye: newScene.eye, target: newScene.target,
                                                        boxes: [], meshPlacements: []))
        let emptyPixels = try plainPixels(emptyScene)
        let colorMask = (0..<count).filter { index in
            let start = index * 4
            return (start..<(start + 3)).contains { pixels[$0] != emptyPixels[$0] }
        }
        XCTAssertEqual(eligible, colorMask)

        let otherActor = try XCTUnwrap(Placement(translation: [0.45, -2, 92], uniformScale: 2,
                                                  resource: handle, actorID: .init(rawValue: 10)))
        let otherFirst = try XCTUnwrap(BoxSceneSnapshot(eye: newScene.eye, target: newScene.target, boxes: [],
                                                        meshPlacements: [otherActor, newPlacement]))
        let (otherFrame, _, _) = try render(otherFirst, previous: nil)
        let (_, otherReveal, _) = try render(newScene, previous: otherFrame)
        XCTAssertEqual(otherReveal.filter { $0.z == 1 }.count, eligible.count)
        XCTAssertTrue(otherReveal.allSatisfy { $0.w == 0 })

        let sideActor = try XCTUnwrap(Placement(translation: [-3.2, 0, 90], resource: handle,
                                                 actorID: .init(rawValue: 10)))
        let firstOrder = try XCTUnwrap(BoxSceneSnapshot(eye: newScene.eye, target: newScene.target, boxes: [],
                                                        meshPlacements: [sideActor, newPlacement]))
        let secondOrder = try XCTUnwrap(BoxSceneSnapshot(eye: newScene.eye, target: newScene.target, boxes: [],
                                                         meshPlacements: [newPlacement, sideActor]))
        let (orderedFrame, _, _) = try render(firstOrder, previous: nil)
        let (_, reordered, _) = try render(secondOrder, previous: orderedFrame)
        XCTAssertEqual(eligible.filter { reordered[$0].w == 1 }, interior)
        XCTAssertGreaterThan(reordered.filter { $0.w == 1 }.count, historyCount)

        let coplanar = try XCTUnwrap(Placement(translation: newPlacement.translation, headingRadians: newPlacement.headingRadians))
        let overlay = try XCTUnwrap(BoxSceneSnapshot(eye: newScene.eye, target: newScene.target,
                                                     boxes: [], meshPlacements: [coplanar, newPlacement]))
        let onlyCover = try XCTUnwrap(BoxSceneSnapshot(eye: newScene.eye, target: newScene.target,
                                                       boxes: [], meshPlacements: [coplanar]))
        let (_, tiedVectors, tiedPixels) = try render(overlay, previous: seed())
        XCTAssertEqual(tiedPixels, try plainPixels(onlyCover))
        XCTAssertNotEqual(tiedPixels, pixels)
        XCTAssertEqual(tiedVectors.filter { $0.z == 1 }.count, 0, "Depth ties must suppress motion")

        let behind = try XCTUnwrap(Placement(translation: newPlacement.translation - [0, 0, 0.3],
                                              headingRadians: newPlacement.headingRadians))
        let separated = try XCTUnwrap(BoxSceneSnapshot(eye: newScene.eye, target: newScene.target,
                                                       boxes: [], meshPlacements: [behind, newPlacement]))
        XCTAssertEqual(try render(separated, previous: seed()).1, stationary)
        let untrackedInstance = try XCTUnwrap(Placement(translation: newPlacement.translation,
                                                         headingRadians: newPlacement.headingRadians, resource: handle))
        let duplicateSurface = try XCTUnwrap(BoxSceneSnapshot(eye: newScene.eye, target: newScene.target,
                                                              boxes: [], meshPlacements: [untrackedInstance, newPlacement]))
        XCTAssertTrue(try render(duplicateSurface, previous: seed()).1.allSatisfy { $0 == .zero })

        let invalid = bindings.makeScenePass()
        let invalidCommand = try XCTUnwrap(renderer.queue.makeCommandBuffer())
        XCTAssertNil(renderer.encodeRegisteredMeshMotion(snapshot: newScene, pass: invalid, command: invalidCommand,
                                                          diagnostic: diagnostic, previous: current))
        let combinedProbe = try RegisteredMeshMotionDiagnostic(device: device, width: side, height: side,
                                                                includeStaticProjections: true)
        func streetScene(eye: SIMD3<Float>, x: Float, boxes: [BoxSceneSnapshot.Box] = []) throws -> BoxSceneSnapshot {
            let moving = try XCTUnwrap(Placement(translation: [x, 0, 1], resource: handle, actorID: .init(rawValue: 9)))
            return try XCTUnwrap(BoxSceneSnapshot(eye: eye, target: [0, 1, -4], boxes: boxes, meshPlacements: [moving]))
        }
        let oldStreet = try streetScene(eye: [0, 2.5, 8], x: -0.35)
        let newStreet = try streetScene(eye: [0.6, 2.5, 8], x: 0.2)
        let (firstStreet, noHistory, _) = try render(oldStreet, previous: nil, probe: combinedProbe)
        XCTAssertTrue(noHistory.allSatisfy { $0 == .zero })
        let (_, combined, combinedColor) = try render(newStreet, previous: firstStreet, probe: combinedProbe)
        let (meshStart, _, _) = try render(oldStreet, previous: nil)
        let (_, meshOnly, meshColor) = try render(newStreet, previous: meshStart)
        XCTAssertEqual(combinedColor, meshColor)
        let rigidPixels = meshOnly.indices.filter { meshOnly[$0].z == 1 }
        XCTAssertGreaterThan(rigidPixels.count, 450)
        XCTAssertTrue(rigidPixels.allSatisfy { combined[$0] == meshOnly[$0] })
        let staticPixels = combined.indices.filter { combined[$0].z == 1 && meshOnly[$0].z == 0 }
        XCTAssertGreaterThan(staticPixels.count, 1500)
        XCTAssertTrue(staticPixels.allSatisfy { combined[$0].w == 0 })

        let formerCamera = OracleCamera(oldStreet, side: side), latterCamera = OracleCamera(newStreet, side: side)
        var roadError = 0.0
        for y in 100...112 {
            for x in 28...36 {
                let pixel = SIMD2<Double>(Double(x) + 0.5, Double(y) + 0.5)
                let ray = latterCamera.ray(pixel)
                let t = (0.035 - latterCamera.eye.y) / ray.y
                let oldPixel = formerCamera.project(latterCamera.eye + t * ray)
                let observed = combined[y * side + x]
                XCTAssertEqual(observed.z, 1)
                XCTAssertEqual(observed.w, 0)
                let actual = SIMD2<Double>(Double(observed.x), Double(observed.y))
                roadError = max(roadError, simd_length(actual - (oldPixel - pixel)))
            }
        }
        XCTAssertLessThan(roadError, 0.005)
        let blockingBox = try XCTUnwrap(BoxSceneSnapshot.Box(center: [0.2, 2, 2], size: [4, 3, 0.2], linearColor: [0, 1, 0]))
        let blockedStreet = try streetScene(eye: newStreet.eye, x: 0.2, boxes: [blockingBox])
        let (occlusionStart, _, _) = try render(newStreet, previous: nil, probe: combinedProbe)
        let (blockedFrame, mixedOcclusion, _) = try render(blockedStreet, previous: occlusionStart, probe: combinedProbe)
        XCTAssertTrue(rigidPixels.allSatisfy { mixedOcclusion[$0] == .zero })
        let (_, mixedReveal, _) = try render(newStreet, previous: blockedFrame, probe: combinedProbe)
        XCTAssertTrue(rigidPixels.allSatisfy { mixedReveal[$0].z == 1 && mixedReveal[$0].w == 0 })
        let (resetFrame, resetVectors, _) = try render(newStreet, previous: nil, probe: combinedProbe)
        XCTAssertTrue(resetVectors.allSatisfy { $0 == .zero })
        let replacementRenderer = try StreetRenderer(device: device, color: ToneMapPass.outputFormat, meshTable: table)
        let (_, replacedVectors, _) = try render(newStreet, previous: resetFrame, probe: combinedProbe,
                                                 alternateRenderer: replacementRenderer)
        XCTAssertTrue(replacedVectors.allSatisfy { $0 == .zero })
        XCTAssertThrowsError(try RegisteredMeshMotionDiagnostic(device: device, width: side, height: side,
                                                                   validateStaticHistory: true))
        let exactProbe = try RegisteredMeshMotionDiagnostic(device: device, width: side, height: side,
                                                             encoding: .unpackedReference, includeStaticProjections: true,
                                                             validateStaticHistory: true)
        let (movingStaticStart, _, _) = try render(oldStreet, previous: nil, probe: exactProbe)
        let (_, movingStaticHistory, _) = try render(newStreet, previous: movingStaticStart, probe: exactProbe)
        let acceptedInMotion = staticPixels.filter { movingStaticHistory[$0].w == 1 }.count
        XCTAssertGreaterThan(acceptedInMotion, 100)
        XCTAssertTrue(staticPixels.allSatisfy { pixel in
            let a = combined[pixel], b = movingStaticHistory[pixel]
            return a.x == b.x && a.y == b.y && a.z == b.z
        })
        let (staticStart, noStaticHistory, _) = try render(newStreet, previous: nil, probe: exactProbe)
        XCTAssertTrue(noStaticHistory.allSatisfy { $0 == .zero })
        let (staticStationary, validated, validatedColor) = try render(newStreet, previous: staticStart, probe: exactProbe)
        XCTAssertEqual(combinedColor, validatedColor)
        let accepts = staticPixels.filter { validated[$0].w == 1 }
        XCTAssertGreaterThan(accepts.count, 7000)
        XCTAssertLessThan(accepts.count, staticPixels.count)
        let groundX = 32, groundY = 106
        let groundIndex = groundY * side + groundX
        XCTAssertEqual(validated[groundIndex].w, 1)
        let groundPixel = SIMD2<Double>(Double(groundX) + 0.5, Double(groundY) + 0.5)
        let groundRay = latterCamera.ray(groundPixel)
        let distance = (0.035 - latterCamera.eye.y) / groundRay.y
        let ground = latterCamera.eye + distance * groundRay
        let groundCover = try XCTUnwrap(BoxSceneSnapshot.Box(center: [Float(ground.x), 0.5, Float(ground.z)],
                                                              size: [2, 0.9, 2], linearColor: [0, 1, 0]))
        let occludedRoad = try streetScene(eye: newStreet.eye, x: 0.2, boxes: [groundCover])
        let (roadCovered, coveredRoad, _) = try render(occludedRoad, previous: staticStationary, probe: exactProbe)
        XCTAssertEqual(coveredRoad[groundIndex], .zero)
        let (_, uncoveredRoad, _) = try render(newStreet, previous: roadCovered, probe: exactProbe)
        XCTAssertEqual(uncoveredRoad[groundIndex].z, 1)
        XCTAssertEqual(uncoveredRoad[groundIndex].w, 0)
        XCTAssertGreaterThan(staticPixels.filter { uncoveredRoad[$0].w == 1 }.count, 6000)
        XCTAssertTrue(try render(newStreet, previous: nil, probe: exactProbe).1.allSatisfy { $0 == .zero })
        let subpixelProbe = try RegisteredMeshMotionDiagnostic(device: device, width: side, height: side,
                                                                encoding: .unpackedReference, includeStaticProjections: true,
                                                                validateStaticHistory: true, staticHistorySampling: .conservativeSubpixel)
        let (subpixelStart, subpixelReset, _) = try render(oldStreet, previous: nil, probe: subpixelProbe)
        XCTAssertTrue(subpixelReset.allSatisfy { $0 == .zero })
        let (subpixelFrame, subpixel, subpixelColor) = try render(newStreet, previous: subpixelStart, probe: subpixelProbe)
        let subpixelCount = staticPixels.filter { subpixel[$0].w == 1 }.count
        XCTAssertGreaterThan(subpixelCount, acceptedInMotion * 3)
        XCTAssertEqual(subpixelColor, combinedColor)
        XCTAssertTrue(staticPixels.allSatisfy { pixel in
            let baseline = movingStaticHistory[pixel], candidate = subpixel[pixel]
            return baseline.x == candidate.x && baseline.y == candidate.y && baseline.z == candidate.z
        })
        XCTAssertTrue(rigidPixels.allSatisfy { subpixel[$0] == movingStaticHistory[$0] })
        let (subpixelStill, stationarySubpixel, _) = try render(newStreet, previous: subpixelFrame, probe: subpixelProbe)
        // The near road exceeds the planar depth-spread limit at 128 × 128.
        XCTAssertEqual(stationarySubpixel[groundIndex].w, 0)
        let grazingX = 36, grazingY = 64
        let grazingIndex = grazingY * side + grazingX
        let grazingPixel = SIMD2<Double>(Double(grazingX) + 0.5, Double(grazingY) + 0.5)
        let grazingRay = simd_normalize(latterCamera.ray(grazingPixel))
        XCTAssertLessThan(abs(grazingRay.y), 0.15)
        XCTAssertEqual(validated[grazingIndex].w, 1)
        XCTAssertEqual(stationarySubpixel[grazingIndex].z, 1)
        XCTAssertEqual(stationarySubpixel[grazingIndex].w, 0)
        let (subpixelCovered, subpixelDark, _) = try render(occludedRoad, previous: subpixelStill, probe: subpixelProbe)
        XCTAssertEqual(subpixelDark[groundIndex], .zero)
        let (_, subpixelReveal, _) = try render(newStreet, previous: subpixelCovered, probe: subpixelProbe)
        XCTAssertEqual(subpixelReveal[groundIndex].z, 1)
        XCTAssertEqual(subpixelReveal[groundIndex].w, 0)
        // At a finer depth sampling rate the same road must accept stable
        // history before the occluder replaces it, then reject the reveal.
        let fineSide = 512
        let fineProbe = try RegisteredMeshMotionDiagnostic(device: device, width: fineSide, height: fineSide,
                                                            encoding: .unpackedReference, includeStaticProjections: true,
                                                            validateStaticHistory: true, staticHistorySampling: .conservativeSubpixel)
        let finePlan = try XCTUnwrap(OffscreenFramePlan(width: fineSide, height: fineSide,
                                                        maximumBufferBytes: device.maxBufferLength,
                                                        budgetBytes: 8 * 1024 * 1024))
        let fineBindings = try StreetOffscreenBindings.allocate(plan: finePlan, device: device)
        let sampleBuffer = try XCTUnwrap(device.makeBuffer(length: 256, options: .storageModeShared))
        func sampleGround(_ scene: BoxSceneSnapshot, previous: Frame?) throws -> (Frame, SIMD4<Float>) {
            let command = try XCTUnwrap(renderer.queue.makeCommandBuffer())
            let pass = fineBindings.makeScenePass()
            pass.depthAttachment.storeAction = .store
            let frame = try XCTUnwrap(renderer.encodeRegisteredMeshMotion(snapshot: scene, pass: pass, command: command,
                                                                          diagnostic: fineProbe, previous: previous))
            let encoder = try XCTUnwrap(command.makeBlitCommandEncoder())
            let sampleX = groundX * 4 + 2, sampleY = groundY * 4 + 2
            encoder.copy(from: fineProbe.texture, sourceSlice: 0, sourceLevel: 0,
                         sourceOrigin: .init(x: sampleX, y: sampleY, z: 0), sourceSize: .init(width: 1, height: 1, depth: 1),
                         to: sampleBuffer, destinationOffset: 0, destinationBytesPerRow: 256, destinationBytesPerImage: 256)
            encoder.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            return (frame, sampleBuffer.contents().load(as: SIMD4<Float>.self))
        }
        let (fineStart, _) = try sampleGround(newStreet, previous: nil)
        let (fineStationary, fineAccepted) = try sampleGround(newStreet, previous: fineStart)
        XCTAssertEqual(fineAccepted.z, 1)
        XCTAssertEqual(fineAccepted.w, 1)
        let (fineBlocked, fineOccluded) = try sampleGround(occludedRoad, previous: fineStationary)
        XCTAssertEqual(fineOccluded, .zero)
        let (_, fineReveal) = try sampleGround(newStreet, previous: fineBlocked)
        XCTAssertEqual(fineReveal.z, 1)
        XCTAssertEqual(fineReveal.w, 0)
        let packedStatic = try RegisteredMeshMotionDiagnostic(device: device, width: side, height: side,
                                                               includeStaticProjections: true, validateStaticHistory: true,
                                                               staticHistorySampling: .conservativeSubpixel)
        let (packedStart, _, _) = try render(oldStreet, previous: nil, probe: packedStatic)
        let (packedFrame, packed, packedColor) = try render(newStreet, previous: packedStart, probe: packedStatic)
        XCTAssertEqual(packedColor, subpixelColor)
        let packedCount = staticPixels.filter { packed[$0].w == 1 }.count
        XCTAssertGreaterThan(packedCount * 10, subpixelCount * 9)
        XCTAssertTrue(packed.indices.allSatisfy { index in
            let p = packed[index], exact = subpixel[index]
            return p.x == exact.x && p.y == exact.y && p.z == exact.z && p.w <= exact.w
        })
        let (packedOccluded, _, _) = try render(occludedRoad, previous: packedFrame, probe: packedStatic)
        let (_, packedReveal, _) = try render(newStreet, previous: packedOccluded, probe: packedStatic)
        XCTAssertEqual(packedReveal[groundIndex].z, 1)
        XCTAssertEqual(packedReveal[groundIndex].w, 0)
        print("Packed mixed history: \(packedCount) / \(subpixelCount) exact static pan samples.")
        print("Subpixel static pan: \(acceptedInMotion) strict → \(subpixelCount) subpixel; grazing and reveal rejected.")
        print("Sampled static history: \(accepts.count) stationary, \(acceptedInMotion) in motion; road reveal rejected.")
        print("Mixed motion: \(staticPixels.count) static, \(rigidPixels.count) rigid pixels, road max error \(roadError) px.")
        print("Sampled stationary history: \(historyCount) pixels. Registered mesh oracle: \(eligible.count) pixels, max error \(maximumError) px on \(device.name)")
    }

    private func double(_ v: SIMD3<Float>) -> SIMD3<Double> {
        SIMD3(Double(v.x), Double(v.y), Double(v.z))
    }

    private func rotate(_ p: SIMD3<Double>, angle: Double) -> SIMD3<Double> {
        let s = sin(angle), c = cos(angle)
        return [c * p.x - s * p.z, p.y, s * p.x + c * p.z]
    }

    private struct OracleCamera {
        let eye: SIMD3<Double>
        let forward: SIMD3<Double>
        let right: SIMD3<Double>
        let up: SIMD3<Double>
        let halfExtent: Double
        let tangent = tan(Double.pi / 6)

        init(_ scene: BoxSceneSnapshot, side: Int) {
            eye = [Double(scene.eye.x), Double(scene.eye.y), Double(scene.eye.z)]
            let target = SIMD3<Double>(Double(scene.target.x), Double(scene.target.y), Double(scene.target.z))
            forward = simd_normalize(target - eye)
            right = simd_normalize(simd_cross(forward, SIMD3<Double>(0, 1, 0)))
            up = simd_cross(right, forward)
            halfExtent = Double(side) / 2
        }

        func ray(_ pixel: SIMD2<Double>) -> SIMD3<Double> {
            let u = (pixel.x / halfExtent - 1) * tangent
            let v = (1 - pixel.y / halfExtent) * tangent
            return forward + right * u + up * v
        }

        func project(_ point: SIMD3<Double>) -> SIMD2<Double> {
            let offset = point - eye
            let depth = simd_dot(offset, forward) * tangent
            return [(1 + simd_dot(offset, right) / depth) * halfExtent,
                    (1 - simd_dot(offset, up) / depth) * halfExtent]
        }
    }
}
