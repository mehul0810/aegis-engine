import Darwin
import Foundation

private enum OutputFormat {
    case text
    case json
}

private enum CommandLineError: Error, CustomStringConvertible {
    case usage(String)

    var description: String {
        switch self {
        case .usage(let message): message
        }
    }
}

@main
private enum AegisScenePreflightCommand {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments == ["--help"] || arguments == ["help"] {
            print(usage)
            return
        }

        do {
            let (options, format) = try parse(arguments)
            let report = ScenePreflight.run(options)
            write(report, format: format)
            exit(report.status == "valid" ? EXIT_SUCCESS : EXIT_FAILURE)
        } catch let error as CommandLineError {
            FileHandle.standardError.write(Data("\(error)\n\(usage)\n".utf8))
            exit(2)
        } catch {
            FileHandle.standardError.write(Data("aegis-scene: command failed.\n".utf8))
            exit(2)
        }
    }

    private static let usage = """
    Usage:
      aegis-scene <validate|inspect> --scene <scene.json> --manifest <assets.json> [--format text|json]

    The manifest maps positive mesh identifiers to relative local pack paths.
    Both commands perform the same headless scene and referenced-asset checks.
    """

    private static func parse(_ arguments: [String]) throws -> (PreflightOptions, OutputFormat) {
        guard let command = arguments.first, command == "validate" || command == "inspect" else {
            throw CommandLineError.usage("Choose either validate or inspect.")
        }
        var scenePath: String?
        var manifestPath: String?
        var format: OutputFormat = .text
        var index = 1
        while index < arguments.count {
            let option = arguments[index]
            guard index + 1 < arguments.count else {
                throw CommandLineError.usage("Missing a value for \(option).")
            }
            let value = arguments[index + 1]
            switch option {
            case "--scene":
                guard scenePath == nil, !value.isEmpty else {
                    throw CommandLineError.usage("Provide --scene once with a file path.")
                }
                scenePath = value
            case "--manifest":
                guard manifestPath == nil, !value.isEmpty else {
                    throw CommandLineError.usage("Provide --manifest once with a file path.")
                }
                manifestPath = value
            case "--format":
                switch value {
                case "text": format = .text
                case "json": format = .json
                default: throw CommandLineError.usage("The output format must be text or json.")
                }
            default:
                throw CommandLineError.usage("Unknown option \(option).")
            }
            index += 2
        }
        guard let scenePath, let manifestPath else {
            throw CommandLineError.usage("Both --scene and --manifest are required.")
        }
        return (PreflightOptions(command: command, scenePath: scenePath,
                                 manifestPath: manifestPath), format)
    }

    private static func write(_ report: PreflightReport, format: OutputFormat) {
        switch format {
        case .json:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            do {
                let data = try encoder.encode(report)
                FileHandle.standardOutput.write(data)
                FileHandle.standardOutput.write(Data([0x0A]))
            } catch {
                FileHandle.standardError.write(Data("aegis-scene: could not encode the report.\n".utf8))
            }
        case .text:
            let success = report.status == "valid"
            print("Scene preflight \(success ? "passed" : "failed") (\(report.command)).")
            print("Scene: \(report.scene.path)")
            if let schemaVersion = report.scene.schemaVersion {
                print("Schema: \(schemaVersion)")
            }
            if let instanceCount = report.scene.instanceCount {
                print("Views: \(report.scene.viewIdentifiers.count) [\(report.scene.viewIdentifiers.map(String.init).joined(separator: ", "))]")
                print("Instances: \(instanceCount); unique meshes: \(report.scene.meshIdentifiers.map(String.init).joined(separator: ", "))")
            }
            print("Asset manifest: \(report.assetManifest.path)")
            if let assetCount = report.assetManifest.assetCount {
                print("Manifest entries: \(assetCount); resolved assets: \(report.assetManifest.resolvedAssets.count)")
            }
            for diagnostic in report.diagnostics {
                let references = [
                    diagnostic.view.map { "view \($0)" },
                    diagnostic.instance.map { "instance \($0)" },
                    diagnostic.asset.map { "asset \($0)" }
                ].compactMap { $0 }.joined(separator: ", ")
                let context = references.isEmpty ? "" : " (\(references))"
                print("ERROR [\(diagnostic.code)] \(diagnostic.sourceField)\(context): \(diagnostic.message)")
            }
            if success {
                for asset in report.assetManifest.resolvedAssets {
                    print("Asset \(asset.identifier): \(asset.path), \(asset.vertexCount) vertices, \(asset.indexCount) indices")
                }
            }
        }
    }
}
