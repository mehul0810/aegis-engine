import XCTest
@testable import AegisMetal

final class RenderGraphPassScheduleTests: XCTestCase {
    func testCompilesTextureUsesAndResourceDerivedOrder() throws {
        let resources = [
            texture("scene.input", format: .rgba8Unorm, usage: [.shaderRead],
                    initiallyAvailable: true, isExternalTexture: true),
            texture("scene.color", format: .rgba16Float, usage: [.renderTarget, .shaderRead]),
            texture("scene.depth", format: .depth32Float, usage: [.renderTarget]),
            texture("output.color", format: .bgra8UnormSRGB, usage: [.renderTarget])
        ]
        let passes = [
            pass("resolve", uses: [
                use("scene.color", .sampledTexture),
                use("output.color", .colorAttachment(load: .clear, store: .store))
            ]),
            pass("opaque", uses: [
                use("scene.input", .sampledTexture),
                use("scene.color", .colorAttachment(load: .clear, store: .store)),
                use("scene.depth", .depthAttachment(load: .dontCare, store: .dontCare))
            ])
        ]

        let schedule = try RenderGraphPassSchedule.compile(resources: resources, passes: passes,
                                                           outputs: ["output.color"],
                                                           allocationBudgetBytes: 1024 * 1024)

        XCTAssertEqual(schedule.graphPlan.orderedPassIdentifiers, ["opaque", "resolve"])
        XCTAssertEqual(schedule.orderedPasses.map(\.identifier), ["opaque", "resolve"])
        XCTAssertEqual(schedule.inputs, ["scene.input", "scene.color"])
        XCTAssertEqual(schedule.outputs, ["output.color"])
        XCTAssertEqual(schedule.queuePolicy, .single)
        XCTAssertNil(schedule.graphPlan.textureDescriptors["scene.input"])
    }

    func testExecutionCursorEnforcesCompiledOrderAndCompletion() throws {
        let schedule = try RenderGraphPassSchedule.compile(
            resources: [
                texture("first", format: .rgba8Unorm, usage: [.renderTarget]),
                texture("second", format: .rgba8Unorm, usage: [.renderTarget])
            ],
            passes: [
                pass("second-pass", dependencies: ["first-pass"], uses: [
                    use("second", .colorAttachment(load: .clear, store: .store))
                ]),
                pass("first-pass", uses: [
                    use("first", .colorAttachment(load: .clear, store: .store))
                ])
            ],
            outputs: ["first", "second"],
            allocationBudgetBytes: 1024
        )
        var execution = schedule.makeExecution()

        XCTAssertFalse(execution.isComplete)
        XCTAssertFalse(execution.enter("second-pass"))
        XCTAssertTrue(execution.enter("first-pass"))
        XCTAssertFalse(execution.isComplete)
        XCTAssertTrue(execution.enter("second-pass"))
        XCTAssertTrue(execution.isComplete)
        XCTAssertFalse(execution.enter("second-pass"))
    }

    func testRejectsSampledInputWithoutShaderReadUsage() {
        let resources = [texture("input", format: .rgba8Unorm, usage: [.renderTarget],
                                 initiallyAvailable: true, isExternalTexture: true),
                         texture("output", format: .rgba8Unorm, usage: [.renderTarget])]
        let passes = [pass("draw", uses: [
            use("input", .sampledTexture),
            use("output", .colorAttachment(load: .clear, store: .store))
        ])]

        XCTAssertThrowsError(try compile(resources: resources, passes: passes, outputs: ["output"])) {
            XCTAssertEqual($0 as? RenderGraphScheduleError,
                           .incompatibleResourceUse(pass: "draw", resource: "input"))
        }
    }

    func testRejectsColorDepthAttachmentFormatMismatches() {
        let colorResources = [texture("depth", format: .depth32Float, usage: [.renderTarget])]
        XCTAssertThrowsError(try compile(resources: colorResources, passes: [pass("draw", uses: [
            use("depth", .colorAttachment(load: .clear, store: .store))
        ])], outputs: ["depth"])) {
            XCTAssertEqual($0 as? RenderGraphScheduleError,
                           .incompatibleResourceUse(pass: "draw", resource: "depth"))
        }

        let depthResources = [texture("color", format: .rgba8Unorm, usage: [.renderTarget])]
        XCTAssertThrowsError(try compile(resources: depthResources, passes: [pass("draw", uses: [
            use("color", .depthAttachment(load: .clear, store: .store))
        ])], outputs: ["color"])) {
            XCTAssertEqual($0 as? RenderGraphScheduleError,
                           .incompatibleResourceUse(pass: "draw", resource: "color"))
        }
    }

    func testLoadIntentRequiresPreviouslyAvailableContents() {
        let resources = [texture("target", format: .rgba8Unorm, usage: [.renderTarget],
                                 isExternalTexture: true)]
        let passes = [pass("draw", uses: [
            use("target", .colorAttachment(load: .load, store: .store))
        ])]

        XCTAssertThrowsError(try compile(resources: resources, passes: passes, outputs: ["target"])) {
            XCTAssertEqual($0 as? RenderGraphError, .resourceReadBeforeWrite("target"))
        }
    }

