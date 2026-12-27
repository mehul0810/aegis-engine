import Foundation
import Metal

/// Raw samples only for the optional tent profile. Dense draws retain
/// the original image size and shift zero. Sparse draws exercise every
/// shift at the acceptance count, one output pixel per unique query.
struct SpecularTentProfile: Encodable {
    let pipelineSetupMS: Double
    let fixtureUploadMS: Double
    var proposalMS = [Double]()
    var inputUploadMS = [Double]()
    var submissionMS = [Double]()
    var gpuMS = [Double]()
    var sparseGPUMS = [Double]()
    var sparseSubmissionMS = [Double]()
    var shiftedValues = [[SIMD3<Float>]]()
    var largestDispatchAllocation = 0

    mutating func record(_ dispatch: SpecularMetalDispatch, sparse: Bool) {
        if sparse {
            sparseGPUMS.append(dispatch.gpuMS)
            sparseSubmissionMS.append(dispatch.submitMS)
            shiftedValues.append(dispatch.values.map { [$0.x, $0.y, $0.z] })
        } else {
            gpuMS.append(dispatch.gpuMS)
            submissionMS.append(dispatch.submitMS)
        }
        largestDispatchAllocation = max(largestDispatchAllocation, dispatch.allocationBytes)
    }
}

struct SpecularMetalDispatch {
    let gpuMS: Double
    let submitMS: Double
    let allocationBytes: Int
    let values: [SIMD4<Float>]
}
