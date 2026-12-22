import Foundation
import Metal

/// Opt-in source composition for application-owned Metal entry points. Supply
/// trusted, shipped shader code only. Compile at setup, never during drawing.
/// The same direct lighting implementation is used by Street and snapshots.
public enum SurfaceShaderLibrary {
    public enum Failure: Error { case invalidSource }

    /// Keep the package's reference probe on the same verified shader source.
    package static func streetSource() throws -> String {
        try MetalShaderResources.Source.street.load()
    }

    public static func makeLibrary(device: any MTLDevice, source: String) throws -> any MTLLibrary {
        guard !source.isEmpty, source.utf8.prefix(262_145).count <= 262_144,
              !source.utf8.contains(0) else { throw Failure.invalidSource }

        let shared = try streetSource()
        let prefix = "#define AEGIS_SURFACE_LIBRARY 1\n" + shared
        let options = MTLCompileOptions()
        options.fastMathEnabled = false
        return try device.makeLibrary(
            source: prefix + "\n#undef AEGIS_SURFACE_LIBRARY\n#line 1 \"Application.metal\"\n" + source,
            options: options)
    }
}
