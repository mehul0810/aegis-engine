import AegisCore
import Foundation

/// One atomic publication boundary for a bounded set of regions. Serialize
/// all access on one storage owner, outside simulation and rendering.
public struct WorldStateGroup: Equatable, Sendable {
    public enum Failure: Error, Equatable { case invalid, capacity, stale }
    public static let maximumRegions = 16

    /// One serialized owner per directory. Keep the last acknowledged group
    /// as the comparison base until the returned job succeeds.
    public final class Writer {
        public static let minimumReservation = 16 * 1_048_576
        private let publication: CheckpointPublication

        public init(store: CheckpointStore, jobs: EngineJobSystem, estimatedMemoryBytes: Int) throws {
            publication = try CheckpointPublication(store: store, jobs: jobs,
                estimatedMemoryBytes: estimatedMemoryBytes, minimum: Self.minimumReservation)
        }

        public init(store: CheckpointStore, runtime: EngineRuntime, estimatedMemoryBytes: Int) throws {
            publication = try CheckpointPublication(store: store, jobs: runtime,
                estimatedMemoryBytes: estimatedMemoryBytes, minimum: Self.minimumReservation)
        }

        /// Capture value snapshots. Encoding, stale checks, schema validation
        /// and publication run on the worker. Supply the validator exactly
        /// when the proposed group has a simulation record.
        public func submit(_ group: WorldStateGroup, replacing previous: WorldStateGroup?,
            validatingSimulation validate: (@Sendable (Data, WorldStateGroup) throws -> Void)? = nil
        ) throws -> EngineJobHandle<Void> {
            try publication.submit {
                guard (group.simulation != nil) == (validate != nil) else { throw Failure.invalid }
                return { store in
                    if let validate {
                        try group.save(to: store, replacing: previous, validatingSimulation: validate,
                                       beforePublish: { try Task.checkCancellation() })
                    } else {
                        try group.save(to: store, replacing: previous,
                                       beforePublish: { try Task.checkCancellation() })
                    }
                }
            }
        }
    }
    private static let magic = Data("AEGGRP01".utf8)
    private static let simulationMagic = Data("AEGGRP02".utf8)
    /// A game-versioned record at the shared completed tick, if present.
    public private(set) var simulation: Data?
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

    /// Capture all participants at a common simulation boundary. The game
    /// owns the record format and must validate it before publication and use.
    public init(_ regions: [WorldStatePage], simulation: Data) throws {
        guard !simulation.isEmpty else { throw Failure.invalid }
        guard simulation.count <= CheckpointStore.maximumPayload else { throw Failure.capacity }
        try self.init(regions)
        guard let tick = regions.first?.tick, regions.allSatisfy({
            $0.tick == tick && ($0.pending.first.map { $0.tick > tick } ?? true)
        }) else { throw Failure.invalid }
        // Detach a slice from its potentially much larger backing storage.
        self.simulation = simulation.withUnsafeBytes { Data($0) }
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
        var data = simulation == nil ? Self.magic : Self.simulationMagic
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
        if let simulation {
            guard simulation.count <= CheckpointStore.maximumPayload - data.count else { throw Failure.capacity }
            data.append(simulation)
        }
        return data
    }

    private static func decode(_ data: Data) throws -> Self {
        let attached = data.starts(with: simulationMagic)
        guard attached || data.starts(with: magic), data.count <= CheckpointStore.maximumPayload
        else { throw Failure.invalid }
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
        if attached { return try Self(regions, simulation: Data(data[offset...])) }
        guard offset == data.endIndex else { throw Failure.invalid }
        return try Self(regions)
    }

    public static func load(from store: CheckpointStore) throws -> Self? {
        let group = try store.load().map(decode)
        guard group?.simulation == nil else { throw Failure.invalid }
        return group
    }

    /// Reject a missing record or a semantic mismatch even if the checksum passes.
    public static func loadSimulation(from store: CheckpointStore,
                                      validatingSimulation validate: (Data, Self) throws -> Void) throws -> Self? {
        guard let bytes = try store.load() else { return nil }
        let group = try decode(bytes)
        guard let record = group.simulation else { throw Failure.invalid }
        try validate(record, group)
        return group
    }

    /// Supply nil only for an empty directory. Publish the staged group in
    /// memory only after this returns. This guard does not lock out writers.
    public func save(to store: CheckpointStore, replacing previous: Self?,
                     beforePublish: () throws -> Void = {}) throws {
        guard simulation == nil else { throw Failure.invalid }
        try publish(to: store, replacing: previous, beforePublish: beforePublish)
    }

    public func save(to store: CheckpointStore, replacing previous: Self?,
                     validatingSimulation validate: (Data, Self) throws -> Void,
                     beforePublish: () throws -> Void = {}) throws {
        guard let simulation else { throw Failure.invalid }
        try validate(simulation, self)
        try publish(to: store, replacing: previous, beforePublish: beforePublish)
    }

    private func publish(to store: CheckpointStore, replacing previous: Self?,
                         beforePublish: () throws -> Void) throws {
        if let previous {
            guard simulation != nil || previous.simulation == nil else { throw Failure.invalid }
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
