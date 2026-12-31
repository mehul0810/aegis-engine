import CryptoKit
import Foundation

/// One actor at a time. Publish the whole directory with an exclusive rename,
/// so a cancelled render, failed write or existing cast never exposes a prefix.
@MainActor
final class CharacterCastExport {
    private struct Manifest: Encodable {
        let version: Int
        let population: CharacterPopulation?
        let lashCoverage: Bool?
        let separation: CharacterPopulation.Separation?
        let seed: String
        let first: String
        let locked: [String]
        let template: CharacterDesign.Project
        var actors = [Actor]()
        struct Actor: Encodable {
            let id: String
            let project: String
            let portrait: String
            let pngSHA256: String
        }
    }

    private let cast: CharacterCast
    private let workspace: CharacterLabSession
    private let output: CharacterOutputDirectory
    private var manifest: Manifest
    var completed: Int { manifest.actors.count }

    init(cast: CharacterCast, state: CharacterLabInspectorState, folder: URL) throws {
        try state.verifyCastSource()
        let source = state.session
        let alternate = state.alternate
        self.cast = cast
        manifest = Manifest(version: cast.population == nil ? 1 : 2, population: cast.population,
                            lashCoverage: source.hero.lashCoverage ? true : nil,
                            separation: cast.separation, seed: String(cast.seed), first: String(cast.first),
                            locked: cast.locked.map(\.key).sorted(),
                            template: .init(design: cast.template, pack: source.hero.pack, alternate: alternate))
        let base = manifest.template.base + (alternate ? "-alt" : "")
        let prefix = cast.population == nil ? "Cast" : "People"
        output = try CharacterOutputDirectory(parent: folder, name: "\(prefix)-\(base)-\(cast.seed)-\(cast.first)")
        workspace = try CharacterLabSession(portraitsOf: source)
    }

    func append() throws {
        let index = completed
        guard cast.designs.indices.contains(index) else { throw CharacterCast.Failure.invalidRange }
        let design = cast.designs[index]
        let id = String(cast.first + UInt64(index))
        let project = CharacterDesign.Project(design: design, pack: workspace.hero.pack,
                                              alternate: manifest.template.alternate)
        let file = "Actor-" + id
        do {
            try workspace.hero.apply(design)
            let image = try workspace.picture()
            let digest = SHA256.hash(data: image).map { String(format: "%02x", $0) }.joined()
            let item = Manifest.Actor(id: id, project: file + ".character.json",
                                      portrait: file + ".png", pngSHA256: digest)
            try output.write(project.encoded(), name: item.project)
            try output.write(image, name: item.portrait)
            manifest.actors.append(item)
        } catch let error as CharacterCast.Failure { throw error }
        catch { throw CharacterCast.Failure.cannotFit }
    }

    func publish() throws -> URL {
        guard completed == cast.designs.count else { throw CharacterCast.Failure.invalidRange }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try output.write(encoder.encode(manifest), name: "cast.json")
        return try output.publish()
    }
}
