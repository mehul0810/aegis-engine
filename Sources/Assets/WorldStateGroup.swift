import Foundation

/// One atomic publication boundary for a bounded set of regions. Serialize
/// all access on one storage owner, outside simulation and rendering.
public struct WorldStateGroup: Equatable, Sendable {
    public enum Failure: Error, Equatable { case invalid, capacity, stale }
    public static let maximumRegions = 16
    private static let magic = Data("AEGGRP01".utf8)
    public private(set) var pages: [UInt64: WorldStatePage]

    /// Entity IDs are unique across the group. Pages can advance independently
    /// but participating regions must meet at a completed tick to transfer.
    public init(_ regions: [WorldStatePage]) throws {
        guard (2...Self.maximumRegions).contains(regions.count) else { throw Failure.invalid }
        var owners = Set<UInt64>()
        pages = [:]
        for page in regions {
            guard pages.updateValue(page, forKey: page.region) == nil else { throw Failure.invalid }
            for id in page.deltas.keys {
                guard owners.insert(id).inserted else { throw Failure.invalid }
            }
        }
    }

    /// Stage a change on a copy of the last committed group. The caller
    /// confirms shared observation coordinates and portable event meanings.
    /// Return old-to-new event IDs. Discard old callbacks after transfer.
    @discardableResult
    public mutating func transfer(entity: UInt64, from source: UInt64, to destination: UInt64,
                                  cell: UInt64, observationSpace: UInt64) throws -> [UInt64: UInt64] {
        guard var origin = pages[source], var arrival = pages[destination] else { throw Failure.invalid }
        let ids = try origin.move(entity, to: &arrival, cell: cell, space: observationSpace)
        pages[source] = origin
        pages[destination] = arrival
        return ids
    }

    private func encoded() throws -> Data {
        var data = Self.magic
        func append(_ value: UInt64) {
            withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
        }
        append(UInt64(pages.count))
        for (region, page) in pages.sorted(by: { $0.key < $1.key }) {
            let bytes = page.encoded()
            guard bytes.count + 16 <= CheckpointStore.maximumPayload - data.count else { throw Failure.capacity }
            append(region)
            append(UInt64(bytes.count))
            data.append(bytes)
        }
        return data
    }

    private static func decode(_ data: Data) throws -> Self {
        guard data.starts(with: magic), data.count <= CheckpointStore.maximumPayload else { throw Failure.invalid }
        var offset = data.startIndex + magic.count
        func read() throws -> UInt64 {
            guard data.endIndex - offset >= 8 else { throw Failure.invalid }
            defer { offset += 8 }
            return data[offset..<(offset + 8)].reduce(0) { ($0 << 8) | UInt64($1) }
        }
        let count = try read()
        guard (2...UInt64(maximumRegions)).contains(count) else { throw Failure.invalid }
        var regions: [WorldStatePage] = []
        for _ in 0..<count {
            let id = try read(), size = try read()
            guard regions.last.map({ $0.region < id }) ?? true,
                  size <= UInt64(data.endIndex - offset) else { throw Failure.invalid }
            let end = offset + Int(size)
            let bytes = data[offset..<end]
            let page = try WorldStatePage.decode(bytes, region: id)
            // Standalone V1 migrates on write. A grouped snapshot must
            // reproduce its bytes for the expected-prior comparison.
            guard page.encoded() == bytes else { throw Failure.invalid }
            regions.append(page)
            offset = end
        }
        guard offset == data.endIndex else { throw Failure.invalid }
        return try Self(regions)
    }

    public static func load(from store: CheckpointStore) throws -> Self? {
        try store.load().map(decode)
    }

    /// Supply nil only for an empty directory. Publish the staged group in
    /// memory only after this returns. This guard does not lock out writers.
    public func save(to store: CheckpointStore, replacing previous: Self?,
                     beforePublish: () throws -> Void = {}) throws {
        if let previous {
            guard previous.pages.keys == pages.keys,
                  pages.allSatisfy({ id, page in
                      guard let old = previous.pages[id] else { return false }
                      return page.tick >= old.tick && page.lastIssuedID >= old.lastIssuedID
                  }) else { throw Failure.invalid }
        }
        let bytes = try encoded()
        guard try store.load() == previous?.encoded() else { throw Failure.stale }
        try store.save(bytes, validate: { _ = try Self.decode($0) }, beforePublish: beforePublish)
    }
}
