import AegisAssets
import CryptoKit
import Darwin
import Foundation

extension PopulationCheck {
    /// This fixed lab persists the 10,000 background residents only. Six bytes
    /// per slot keep the page within the existing 64 KiB checkpoint boundary.
    static func persist(_ world: District, directory: URL, recording: Bool) throws -> String {
        var page = Data("AEGPOP01".utf8)
        for slot in 500..<10500 {
            let id = world.slots[slot]
            let item = world.records[id]
            guard let identity = UInt16(exactly: id), let time = UInt16(exactly: item.tick),
                  item.distance < 4096, item.events < 8, (1...2).contains(item.action)
            else { throw Failure.storage }
            let fields = UInt16(item.distance | (item.events << 12) | ((item.action - 1) << 15))
            for word in [identity, time, fields] {
                withUnsafeBytes(of: word.littleEndian) { page.append(contentsOf: $0) }
            }
        }
        if recording && mkdir(directory.path, 0o700) != 0 { throw Failure.storage }
        let store = try CheckpointStore(directory: directory)
        if recording {
            try store.save(page, validate: { guard $0 == page else { throw Failure.storage } })
        }
        // Accept only the canonical 720-tick fixture before decoding any fields.
        guard let bytes = try store.load(), bytes == page else { throw Failure.storage }
        func read(_ offset: Int) -> UInt64 { UInt64(bytes[offset]) | UInt64(bytes[offset + 1]) << 8 }
        var resumed = world
        resumed.slots = Array(repeating: -1, count: world.slots.count)
        resumed.records = Array(repeating: Record(), count: world.records.count)
        for slot in 500..<10500 {
            let start = 8 + (slot - 500) * 6
            let id = Int(read(start))
            let fields = read(start + 4)
            guard id == world.slots[slot], resumed.records[id].tick == 0 else { throw Failure.storage }
            resumed.slots[slot] = id
            resumed.records[id] = Record(tick: read(start + 2), events: (fields >> 12) & 7,
                action: 1 + (fields >> 15), distance: fields & 4095)
        }
        guard resumed.slots[500..<10500] == world.slots[500..<10500],
              resumed.page(500..<10500) == world.page(500..<10500) else { throw Failure.storage }
        // Continue the background band for one full interval without exchanges.
        for tick in UInt64(721)...780 {
            for slot in stride(from: 500 + Int(tick - 721), to: 10500, by: 60) {
                try resumed.update(slot, tick: tick)
                let id = resumed.slots[slot]
                let item = resumed.records[id]
                let phase = UInt64(id % 120)
                guard item.tick == tick, item.events == (tick + phase) / 120,
                      item.distance == tick * UInt64(1 + id % 3),
                      item.action == ((tick + phase) % 360 < 180 ? 1 : 2) else { throw Failure.storage }
            }
        }
        return SHA256.hash(data: resumed.page(500..<10500)).map { String(format: "%02x", $0) }.joined()
    }
}
