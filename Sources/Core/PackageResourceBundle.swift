import Foundation

/// Fallible SwiftPM resource lookup for package targets. The target supplies
/// a class from its own image and a literal bundle name, never asset input.
package struct PackageResourceBundle: Sendable {
    private let name: String
    private let marker: AnyClass

    package init(_ name: StaticString, marker: AnyClass) {
        self.name = name.description
        self.marker = marker
    }

    package func locate() -> Bundle? {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        if let override = environment["PACKAGE_RESOURCE_BUNDLE_PATH"] ?? environment["PACKAGE_RESOURCE_BUNDLE_URL"],
           override.hasPrefix("/"), let bundle = find(in: URL(fileURLWithPath: override)) {
            return bundle
        }
        #endif
        let owner = Bundle(for: marker)
        if let bundle = find(in: Bundle.main.resourceURL)
            ?? find(in: owner.resourceURL)
            ?? find(in: Bundle.main.bundleURL) {
            return bundle
        }
        // Classic SwiftPM places resources beside its XCTest plug-in.
        // Never search a parent directory in a shipping app or CLI.
        guard owner.bundleURL.pathExtension == "xctest" else { return nil }
        return find(in: owner.bundleURL.deletingLastPathComponent())
    }

    private func find(in directory: URL?) -> Bundle? {
        guard let url = directory?.appendingPathComponent(name, isDirectory: true) else { return nil }
        return Bundle(url: url)
    }

    package struct Unavailable: LocalizedError, CustomStringConvertible {
        fileprivate let name: String
        package var description: String { "Missing or invalid \(name). Restore the matching resources." }
        package var errorDescription: String? { description }
    }

    package func require() throws -> Bundle {
        guard let bundle = locate() else { throw Unavailable(name: name) }
        return bundle
    }
}
