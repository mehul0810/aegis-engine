import CryptoKit
import Darwin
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
    private let output: CastDirectory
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
        output = try CastDirectory(parent: folder, name: "\(prefix)-\(base)-\(cast.seed)-\(cast.first)")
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

/// Hold the chosen parent and our private staging directory open across
/// AppKit turns. Never recursively remove a folder supplied by the caller.
private final class CastDirectory {
    typealias Failure = CharacterCast.Failure
    let parent: URL
    private let root: Int32
    private let staging = ".aegis-cast-" + UUID().uuidString
    private let directory: Int32
    private let name: String
    private var files = [String: ino_t]()
    private var published = false

    init(parent: URL, name: String) throws {
        guard parent.isFileURL, (parent.host ?? "").isEmpty, !parent.path.utf8.contains(0)
        else { throw Failure.destination }
        self.parent = parent
        self.name = name
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let fd = open(parent.path, flags)
        guard fd >= 0 else { throw Failure.destination }
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == -1, errno == ENOENT,
              mkdirat(fd, staging, 0o700) == 0 else {
            close(fd)
            throw Failure.destination
        }
        let child = openat(fd, staging, flags)
        guard child >= 0 else {
            unlinkat(fd, staging, AT_REMOVEDIR)
            close(fd)
            throw Failure.destination
        }
        root = fd
        directory = child
    }

    private var stillOwned: Bool {
        var opened = stat(), named = stat()
        return fstat(directory, &opened) == 0 &&
            fstatat(root, staging, &named, AT_SYMLINK_NOFOLLOW) == 0 &&
            opened.st_ino == named.st_ino && opened.st_dev == named.st_dev
    }

    private func matches(_ file: String, _ inode: ino_t) -> Bool {
        var current = stat()
        return fstatat(directory, file, &current, AT_SYMLINK_NOFOLLOW) == 0 && current.st_ino == inode
    }

    deinit {
        if !published {
            for (file, inode) in files where matches(file, inode) { unlinkat(directory, file, 0) }
            if stillOwned { unlinkat(root, staging, AT_REMOVEDIR) }
        }
        close(directory)
        close(root)
    }

    func write(_ bytes: Data, name file: String) throws {
        guard !published, stillOwned else { throw Failure.destination }
        let fd = openat(directory, file, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.destination }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Failure.destination }
        files[file] = info.st_ino
        do {
            try handle.write(contentsOf: bytes)
            try handle.close()
        } catch { throw Failure.destination }
    }

    func publish() throws -> URL {
        let path = parent.appendingPathComponent(staging, isDirectory: true)
        guard !published, stillOwned,
              let contents = try? FileManager.default.contentsOfDirectory(atPath: path.path),
              Set(contents) == Set(files.keys), files.allSatisfy({ matches($0.key, $0.value) }),
              renameatx_np(root, staging, root, name, UInt32(RENAME_EXCL)) == 0
        else { throw Failure.destination }
        published = true
        return parent.appendingPathComponent(name, isDirectory: true)
    }
}
