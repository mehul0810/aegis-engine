import AegisMetal
import CryptoKit
import Foundation

/// A same-device repeatability oracle. The first session is the reference;
/// no existing baseline file is ever replaced.
@MainActor
final class RouteVisualCheck {
    private static let ticks = [1, 8, 12, 16, 22, 25, 28, 32]
    private struct Frame: Codable, Equatable {
        let tick: Int
        let width: Int
        let height: Int
        let sha256: String
    }
    private var reference: [Frame] = []
    private var matched = 0
    private var rejectedChange = false
    private let output: URL?

    init(export: Bool) throws {
        if export {
            let url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("aegis-route-captures")
            guard mkdir(url.path, 0o700) == 0 else { throw RenderError.badCommand("Capture folder must be new") }
            output = url
        } else { output = nil }
    }

    private func matches(_ frame: Frame, index: Int) -> Bool {
        reference.indices.contains(index) && reference[index] == frame
    }

    func inspect(tick: Int, width: Int, height: Int, pixels: Data,
                 changed: Data?, cycle: Int) throws {
        guard let index = Self.ticks.firstIndex(of: tick) else { return }
        let small = tick == 22 || tick == 25
        guard width == (small ? 512 : 640), height == (small ? 288 : 360),
              pixels.count == width * height * 4 else { throw RenderError.resources }
        func frame(_ bytes: Data) -> Frame {
            Frame(tick: tick, width: width, height: height,
                  sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        }
        let current = frame(pixels)
        if cycle == 0 {
            guard reference.count == index else { throw RenderError.resources }
            reference.append(current)
            if let output {
                try pixels.write(to: output.appendingPathComponent("tick-\(tick).bgra"), options: .withoutOverwriting)
            }
        } else {
            guard matched == index, matches(current, index: index) else {
                throw RenderError.badCommand("Visual mismatch at tick \(tick)")
            }
            matched += 1
            if tick == 12 {
                guard let changed, changed.count == pixels.count, !matches(frame(changed), index: index)
                else { throw RenderError.badCommand("Missing camera cut went undetected") }
                rejectedChange = true
            }
        }
    }

    func finish() throws {
        guard matched == Self.ticks.count, rejectedChange else { throw RenderError.resources }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(reference)
        if let output {
            try data.write(to: output.appendingPathComponent("frames.json"), options: .withoutOverwriting)
        }
        print("Visual checkpoints", matched, "missing cut rejected", SHA256.hash(data: data))
    }
}
