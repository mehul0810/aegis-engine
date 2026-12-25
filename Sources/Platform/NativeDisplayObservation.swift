import AegisMetal
import AppKit
import CoreGraphics
import CoreFoundation
import QuartzCore
import Metal

/// Read only the current screen and actual layer configuration on the main
/// actor. No default window, layer or display settings are changed here.
@MainActor
public enum NativeDisplayObservation {
    public static func sample(screen: NSScreen?, layer: CAMetalLayer?,
                              generation: UInt64) -> AdaptiveDisplayResolve.Observation {
        let confirmed: Bool
        if let layer, let name = layer.colorspace?.name {
            confirmed = layer.pixelFormat == .rgba16Float && layer.wantsExtendedDynamicRangeContent
                && CFEqual(name, CGColorSpace.extendedLinearSRGB)
        } else {
            confirmed = false
        }
        return AdaptiveDisplayResolve.Observation(generation: generation,
            availableHeadroom: screen.map { Float($0.maximumExtendedDynamicRangeColorComponentValue) },
            extendedLayerConfirmed: confirmed && screen != nil)
    }
}
