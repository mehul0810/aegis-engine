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
        public let supportsMetal4Family: Bool
        public let supportsRayTracingAPI: Bool
        public let supportsMetalFXSpatial: Bool
        public let supportsMetalFXTemporal: Bool
        public let supportsMetal4FXSpatial: Bool
        public let supportsMetal4FXTemporal: Bool
        // Nil means the API could not be queried, rather than unsupported.
        public let supportsMetalFXFrameInterpolation: Bool?
        public let supportsMetal4FXFrameInterpolation: Bool?

        fileprivate init(_ device: any MTLDevice) {
            let profile = RenderDeviceProfile(device: device)
            name = profile.name
            maximumBufferBytes = profile.maximumBufferBytes
            recommendedWorkingSetBytes = profile.recommendedWorkingSetBytes
            unifiedMemory = device.hasUnifiedMemory
            var families: [(MTLGPUFamily, String)] = [
                (.apple7, "apple7"), (.apple8, "apple8"), (.apple9, "apple9"), (.metal3, "metal3")
            ]
            if #available(macOS 26.0, *) {
                let supportsMetal4 = device.supportsFamily(.metal4)
                supportsMetal4Family = supportsMetal4
                if supportsMetal4 {
                    families.append((.metal4, "metal4"))
                }
            } else {
                supportsMetal4Family = false
            }
            supportedFamilies = families.compactMap { family, name in device.supportsFamily(family) ? name : nil }
            supportsRayTracingAPI = device.supportsRaytracing
            supportsMetalFXSpatial = MTLFXSpatialScalerDescriptor.supportsDevice(device)
            supportsMetalFXTemporal = MTLFXTemporalScalerDescriptor.supportsDevice(device)
            if #available(macOS 26.0, *) {
                supportsMetal4FXSpatial = MTLFXSpatialScalerDescriptor.supportsMetal4FX(device)
                supportsMetal4FXTemporal = MTLFXTemporalScalerDescriptor.supportsMetal4FX(device)
                supportsMetalFXFrameInterpolation = MTLFXFrameInterpolatorDescriptor.supportsDevice(device)
                supportsMetal4FXFrameInterpolation = MTLFXFrameInterpolatorDescriptor.supportsMetal4FX(device)
            } else {
                supportsMetal4FXSpatial = false
                supportsMetal4FXTemporal = false
                supportsMetalFXFrameInterpolation = nil
                supportsMetal4FXFrameInterpolation = nil
            }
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

    public let schemaVersion = 2
    public let macOSVersion: String
    public let activeLogicalCPUCount: Int
    public let physicalMemoryBytes: UInt64
    public let thermalState: String
    public let gpu: GPU?
    public let display: Display?
    private let gpuDeviceIdentity: NativeMetalDeviceIdentity?

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, macOSVersion, activeLogicalCPUCount, physicalMemoryBytes, thermalState, gpu, display
    }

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
        gpuDeviceIdentity = device.map { NativeMetalDeviceIdentity(device: $0) }
        gpu = device.map(GPU.init)
        display = screen.map(Display.init)
    }

    func accepts(_ diagnostic: NativeMetal4Diagnostic.DeviceBoundReport) -> Bool {
        diagnostic.matches(deviceIdentity: gpuDeviceIdentity)
    }

    /// Builds a selector environment from queried OS/device facts and caller-owned live resources.
    /// A bound diagnostic contributes facts only when it came from this exact MTLDevice instance.
    /// The Metal 4 queue remains unknown without one; this method never submits GPU work itself.
    /// Supply a hardware scope ID only when it matches the frozen qualification measurement.
    /// The GPU marketing name is deliberately not used as a qualification identity.
    public func techniqueEnvironment(engineRevision: String, workloadID: String,
                                     hardwareScopeID: String? = nil,
                                     resourceAvailability: [String: TechniqueCatalog.Fact] = [:],
                                     metal4Diagnostic: NativeMetal4Diagnostic.DeviceBoundReport? = nil)
        -> TechniqueCatalog.Environment {
        Self.graphicsEnvironment(gpu: gpu, engineRevision: engineRevision, workloadID: workloadID,
                                 hardwareScopeID: hardwareScopeID, resourceAvailability: resourceAvailability,
                                 diagnostic: metal4Diagnostic.flatMap { accepts($0) ? $0.report : nil })
    }

    /// GPU-only startup query for renderers without an AppKit display. Queue
    /// availability stays unknown. Use a bound report to qualify Metal 4.
    public static func graphicsEnvironment(device: any MTLDevice, engineRevision: String,
                                           workloadID: String, hardwareScopeID: String? = nil)
        -> TechniqueCatalog.Environment {
        graphicsEnvironment(gpu: GPU(device), engineRevision: engineRevision, workloadID: workloadID,
                            hardwareScopeID: hardwareScopeID, resourceAvailability: [:], diagnostic: nil)
    }

    private static func graphicsEnvironment(gpu: GPU?, engineRevision: String, workloadID: String,
                                            hardwareScopeID: String?,
                                            resourceAvailability: [String: TechniqueCatalog.Fact],
                                            diagnostic: NativeMetal4Diagnostic.Report?)
        -> TechniqueCatalog.Environment {
        var apiAvailability: [String: TechniqueCatalog.Fact] = [
            "metal4.sdk": .available,
            "metal4.os": Self.metal4OSAvailability,
            "metalfx.spatial.api": Self.spatialMetalFXOSAvailability,
            "metalfx.temporal.api": Self.temporalMetalFXOSAvailability,
            "metalfx.spatial.metal4.api": Self.metal4OSAvailability,
            "metalfx.temporal.metal4.api": Self.metal4OSAvailability,
            "metalfx.frame_interpolation.api": Self.metal4OSAvailability,
            "metalfx.frame_interpolation.metal4.api": Self.metal4OSAvailability
        ]
        var deviceAvailability: TechniqueCatalog.Fact = gpu == nil ? .unavailable : .available
        var commandQueueAvailability: TechniqueCatalog.Fact = .unknown
        var deviceSupport: [String: TechniqueCatalog.Fact] = [
            "metal4.family": gpu.map { $0.supportsMetal4Family ? .supported : .unsupported } ?? .unknown,
            "metal4.command_queue": .unknown,
            "raytracing": gpu.map { $0.supportsRayTracingAPI ? .supported : .unsupported } ?? .unknown,
            "metalfx.spatial": gpu.map { $0.supportsMetalFXSpatial ? .supported : .unsupported } ?? .unknown,
            "metalfx.temporal": gpu.map { $0.supportsMetalFXTemporal ? .supported : .unsupported } ?? .unknown,
            "metalfx.spatial.metal4": gpu.map { $0.supportsMetal4FXSpatial ? .supported : .unsupported } ?? .unknown,
            "metalfx.temporal.metal4": gpu.map { $0.supportsMetal4FXTemporal ? .supported : .unsupported } ?? .unknown,
            "metalfx.frame_interpolation": gpu.flatMap { $0.supportsMetalFXFrameInterpolation }.map { $0 ? .supported : .unsupported } ?? .unknown,
            "metalfx.frame_interpolation.metal4": gpu.flatMap { $0.supportsMetal4FXFrameInterpolation }.map { $0 ? .supported : .unsupported } ?? .unknown
        ]

        if let diagnostic {
            apiAvailability["metal4.sdk"] = Self.apiFact(diagnostic.sdkAPI)
            apiAvailability["metal4.os"] = Self.apiFact(diagnostic.osAPI)
            deviceAvailability = Self.availabilityFact(diagnostic.device)
            commandQueueAvailability = Self.availabilityFact(diagnostic.commandQueue)
            deviceSupport["metal4.command_queue"] = Self.supportFact(diagnostic.commandQueue)
            if diagnostic.metal4Family != .notChecked {
                deviceSupport["metal4.family"] = Self.supportFact(diagnostic.metal4Family)
            }
        }

        return .init(engineRevision: engineRevision, workloadID: workloadID, hardwareScopeID: hardwareScopeID,
                     apiAvailability: apiAvailability, deviceAvailability: deviceAvailability,
                     deviceSupport: deviceSupport, commandQueueAvailability: commandQueueAvailability,
                     resourceAvailability: resourceAvailability)
    }

    private static var metal4OSAvailability: TechniqueCatalog.Fact {
        if #available(macOS 26.0, *) { return .available }
        return .unavailable
    }

    private static var spatialMetalFXOSAvailability: TechniqueCatalog.Fact {
        if #available(macOS 13.0, *) { return .available }
        return .unavailable
    }

    private static var temporalMetalFXOSAvailability: TechniqueCatalog.Fact {
        if #available(macOS 13.0, *) { return .available }
        return .unavailable
    }

    private static func apiFact(_ status: NativeMetal4Diagnostic.CheckStatus) -> TechniqueCatalog.Fact {
        switch status {
        case .available, .supported, .passed: .available
        case .unsupported: .unsupported
        case .unavailable: .unavailable
        case .failed, .timedOut: .failed
        case .notChecked: .unknown
        }
    }

    private static func availabilityFact(_ status: NativeMetal4Diagnostic.CheckStatus) -> TechniqueCatalog.Fact {
        switch status {
        case .available, .passed: .available
        case .supported: .supported
        case .unsupported: .unsupported
        case .unavailable: .unavailable
        case .failed, .timedOut: .failed
        case .notChecked: .unknown
        }
    }

    private static func supportFact(_ status: NativeMetal4Diagnostic.CheckStatus) -> TechniqueCatalog.Fact {
        switch status {
        case .available, .supported, .passed: .supported
        case .unsupported: .unsupported
        case .unavailable: .unavailable
        case .failed, .timedOut: .failed
        case .notChecked: .unknown
        }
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
        return .init(advertisedMaximumFPS: ceiling, activeRefreshHz: display?.modeRefreshHz,
                     physicalBudgetBytes: min(physicalBudgetBytes, physicalMemoryBytes),
                     gpuBudgetBytes: min(gpuBudgetBytes, gpu.recommendedWorkingSetBytes),
                     supportsSpatial: gpu.supportsMetalFXSpatial, supportsTemporal: gpu.supportsMetalFXTemporal,
                     thermal: thermal)
    }
}

extension NativeHardwareReport {
    /// Sample the exact device used to create this report. A different or missing
    /// device invalidates the measurements. Query outside the encode loop.
    public func cadenceLimits(device: (any MTLDevice)?) -> NativeCadenceLimits {
        guard let device, gpuDeviceIdentity?.matches(NativeMetalDeviceIdentity(device: device)) == true else {
            return .init(device: nil, lowPower: false, processBytes: nil, metalBytes: nil)
        }
        let memory = MetalMemorySample(device: device)
        return .init(device: qualityDevice(physicalBudgetBytes: .max, gpuBudgetBytes: .max),
                     lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                     processBytes: memory.processPhysicalFootprintBytes,
                     metalBytes: UInt64(exactly: memory.metalAllocatedBytes))
    }
}
