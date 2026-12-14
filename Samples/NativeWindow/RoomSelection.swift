import CryptoKit
import QuartzCore
import AegisCore
import AegisMetal
import AegisPlatform
import Foundation
import Metal

extension RoomRoute {
    private static func finish(_ command: any MTLCommandBuffer) { command.waitUntilCompleted() }
    func detect(reference: Data) async throws {
        let device = host.renderer.device
        let report = NativeHardwareReport(device: device)
        let facts = report.techniqueEnvironment(engineRevision: "local", workloadID: "room")
        let event = device.makeEvent()
        print("Room platform", report.macOSVersion, device.name,
              "Metal4 OS", facts.apiAvailability["metal4.os"]?.rawValue ?? "unknown",
              "Metal4 device", facts.deviceSupport["metal4.family"]?.rawValue ?? "unknown",
              "Metal event", event != nil)
        if let event {
            guard let signal = host.renderer.queue.makeCommandBuffer() else { throw RenderError.resources }
            signal.encodeSignalEvent(event, value: 1)
            signal.commit()
            Self.finish(signal)
            guard signal.status == .completed else { throw RenderError.resources }
        }
        var elapsed = 0.0, baseline = 0.0
        for injected in [false, true] {
            ready = injected ? nil : event
            let start = CACurrentMediaTime()
            guard try await draw(scene()) == reference else { throw RenderError.resources }
            let ms = (CACurrentMediaTime() - start) * 1000
            if injected { baseline = ms } else { elapsed = ms }
            print("Room event unavailable injection", injected, ready == nil ? "direct" : "scheduled")
        }
        try await select(event: event, report: report, reference: reference, elapsed: elapsed, baseline: baseline)
    }
}

extension RoomRoute {
    /// An explicitly invoked, session-local registry. Nothing is persisted or
    /// offered to the normal launcher as a qualified technique.
    private func select(event: (any MTLEvent)?, report: NativeHardwareReport,
                        reference: Data, elapsed: Double, baseline: Double) async throws {
        guard let url = Bundle.main.executableURL else { throw RenderError.resources }
        let executable = try FileHandle(forReadingFrom: url)
        defer { try? executable.close() }
        var digest = SHA256()
        while let data = try executable.read(upToCount: 1 << 20), !data.isEmpty { digest.update(data: data) }
        let binary = digest.finalize().map { String(format: "%02x", $0) }.joined()
        let workload = "room640-" + SHA256.hash(data: reference).map { String(format: "%02x", $0) }.joined()
        let scope = "metal-\(host.renderer.device.registryID)-\(report.macOSVersion)"
        let evidence = TechniqueCatalog.Measurement(engineRevision: binary, workloadID: workload,
            hardwareScopeID: scope, cost: elapsed, benefit: baseline / elapsed)
        guard let evidence else { throw RenderError.resources }
        func decision(_ receipt: TechniqueCatalog.Measurement?, revision: String, hardware: String,
                      resource: Bool) throws -> TechniqueCatalog.Decision {
            let environment = report.techniqueEnvironment(engineRevision: revision, workloadID: workload,
                hardwareScopeID: hardware, resourceAvailability: ["event": resource ? .available : .unavailable])
            let document = TechniqueCatalog.RegistryDocument(techniques: [
                .init(id: "scheduled", qualification: .qualified, requiredResources: ["event"],
                      qualificationEvidence: receipt, fallbackID: "direct"),
                .init(id: "direct", qualification: .experimental)
            ])
            let catalog = try TechniqueCatalog.loadRegistry(from: JSONEncoder().encode(document))
            return catalog.select(preferences: ["scheduled"], explicitOptIn: ["direct"], environment: environment)
        }
        for name in ["missing", "stale", "hardware", "resource", "measured"] {
            let available = event != nil && name != "resource"
            let d = try decision(name == "missing" || event == nil ? nil : evidence,
                revision: name == "stale" ? "changed" : binary, hardware: name == "hardware" ? "other" : scope,
                resource: available)
            let useGraph = available && name == "measured"
            let reason: TechniqueCatalog.Rejection = name == "resource" && event != nil
                ? .unavailableResource("event", .unavailable) : .missingOrStaleEvidence("scheduled")
            guard d.selectedID == (useGraph ? "scheduled" : "direct"),
                  d.rejections == (useGraph ? [] : [reason]) else { throw RenderError.badCommand("Selection mismatch") }
            ready = d.selectedID == "scheduled" ? event : nil
            guard try await draw(scene()) == reference else { throw RenderError.resources }
            print("Room selector", name, d.selectedID ?? "none", d.rejections)
        }
        print("Room session executable", binary, "trial ms", elapsed, "direct ms", baseline)
    }
}
