import AegisAssets
import AegisPlatform

let layout = try StreetPack.bundledLab()
if CommandLine.arguments.dropFirst().first == "--window-smoke" {
    let count = try NativeStreetApp.probeWindow(layout: layout, title: "AEGIS · Presentation Check")
    print("Native AppKit window presented \(count) Metal drawables.")
} else {
    NativeStreetApp.run(layout: layout, title: "AEGIS Engine Lab")
}