    func testUninitializedCallerOwnedTextureCanBeClearedButCannotBeSampled() throws {
        let target = texture("drawable", format: .bgra8UnormSRGB,
                             usage: [.renderTarget], isExternalTexture: true)
        let schedule = try compile(resources: [target], passes: [pass("draw", uses: [
            use("drawable", .colorAttachment(load: .clear, store: .store))
        ])], outputs: ["drawable"])

        XCTAssertEqual(schedule.graphPlan.declaredAllocationByteCount, 0)
        XCTAssertTrue(schedule.graphPlan.textureDescriptors.isEmpty)

        let sampleableTarget = texture("drawable", format: .bgra8UnormSRGB,
                                       usage: [.renderTarget, .shaderRead],
                                       isExternalTexture: true)
        XCTAssertThrowsError(try compile(resources: [sampleableTarget], passes: [pass("sample", uses: [
            use("drawable", .sampledTexture)
        ])], outputs: ["drawable"])) {
            XCTAssertEqual($0 as? RenderGraphError, .resourceReadBeforeWrite("drawable"))
        }
    }

    func testDiscardLoadCannotSupplyStoredGraphOutput() {
        let resources = [texture("output", format: .rgba8Unorm, usage: [.renderTarget])]
        let passes = [pass("draw", uses: [
            use("output", .colorAttachment(load: .dontCare, store: .store))
        ])]

        XCTAssertThrowsError(try compile(resources: resources, passes: passes, outputs: ["output"])) {
            XCTAssertEqual($0 as? RenderGraphScheduleError,
                           .undefinedStoredAttachment(pass: "draw", resource: "output"))
        }
    }

    func testDiscardLoadCannotSupplySampledIntermediateDepth() {
        let resources = [
            texture("depth", format: .depth32Float, usage: [.renderTarget, .shaderRead]),
            texture("output", format: .rgba8Unorm, usage: [.renderTarget])
        ]
        let passes = [
            pass("opaque", uses: [use("depth", .depthAttachment(load: .dontCare, store: .store))]),
            pass("resolve", uses: [
                use("depth", .sampledTexture),
                use("output", .colorAttachment(load: .clear, store: .store))
            ])
        ]

        XCTAssertThrowsError(try compile(resources: resources, passes: passes, outputs: ["output"])) {
            XCTAssertEqual($0 as? RenderGraphScheduleError,
                           .undefinedStoredAttachment(pass: "opaque", resource: "depth"))
        }
    }

    func testCallerOwnedTextureCanBeLoadedWithoutGraphAllocation() throws {
        let target = texture("drawable", format: .bgra8UnormSRGB,
                             usage: [.renderTarget], initiallyAvailable: true,
                             isExternalTexture: true)
        let schedule = try compile(resources: [target], passes: [pass("overlay", uses: [
            use("drawable", .colorAttachment(load: .load, store: .store))
        ])], outputs: ["drawable"])

        XCTAssertEqual(schedule.inputs, ["drawable"])
        XCTAssertEqual(schedule.graphPlan.declaredAllocationByteCount, 0)
        XCTAssertTrue(schedule.graphPlan.textureDescriptors.isEmpty)
    }

    func testRejectsDuplicateResourceUseWithinPass() {
        let resources = [texture("color", format: .rgba8Unorm, usage: [.renderTarget, .shaderRead])]
        let passes = [pass("draw", uses: [
            use("color", .sampledTexture),
            use("color", .colorAttachment(load: .clear, store: .store))
        ])]

        XCTAssertThrowsError(try compile(resources: resources, passes: passes, outputs: ["color"])) {
            XCTAssertEqual($0 as? RenderGraphScheduleError,
                           .duplicateResourceUse(pass: "draw", resource: "color"))
        }
    }

    func testOutputsMustBeWrittenAndStored() {
        let resources = [texture("discarded", format: .rgba8Unorm, usage: [.renderTarget])]
        let passes = [pass("draw", uses: [
            use("discarded", .colorAttachment(load: .clear, store: .dontCare))
        ])]

        XCTAssertThrowsError(try compile(resources: resources, passes: passes, outputs: ["discarded"])) {
            XCTAssertEqual($0 as? RenderGraphScheduleError, .outputNotStored("discarded"))
        }
        XCTAssertThrowsError(try compile(resources: [resources[0]], passes: passes, outputs: ["missing"])) {
            XCTAssertEqual($0 as? RenderGraphScheduleError, .unknownOutput("missing"))
        }

        let unused = texture("unused", format: .rgba8Unorm, usage: [.renderTarget])
        XCTAssertThrowsError(try compile(resources: resources + [unused], passes: passes,
                                          outputs: ["discarded"])) {
            XCTAssertEqual($0 as? RenderGraphError, .unusedResource("unused"))
        }

        let suppliedInput = texture("supplied", format: .rgba8Unorm, usage: [.shaderRead],
                                    initiallyAvailable: true, isExternalTexture: true)
        let inputOnlyPass = [pass("read", uses: [use("supplied", .sampledTexture)])]
        XCTAssertThrowsError(try compile(resources: [suppliedInput], passes: inputOnlyPass,
                                          outputs: ["supplied"])) {
            XCTAssertEqual($0 as? RenderGraphScheduleError, .outputNotWritten("supplied"))
        }
    }

