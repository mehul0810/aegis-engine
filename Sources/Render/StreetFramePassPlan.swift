/// Outer dependencies shared by the native host and offscreen street benchmark. Optional internal street
/// passes still belong to the renderer and are outside this outer plan.
package enum StreetFramePass: Hashable {
    case scene, toneMap, readback

    package enum Resource: Hashable {
        case depth, hdrScene, output, readbackBuffer
    }

    package static func plan(hdr: Bool, readback: Bool) throws -> FramePassPlan<Self, Resource> {
        typealias Pass = FramePassPlan<Self, Resource>.Pass
        var passes = [Pass(.scene, writes: [.depth, hdr ? .hdrScene : .output])]
        if hdr { passes.append(Pass(.toneMap, reads: [.hdrScene], writes: [.output])) }
        if readback { passes.append(Pass(.readback, reads: [.output], writes: [.readbackBuffer])) }
        return try FramePassPlan(passes: passes)
    }
}
