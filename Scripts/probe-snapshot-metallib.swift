// Headless test helper. snapshot-metallib.py passes the verified library and ABI symbols.
import Foundation
import Metal

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

let arguments = CommandLine.arguments
guard arguments.count >= 3 else { fail("expected a library path and stage:name arguments") }
guard let device = MTLCreateSystemDefaultDevice() else { fail("no Metal device available") }
do {
    let library = try device.makeLibrary(URL: URL(fileURLWithPath: arguments[1]))
    for symbol in arguments.dropFirst(2) {
        let parts = symbol.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, let function = library.makeFunction(name: String(parts[1])) else {
            fail("missing or invalid Metal function: \(symbol)")
        }
        switch (parts[0], function.functionType) {
        case ("vertex", .vertex), ("fragment", .fragment): break
        default: fail("incorrect Metal function stage: \(symbol)")
        }
    }
    print("Loaded \(arguments.count - 2) required functions on \(device.name)")
} catch {
    fail("Metal library load failed: \(error)")
}
