import CryptoKit
import Darwin
import Foundation

extension NativeFrameDiagnosticCaptureSession.Report {
    public enum ExportFailure: Error, Equatable {
        case missingLedger, invalidDestination, alreadyExists, unavailable
    }

    /// Save the original event stream and any paired PNGs under one new directory.
    /// Use an existing private, caller-owned parent and run off the frame loop.
    /// An incomplete capture stays incomplete. No producer or reviewer is invoked.
    public func writeCapture(in parent: URL, runName: String) throws {
        guard let ledgerJSONL else { throw ExportFailure.missingLedger }
        guard parent.isFileURL, (parent.host ?? "").isEmpty, !parent.path.utf8.contains(0),
              Self.validComponent(runName) else { throw ExportFailure.invalidDestination }
        let root = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw ExportFailure.invalidDestination }
        defer { close(root) }

        let staging = ".aegis-\(UUID().uuidString)"
        guard mkdirat(root, staging, 0o700) == 0 else { throw ExportFailure.unavailable }
        var published = false
        defer {
            if !published { unlinkat(root, staging, AT_REMOVEDIR) }
        }
        let directory = try Self.openDirectory(root, staging)
        var pixels: Int32 = -1
        var images: Int32 = -1
        // Keep descriptors until publication settles. Cleanup needs no new file handles.
        defer {
            if !published {
                if images >= 0 {
                    for pair in visualSamples {
                        unlinkat(images, "\(pair.id).internal.png", 0)
                        unlinkat(images, "\(pair.id).output.png", 0)
                    }
                }
                if pixels >= 0 { unlinkat(pixels, "visual-samples", AT_REMOVEDIR) }
                unlinkat(directory, "pixels", AT_REMOVEDIR)
                unlinkat(directory, "resource-binding.json", 0)
                unlinkat(directory, "resource-samples.csv", 0)
                unlinkat(directory, "route-start.json", 0)
                unlinkat(directory, "capture-events.jsonl", 0)
            }
            if images >= 0 { close(images) }
            if pixels >= 0 { close(pixels) }
            close(directory)
        }
        try Self.write(ledgerJSONL, in: directory, name: "capture-events.jsonl")
        if let replayStartUTC {
            let binding = RouteStartBinding(capturedAtUTC: replayStartUTC.ISO8601Format(.init(includingFractionalSeconds: true)),
                                            inputSha256: Self.digest(ledgerJSONL))
            try Self.write(JSONEncoder().encode(binding), in: directory, name: "route-start.json")
        }
        if let resourceWindow, let csv = resourceWindow.csv {
            let binding = ResourceBinding(events: ledgerJSONL, csv: csv, rows: resourceWindow.rows)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try Self.write(csv, in: directory, name: "resource-samples.csv")
            try Self.write(encoder.encode(binding), in: directory, name: "resource-binding.json")
        }
        if !visualSamples.isEmpty {
            guard visualSamples.allSatisfy({ Self.validComponent($0.id) }) else { throw ExportFailure.unavailable }
            pixels = try Self.makeDirectory(directory, "pixels")
            images = try Self.makeDirectory(pixels, "visual-samples")
            for pair in visualSamples {
                try Self.write(pair.internalPNG, in: images, name: "\(pair.id).internal.png")
                try Self.write(pair.outputPNG, in: images, name: "\(pair.id).output.png")
            }
        }
        guard renameatx_np(root, staging, root, runName, UInt32(RENAME_EXCL)) == 0 else {
            throw errno == EEXIST ? ExportFailure.alreadyExists : ExportFailure.unavailable
        }
        published = true
    }

    private struct RouteStartBinding: Encodable {
        let schemaVersion = 1
        let capturedAtUTC: String
        let inputSha256: String
    }

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    /// Created off the render path from the settled rows in CSV order.
    private struct ResourceBinding: Encodable {
        struct Frame: Encodable {
            let frameId: UInt64
            let routeFrameIdSha256: String
        }

        let schemaVersion = 1
        let inputSha256: String
        let resourceSamplesSha256: String
        let frames: [Frame]

        init(events: Data, csv: Data, rows: [NativeFrameDiagnosticCaptureSession.FrameResources]) {
            inputSha256 = digest(events)
            resourceSamplesSha256 = digest(csv)
            frames = rows.map { row in
                let route = NativeFrameDiagnosticCollector.routeIdentifier(row.routeFrameID)
                return Frame(frameId: row.frameID, routeFrameIdSha256: digest(Data(route.utf8)))
            }
        }
    }

    private static func validComponent(_ name: String) -> Bool {
        (1...128).contains(name.utf8.count) && name.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    private static func makeDirectory(_ parent: Int32, _ name: String) throws -> Int32 {
        guard mkdirat(parent, name, 0o700) == 0 else { throw ExportFailure.unavailable }
        return try openDirectory(parent, name)
    }

    private static func openDirectory(_ parent: Int32, _ name: String) throws -> Int32 {
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ExportFailure.unavailable }
        return fd
    }

    private static func write(_ bytes: Data, in directory: Int32, name: String) throws {
        let fd = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ExportFailure.unavailable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: bytes)
            try handle.close()
        } catch { throw ExportFailure.unavailable }
    }
}
