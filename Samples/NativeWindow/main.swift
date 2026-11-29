import AegisAssets
import AegisPlatform
import Darwin
import Foundation

enum DemoArgumentsError: Error {
    case usage
}

do {
    let layout = try StreetPack.bundledLab()
    var arguments = Array(CommandLine.arguments.dropFirst())
    let smoke = arguments.first == "--window-smoke"
    if smoke { arguments.removeFirst() }
    var intervalsURL: URL?
    if !arguments.isEmpty {
        guard arguments.count == 2, arguments[0] == "--record-presentation", !arguments[1].isEmpty else {
            throw DemoArgumentsError.usage
        }
        intervalsURL = URL(fileURLWithPath: arguments[1])
    }
    if smoke {
        let count = try NativeStreetApp.probeWindow(layout: layout, title: "AEGIS · Presentation Check",
                                                    intervalsURL: intervalsURL)
        print("Native AppKit window presented \(count) Metal drawables.")
    } else {
        NativeStreetApp.run(layout: layout, title: "AEGIS Engine Lab", intervalsURL: intervalsURL)
    }
} catch DemoArgumentsError.usage {
    FileHandle.standardError.write(Data("Usage: aegis-demo [--window-smoke] [--record-presentation OUTPUT_FILE]\n".utf8))
    exit(EXIT_FAILURE)
} catch {
    FileHandle.standardError.write(Data("AEGIS demo failed: \(error)\n".utf8))
    exit(EXIT_FAILURE)
}
