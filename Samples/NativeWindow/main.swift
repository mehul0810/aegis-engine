import AegisAssets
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
    var intervalsURL: URL?
    var frameRate: NativeStreetFrameRate = .sixty
    var hasFrameRate = false
    while let argument = arguments.popFirst() {
        switch argument {
        case "--window-smoke" where !smoke:
            smoke = true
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
    if smoke {
        let count = try NativeStreetApp.probeWindow(layout: layout, title: "AEGIS · Presentation Check",
                                                    intervalsURL: intervalsURL, frameRate: frameRate)
        print("Native AppKit window presented \(count) Metal drawables.")
    } else {
        NativeStreetApp.run(layout: layout, title: "AEGIS Engine Lab", intervalsURL: intervalsURL, frameRate: frameRate)
    }
} catch DemoArgumentsError.usage {
    FileHandle.standardError.write(Data("Usage: aegis-demo [--window-smoke] [--fps 30|60|120] [--record-presentation OUTPUT_FILE]\n".utf8))
    exit(EXIT_FAILURE)
} catch {
    FileHandle.standardError.write(Data("AEGIS demo failed: \(error)\n".utf8))
    exit(EXIT_FAILURE)
}
