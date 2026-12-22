import Foundation
import Metal

/// Opt-in source composition for application-owned Metal entry points. Supply
/// trusted, shipped shader code only. Compile at setup, never during drawing.
/// The same direct lighting implementation is used by Street and snapshots.
public enum SurfaceShaderLibrary {
    public enum Failure: Error { case invalidSource }

    public static func makeLibrary(device: any MTLDevice, source: String) throws -> any MTLLibrary {
        guard !source.isEmpty, source.utf8.prefix(262_145).count <= 262_144,
              !source.utf8.contains(0) else { throw Failure.invalidSource }
        guard let url = try MetalShaderResources.require().url(forResource: "Street", withExtension: "metal",
                                           subdirectory: "Geometry") else { throw RenderError.resources }
        let shared = try String(contentsOf: url, encoding: .utf8)
        let prefix = "#define AEGIS_SURFACE_LIBRARY 1\n" + shared
        let options = MTLCompileOptions()
        options.fastMathEnabled = false
        return try device.makeLibrary(
            source: prefix + "\n#undef AEGIS_SURFACE_LIBRARY\n#line 1 \"Application.metal\"\n" + source,
            options: options)
    }
}
