import AegisAssets
import AegisCore
import AegisMetal
import AegisPlatform
import Darwin
import Foundation

enum DemoArgumentsError: Error {
    case usage
}

do {
    let layout = try StreetPack.bundledLab()
    var arguments = Array(CommandLine.arguments.dropFirst())[...]
    var smoke = false
    var continuity = false
    var intervalsURL: URL?
    var frameRate: NativeStreetFrameRate = .sixty
    var hasFrameRate = false
    while let argument = arguments.popFirst() {
        switch argument {
        case "--window-smoke" where !smoke:
            smoke = true
        case "--camera-continuity" where !continuity:
            continuity = true
        case "--fps" where !hasFrameRate:
            guard let value = arguments.popFirst(), let number = Int(value),
                  let parsed = NativeStreetFrameRate(rawValue: number) else { throw DemoArgumentsError.usage }
            frameRate = parsed
            hasFrameRate = true
        case "--record-presentation" where intervalsURL == nil:
            guard let path = arguments.popFirst(), !path.isEmpty, !path.hasPrefix("--") else {
                throw DemoArgumentsError.usage
            }
            intervalsURL = URL(fileURLWithPath: path)
        default:
            throw DemoArgumentsError.usage
        }
    }
    let camera = continuity ? StreetCameraContinuityOptions(
        proxy: CameraVisibilityProxy(lower: [-0.275, 0, -0.17], upper: [0.275, 1.815, 0.17])!,
        anticipation: 6.5, speed: 6) : nil
    let report: (@MainActor (StreetCameraStatus) -> Void)?
    if continuity {
        report = { status in print("Camera status: \(status)") }
    } else {
        report = nil
    }
    if smoke {
        let count = try NativeStreetApp.probeWindow(layout: layout, title: "AEGIS · Presentation Check",
                                                    intervalsURL: intervalsURL, frameRate: frameRate,
                                                    cameraContinuity: camera, cameraStatusChanged: report)
        print("Native AppKit window presented \(count) Metal drawables.")
    } else {
        NativeStreetApp.run(layout: layout, title: "AEGIS Engine Lab", intervalsURL: intervalsURL, frameRate: frameRate,
                            cameraContinuity: camera, cameraStatusChanged: report)
    }
} catch DemoArgumentsError.usage {
    FileHandle.standardError.write(Data("Usage: aegis-demo [--window-smoke] [--camera-continuity] [--fps 30|60|120] [--record-presentation OUTPUT_FILE]\n".utf8))
    exit(EXIT_FAILURE)
} catch {
    FileHandle.standardError.write(Data("AEGIS demo failed: \(error)\n".utf8))
    exit(EXIT_FAILURE)
}
