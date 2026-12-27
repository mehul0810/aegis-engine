import AegisMetal
import Foundation
import simd

/// The challenge compares velocities in whole millimeters per tick. The
/// scene and the number of reference renders remain fixed for every call.
struct MixedMotionTravel {
    let cameraMM: Int
    let slatMM: Int

    init?(camera: String, slats: String) {
        guard camera.utf8.count <= 3, slats.utf8.count <= 3,
              let x = Int(camera), let z = Int(slats),
              camera == String(x), slats == String(z),
              (1...20).contains(abs(x)), (1...60).contains(abs(z)) else { return nil }
        cameraMM = x
        slatMM = z
    }
}

enum MotionVerdict: String {
    case pass, reject, withheld, missing
}

struct MotionErrors {
    var refinements = [MixedFXImageError]()
    var reflected = MixedFXImageError()
    var current = MixedFXImageError()
    var reset = MixedFXImageError()
    var raw = MixedFXImageError()
    var corrected = MixedFXImageError()

    var tolerance: Float { max(0.001, current.rms * 0.1) }
    var outputs: [MixedFXImageError] { [current, reset, raw, corrected] }

    mutating func add(_ spatial: SIMD3<Float>, _ fresh: SIMD3<Float>,
                      _ uncorrected: SIMD3<Float>, _ candidate: SIMD3<Float>) {
        current.add(spatial)
        reset.add(fresh)
        raw.add(uncorrected)
        corrected.add(candidate)
    }

    func verdict(samples: Int, scaleMatches: Bool, stratified: Bool) -> MotionVerdict {
        let measures = refinements + outputs + (stratified ? [reflected] : [])
        guard samples > 0, refinements.count == 3, measures.allSatisfy({
            $0.count == samples && $0.rms.isFinite && $0.peak.isFinite
        }) else { return .missing }
        let fine = refinements[2]
        guard scaleMatches, refinements[0].rms > refinements[1].rms, refinements[1].rms > fine.rms,
              fine.rms <= tolerance, !stratified || reflected.rms <= tolerance else { return .withheld }
        return corrected.rms <= current.rms && corrected.rms <= reset.rms + fine.rms
            && corrected.peak <= reset.peak + fine.peak ? .pass : .reject
    }
}

// One row-major 2×2 block per revealed input. The first pixel of each
// block must be an even row and column, in strictly increasing input order.
func orderedBlocks(_ pixels: [Int], width: Int, height: Int) -> Bool {
    guard (2...1280).contains(width), (2...720).contains(height), width.isMultiple(of: 2), height.isMultiple(of: 2),
          (1...32_768).contains(pixels.count), pixels.count.isMultiple(of: 4) else { return false }
    var last = -1
    for i in stride(from: 0, to: pixels.count, by: 4) {
        let first = pixels[i]
        guard first > last, first < width * height, first.isMultiple(of: 2),
              (first / width).isMultiple(of: 2), pixels[i + 1] == first + 1,
              pixels[i + 2] == first + width, pixels[i + 3] == first + width + 1 else { return false }
        last = first
    }
    return true
}

func checkPhaseControls() throws {
    func error(_ x: Float, count: Int = 1) -> MixedFXImageError {
        var result = MixedFXImageError()
        for _ in 0..<count { result.add(.init(repeating: x)) }
        return result
    }
    func measurement(_ samples: [Float]) -> MotionErrors {
        let n = samples.count
        var data = MotionErrors(refinements: [0.03, 0.01, 0.005].map { error($0, count: n) },
                                reflected: error(0.004, count: n))
        for value in samples {
            data.add(.init(repeating: 0.1), .init(repeating: 0.2), .zero, .init(repeating: value))
        }
        return data
    }
    let masked = measurement([0.15, 0, 0, 0])
    let rejected = measurement([0.15])
    let valid = measurement([0.05])
    var drift = valid
    drift.reflected = error(0.011)
    var aliased = valid
    aliased.refinements[2] = aliased.refinements[1]
    let block = [0, 1, 8, 9]
    guard masked.verdict(samples: 4, scaleMatches: true, stratified: true) == .pass,
          rejected.verdict(samples: 1, scaleMatches: true, stratified: true) == .reject,
          drift.verdict(samples: 1, scaleMatches: true, stratified: true) == .withheld,
          aliased.verdict(samples: 1, scaleMatches: true, stratified: true) == .withheld,
          valid.verdict(samples: 1, scaleMatches: false, stratified: true) == .withheld,
          valid.verdict(samples: 2, scaleMatches: true, stratified: true) == .missing,
          measurement([.nan]).verdict(samples: 1, scaleMatches: true, stratified: true) == .missing,
          orderedBlocks(block, width: 8, height: 4),
          !orderedBlocks(block + block, width: 8, height: 4),
          !orderedBlocks([0, 1, 8], width: 8, height: 4),
          !orderedBlocks([0, 8, 1, 9], width: 8, height: 4) else {
        throw RenderError.badCommand("Moving reveal phase controls failed")
    }
}

// Preserve the sparse, linear RGB samples even for a rejected quality
// result. An interrupted measurement never publishes a partial file.
final class MotionSamples {
    private let destination: URL
    private var data: Data
    private let maximumBytes = 64 << 20

    init(directory: URL) throws {
        destination = directory.appendingPathComponent("moving-reveals.csv")
        guard directory.isFileURL, directory.path.utf8.count <= 4_000,
              (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
              !FileManager.default.fileExists(atPath: destination.path) else {
            throw RenderError.badCommand("Expected an existing directory without moving-reveals.csv")
        }
        let columns = ["grid4", "grid8", "grid16", "grid32", "reflected", "current", "reset", "raw", "corrected"]
        let names = columns.flatMap { name in ["r", "g", "b"].map { name + "_" + $0 } }
        data = Data(("camera_mm,slat_mm,tick,output_x,output_y," + names.joined(separator: ",") + "\n").utf8)
    }

    func append(travel: MixedMotionTravel, tick: Int, pixel: Int, width: Int, colors: [SIMD3<Float>]) throws {
        guard colors.count == 9, colors.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }) else {
            throw RenderError.badCommand("Invalid moving reveal sample")
        }
        var line = "\(travel.cameraMM),\(travel.slatMM),\(tick),\(pixel % width),\(pixel / width)"
        for color in colors { line += ",\(color.x),\(color.y),\(color.z)" }
        line += "\n"
        guard line.utf8.count <= maximumBytes - data.count else { throw RenderError.resources }
        data.append(contentsOf: line.utf8)
    }

    func publish() throws {
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".reveal-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: temporary) }
        let file = temporary.appendingPathComponent(destination.lastPathComponent)
        try data.write(to: file, options: .withoutOverwriting)
        // Linking in the same directory commits without replacing an
        // earlier capture, including a competing writer since admission.
        try FileManager.default.linkItem(at: file, to: destination)
    }
}