    func testRejectsReadAfterDiscard() {
        let resources = [
            texture("intermediate", format: .rgba16Float, usage: [.renderTarget, .shaderRead]),
            texture("output", format: .rgba8Unorm, usage: [.renderTarget])
        ]
        let passes = [
            pass("discard", uses: [
                use("intermediate", .colorAttachment(load: .clear, store: .dontCare))
            ]),
            pass("consume", uses: [
                use("intermediate", .sampledTexture),
                use("output", .colorAttachment(load: .clear, store: .store))
            ])
        ]

        XCTAssertThrowsError(try compile(resources: resources, passes: passes, outputs: ["output"])) {
            XCTAssertEqual($0 as? RenderGraphScheduleError, .readAfterDiscard("intermediate"))
        }
    }

    func testRejectsMultipleAttachmentsAndMismatchedExtents() {
        let twoColors = [
            texture("color-a", format: .rgba8Unorm, usage: [.renderTarget]),
            texture("color-b", format: .rgba8Unorm, usage: [.renderTarget])
        ]
        XCTAssertThrowsError(try compile(resources: twoColors, passes: [pass("draw", uses: [
            use("color-a", .colorAttachment(load: .clear, store: .store)),
            use("color-b", .colorAttachment(load: .clear, store: .store))
        ])], outputs: ["color-a"])) {
            XCTAssertEqual($0 as? RenderGraphScheduleError,
                           .tooManyColorAttachments(pass: "draw"))
        }

        let mismatched = [
            texture("color", format: .rgba8Unorm, usage: [.renderTarget]),
            texture("depth", format: .depth32Float, usage: [.renderTarget], width: 4)
        ]
        XCTAssertThrowsError(try compile(resources: mismatched, passes: [pass("draw", uses: [
            use("color", .colorAttachment(load: .clear, store: .store)),
            use("depth", .depthAttachment(load: .clear, store: .dontCare))
        ])], outputs: ["color"])) {
            XCTAssertEqual($0 as? RenderGraphScheduleError,
                           .attachmentExtentMismatch(pass: "draw"))
        }
    }

    func testRejectsOversizedIdentifierBeforeScheduleLookup() {
        let identifier = String(repeating: "r", count: RenderGraphPlan.maximumIdentifierBytes + 1)
        let resources = [texture(identifier, format: .rgba8Unorm, usage: [.renderTarget])]
        let passes = [pass("draw", uses: [
            use(identifier, .colorAttachment(load: .clear, store: .store))
        ])]

        XCTAssertThrowsError(try compile(resources: resources, passes: passes, outputs: [identifier])) {
            XCTAssertEqual($0 as? RenderGraphError, .invalidIdentifier)
        }
    }

    func testRejectsEmptyOutputSet() {
        XCTAssertThrowsError(try compile(resources: [], passes: [pass("empty", uses: [])], outputs: [])) {
            XCTAssertEqual($0 as? RenderGraphScheduleError, .emptyOutputs)
        }
    }

    private func compile(resources: [RenderGraphResourceDescriptor],
                         passes: [RenderGraphExecutablePassDescriptor],
                         outputs: Set<String>) throws -> RenderGraphPassSchedule {
        try RenderGraphPassSchedule.compile(resources: resources, passes: passes, outputs: outputs,
                                            allocationBudgetBytes: 1024 * 1024)
    }

    private func texture(_ identifier: String, format: RenderGraphTextureFormat,
                         usage: RenderGraphTextureUsage,
                         initiallyAvailable: Bool = false, isExternalTexture: Bool = false,
                         width: Int = 8, height: Int = 8) -> RenderGraphResourceDescriptor {
        RenderGraphResourceDescriptor(identifier: identifier, allocationByteCount: nil,
                                      textureDescriptor: RenderGraphTextureDescriptor(width: width, height: height,
                                                                                     format: format, usage: usage),
                                      initiallyAvailable: initiallyAvailable,
                                      isExternalTexture: isExternalTexture)
    }

    private func pass(_ identifier: String, dependencies: Set<String> = [],
                      uses: [RenderGraphPassResourceUse]) -> RenderGraphExecutablePassDescriptor {
        RenderGraphExecutablePassDescriptor(identifier: identifier, dependencies: dependencies,
                                            resourceUses: uses)
    }

    private func use(_ identifier: String,
                     _ intent: RenderGraphPassStorageIntent) -> RenderGraphPassResourceUse {
        RenderGraphPassResourceUse(identifier, storageIntent: intent)
    }
}
