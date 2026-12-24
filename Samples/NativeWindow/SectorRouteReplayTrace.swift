import AegisMetal
import AegisPlatform
import CryptoKit
import Foundation

/// The bundled streamed sector fixture's fixed 60 Hz input schedule for capture preflight.
/// Step counts describe the script, independently of the window's actual draw cadence.
struct SectorRouteReplayTrace {
    static let framesPerSecond = NativeStreetFrameRate.sixty.rawValue
    static let settleSteps = 3
    static let stepsToMiddle = 80
    static let stepsFromMiddleToGoal = 90
    static let stepsFromGoalToMiddle = 90

    private static let warmupSeconds = 60
    private static let measuredSeconds = 180
    static let warmupSteps = warmupSeconds * framesPerSecond

    private enum Control: String {
        case idle = "", right = "d", left = "a", action = "e", reset = "r"

        var input: NativeStreetSceneInput {
            let step = 1.0 / Double(SectorRouteReplayTrace.framesPerSecond)
            switch self {
            case .idle: return .init(elapsedSeconds: 0)
            case .right: return .init(elapsedSeconds: step, horizontal: 1)
            case .left: return .init(elapsedSeconds: step, horizontal: -1)
            case .action: return .init(elapsedSeconds: 0, action: true)
            case .reset: return .init(elapsedSeconds: 0, reset: true)
            }
        }

        var buttons: [String] { self == .idle ? [] : [rawValue] }
    }

    private struct Route: Encodable {
        struct Event: Encodable {
            let atSeconds: Double
            let buttons: [String]
        }

        let schemaVersion = 1
        let routeId = "streamed-sector-replay-60hz-v1"
        let inputSource = "fixed-time-trace"
        let durationSeconds: Int
        let events: [Event]
    }

    let inputs: [NativeStreetSceneInput]
    let objectiveSample: NativeFrameDiagnosticCaptureSession.ReplaySample
    let routeJSON: Data
    let sha256: String

    init() throws {
        let settled = Array(repeating: Control.idle, count: Self.settleSteps)
        let phases: [[Control]] = [
            Array(repeating: .right, count: Self.stepsToMiddle), settled,
            Array(repeating: .right, count: Self.stepsFromMiddleToGoal), settled, [.action],
            Array(repeating: .left, count: Self.stepsFromGoalToMiddle), settled, [.reset], settled,
        ]
        let cycle = phases.flatMap { $0 }
        let warmup = Self.period(seconds: Self.warmupSeconds, settled: settled, cycle: cycle)
        let measured = Self.period(seconds: Self.measuredSeconds, settled: settled, cycle: cycle)
        guard warmup.count == Self.warmupSteps,
              measured.count == Self.measuredSeconds * Self.framesPerSecond
        else { throw RenderError.badCommand("SectorRoute replay input count does not match the capture window") }

        guard let objective = measured.firstIndex(of: .action) else {
            throw RenderError.badCommand("The measured route has no objective action")
        }
        objectiveSample = .init(frameID: UInt64(objective + 1), routeFrameID: UInt64(warmup.count + objective + 1))
        let controls = warmup + measured
        let duration = Self.warmupSeconds + Self.measuredSeconds
        var events: [Route.Event] = []
        var previous: Control?
        for (index, control) in controls.enumerated() where control != previous {
            events.append(.init(atSeconds: Double(index) / Double(Self.framesPerSecond), buttons: control.buttons))
            previous = control
        }
        events.append(.init(atSeconds: Double(duration), buttons: []))

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var bytes = try encoder.encode(Route(durationSeconds: duration, events: events))
        bytes.append(0x0A)
        routeJSON = bytes
        sha256 = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        inputs = controls.map(\.input)
    }

    func validate(expectedSHA256: String) throws {
        guard expectedSHA256 == sha256 else {
            throw RenderError.badCommand("SectorRoute replay SHA-256 does not match the capture route")
        }
    }

    private static func period(seconds: Int, settled: [Control], cycle: [Control]) -> [Control] {
        let stepCount = seconds * framesPerSecond
        var controls = settled
        controls.reserveCapacity(stepCount)
        for _ in 0..<((stepCount - settled.count) / cycle.count) {
            controls.append(contentsOf: cycle)
        }
        // End each period after reset, with the remaining steps idle at the starting sector.
        controls.append(contentsOf: repeatElement(.idle, count: stepCount - controls.count))
        return controls
    }
}
