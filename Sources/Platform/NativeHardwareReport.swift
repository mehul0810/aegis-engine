import AegisCore
import AegisMetal
import AppKit
import CoreGraphics
import Foundation
import Metal
import MetalFX

/// A point-in-time native capability snapshot. Query it outside the frame loop.
public struct NativeHardwareReport: Encodable, Sendable {
    public struct GPU: Encodable, Sendable {
        public let name: String
        public let maximumBufferBytes: Int
        public let recommendedWorkingSetBytes: UInt64
        public let unifiedMemory: Bool
        public let supportedFamilies: [String]
        public let supportsRayTracingAPI: Bool
        public let supportsMetalFXSpatial: Bool
        public let supportsMetalFXTemporal: Bool

        fileprivate init(_ device: any MTLDevice) {
            let profile = RenderDeviceProfile(device: device)
            name = profile.name
            maximumBufferBytes = profile.maximumBufferBytes
            recommendedWorkingSetBytes = profile.recommendedWorkingSetBytes
            unifiedMemory = device.hasUnifiedMemory
            let families: [(MTLGPUFamily, String)] = [
                (.apple7, "apple7"), (.apple8, "apple8"), (.apple9, "apple9"), (.metal3, "metal3")
            ]
            supportedFamilies = families.compactMap { family, name in device.supportsFamily(family) ? name : nil }
            supportsRayTracingAPI = device.supportsRaytracing
            supportsMetalFXSpatial = MTLFXSpatialScalerDescriptor.supportsDevice(device)
            supportsMetalFXTemporal = MTLFXTemporalScalerDescriptor.supportsDevice(device)
        }
    }

    public struct Display: Encodable, Sendable {
        public let displayID: UInt32?
        public let advertisedMaximumFPS: Int?
        public let modeWidthPixels: Int?
        public let modeHeightPixels: Int?
        public let modeRefreshHz: Double?

        @MainActor
        fileprivate init(_ screen: NSScreen) {
            let refresh = screen.maximumFramesPerSecond
            advertisedMaximumFPS = refresh > 0 ? refresh : nil
            let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            displayID = id?.uint32Value
            let mode = id.flatMap { CGDisplayCopyDisplayMode($0.uint32Value) }
            modeWidthPixels = mode?.pixelWidth
            modeHeightPixels = mode?.pixelHeight
            let activeRefresh = mode?.refreshRate ?? 0
            modeRefreshHz = activeRefresh.isFinite && activeRefresh > 0 ? activeRefresh : nil
        }
    }

    public let schemaVersion = 1
    public let macOSVersion: String
    public let activeLogicalCPUCount: Int
    public let physicalMemoryBytes: UInt64
    public let thermalState: String
    public let gpu: GPU?
    public let display: Display?

    /// Pass a window's screen to describe its display. The default uses AppKit's main screen.
    @MainActor
    public init(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice(), screen: NSScreen? = NSScreen.main) {
        let info = ProcessInfo.processInfo
        let version = info.operatingSystemVersion
        macOSVersion = "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        activeLogicalCPUCount = info.activeProcessorCount
        physicalMemoryBytes = info.physicalMemory
        switch info.thermalState {
        case .nominal: thermalState = "nominal"
        case .fair: thermalState = "fair"
        case .serious: thermalState = "serious"
        case .critical: thermalState = "critical"
        @unknown default: thermalState = "unknown"
        }
        gpu = device.map(GPU.init)
        display = screen.map(Display.init)
    }

    /// Intersects game-selected policy budgets with queried hardware ceilings.
    /// Missing device, display or thermal information leaves this decision unavailable.
    public func qualityDevice(physicalBudgetBytes: UInt64, gpuBudgetBytes: UInt64) -> QualityProfileAdvisor.Device? {
        guard let gpu, let ceiling = display?.advertisedMaximumFPS else { return nil }
        let thermal: QualityProfileAdvisor.Thermal
        switch thermalState {
        case "nominal": thermal = .nominal
        case "fair": thermal = .fair
        case "serious": thermal = .serious
        case "critical": thermal = .critical
        default: return nil
        }
        return .init(advertisedMaximumFPS: ceiling, physicalBudgetBytes: min(physicalBudgetBytes, physicalMemoryBytes),
                     gpuBudgetBytes: min(gpuBudgetBytes, gpu.recommendedWorkingSetBytes),
                     supportsSpatial: gpu.supportsMetalFXSpatial, supportsTemporal: gpu.supportsMetalFXTemporal,
                     thermal: thermal)
    }
}
