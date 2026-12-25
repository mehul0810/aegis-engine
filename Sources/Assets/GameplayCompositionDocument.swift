import AegisCore
import Foundation

/// Bounded data-only JSON decoder. No callable names, scripts, file paths,
/// executable extensions or network services are part of the schema.
public enum GameplayCompositionDocument {
    public static let maximumEncodedBytes = 256 * 1024
    public enum Failure: Error, Equatable {
        case tooLarge
        case malformed(field: String)
        case duplicateField(name: String)
        case invalidDefinition(GameplayCompositionV1.Failure)
    }

    private enum ActionsLimit: AssetJSONArrayLimit { static let maximumCount = 256 }
    private enum MachinesLimit: AssetJSONArrayLimit { static let maximumCount = 32 }
    private enum StatesLimit: AssetJSONArrayLimit { static let maximumCount = 128 }
    private enum RulesLimit: AssetJSONArrayLimit { static let maximumCount = 256 }

    private struct Field: CodingKey {
        let stringValue: String
        let intValue: Int? = nil
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
        init(_ name: String) { stringValue = name }
    }

    private static func fields(_ decoder: Decoder, allowed: Set<String>) throws -> KeyedDecodingContainer<Field> {
        let container = try decoder.container(keyedBy: Field.self)
        if let unknown = container.allKeys.map(\.stringValue).sorted().first(where: { !allowed.contains($0) }) {
            throw Failure.malformed(field: path(decoder.codingPath + [Field(unknown)]))
        }
        return container
    }

    private static func path(_ keys: [any CodingKey]) -> String {
        keys.reduce("$") { result, key in
            key.intValue.map { result + "[\($0)]" } ?? result + "." + key.stringValue
        }
    }

    private struct Root: Decodable {
        let version: Int
        let actions: [ActionRow]
        let machines: [MachineRow]

        init(from decoder: Decoder) throws {
            let values = try GameplayCompositionDocument.fields(decoder, allowed: ["schemaVersion", "actions", "machines"])
            version = try values.decode(Int.self, forKey: .init("schemaVersion"))
            actions = try values.decode(BoundedJSONArray<ActionRow, ActionsLimit>.self, forKey: .init("actions")).values
            machines = try values.decode(BoundedJSONArray<MachineRow, MachinesLimit>.self, forKey: .init("machines")).values
        }
    }

    private struct ActionRow: Decodable {
        let value: GameplayCompositionV1.Action
        init(from decoder: Decoder) throws {
            let values = try GameplayCompositionDocument.fields(decoder, allowed: ["id", "provider"])
            value = .init(id: try values.decode(UInt16.self, forKey: .init("id")),
                          provider: try values.decodeIfPresent(UInt16.self, forKey: .init("provider")))
        }
    }

    private struct MachineRow: Decodable {
        let value: GameplayCompositionV1.Machine
        init(from decoder: Decoder) throws {
            let values = try GameplayCompositionDocument.fields(decoder, allowed: ["id", "states", "start", "rules"])
            let states = try values.decode(BoundedJSONArray<UInt16, StatesLimit>.self, forKey: .init("states")).values
            let rules = try values.decode(BoundedJSONArray<RuleRow, RulesLimit>.self, forKey: .init("rules")).values
            value = .init(id: try values.decode(UInt16.self, forKey: .init("id")), states: states,
                          start: try values.decode(UInt16.self, forKey: .init("start")), rules: rules.map(\.value))
        }
    }

    private struct RuleRow: Decodable {
        let value: GameplayRules.Rule
        init(from decoder: Decoder) throws {
            let values = try GameplayCompositionDocument.fields(decoder, allowed: ["from", "input", "to", "action", "provider"])
            value = .init(from: try values.decode(UInt16.self, forKey: .init("from")),
                          input: try values.decode(UInt16.self, forKey: .init("input")),
                          to: try values.decode(UInt16.self, forKey: .init("to")),
                          action: try values.decode(UInt16.self, forKey: .init("action")),
                          provider: try values.decodeIfPresent(UInt16.self, forKey: .init("provider")))
        }
    }

    /// JSONDecoder may choose one of multiple values for an object key.
    /// After the bounded structural scan, inspect member-name tokens only;
    /// delegate string/escape decoding and full JSON grammar to Foundation.
    /// In particular, escaped spellings of the same field are duplicates.
    private static func rejectDuplicateFields(_ data: Data) throws {
        let bytes = Array(data)
        var contexts: [UInt8] = []
        var objects: [Set<String>] = []
        let decoder = JSONDecoder()
        var index = 0
        func whitespace(_ byte: UInt8) -> Bool {
            byte == 0x20 || byte == 0x09 || byte == 0x0a || byte == 0x0d
        }
        while index < bytes.count {
            switch bytes[index] {
            case 0x7b: // {
                contexts.append(0x7b)
                objects.append([])
            case 0x5b: // [
                contexts.append(0x5b)
            case 0x7d: // }
                guard contexts.last == 0x7b, !objects.isEmpty else { throw Failure.malformed(field: "$") }
                contexts.removeLast()
                objects.removeLast()
            case 0x5d: // ]
                guard contexts.last == 0x5b else { throw Failure.malformed(field: "$") }
                contexts.removeLast()
            case 0x22: // quoted token
                let start = index
                index += 1
                while index < bytes.count && bytes[index] != 0x22 {
                    if bytes[index] == 0x5c { index += 1 } // skip escaped byte, including quote or backslash
                    index += 1
                }
                guard index < bytes.count else { throw Failure.malformed(field: "$") }
                let closing = index
                var next = closing + 1
                while next < bytes.count && whitespace(bytes[next]) { next += 1 }
                if next < bytes.count && bytes[next] == 0x3a {
                    guard contexts.last == 0x7b, !objects.isEmpty else { throw Failure.malformed(field: "$") }
                    // Every legal name is short ASCII even if entirely
                    // Unicode-escaped. Bound decoder scratch for unknown names.
                    guard closing - start < 256 else { throw Failure.malformed(field: "$") }
                    let token = Data(bytes[start...closing])
                    guard let name = try? decoder.decode(String.self, from: token) else {
                        throw Failure.malformed(field: "$")
                    }
                    guard objects[objects.count - 1].insert(name).inserted else {
                        throw Failure.duplicateField(name: name)
                    }
                }
            default:
                break
            }
            index += 1
        }
        guard contexts.isEmpty, objects.isEmpty else { throw Failure.malformed(field: "$") }
    }

    public static func decode(_ data: Data) throws -> GameplayCompositionV1 {
        guard data.count <= maximumEncodedBytes else { throw Failure.tooLarge }
        guard !data.isEmpty, !data.contains(0) else { throw Failure.malformed(field: "$") }
        do { try JSONPackShape.validate(data, maximumTokens: 40_000) }
        catch JSONPackShape.Rejection.tooLarge { throw Failure.tooLarge }
        catch { throw Failure.malformed(field: "$") }
        // The contract is UTF-8 JSON. Reject other encodings before scanning.
        guard String(data: data, encoding: .utf8) != nil else { throw Failure.malformed(field: "$") }
        try rejectDuplicateFields(data)

        let source: Root
        do { source = try JSONDecoder().decode(Root.self, from: data) }
        catch let failure as Failure { throw failure }
        catch is AssetJSONArrayLimitError { throw Failure.tooLarge }
        catch DecodingError.keyNotFound(let key, let context) {
            throw Failure.malformed(field: path(context.codingPath + [key]))
        }
        catch DecodingError.typeMismatch(_, let context) { throw Failure.malformed(field: path(context.codingPath)) }
        catch DecodingError.valueNotFound(_, let context) { throw Failure.malformed(field: path(context.codingPath)) }
        catch DecodingError.dataCorrupted(let context) { throw Failure.malformed(field: path(context.codingPath)) }
        catch { throw Failure.malformed(field: "$") }

        do { return try GameplayCompositionV1(version: source.version, actions: source.actions.map(\.value),
                                                machines: source.machines.map(\.value)) }
        catch let failure as GameplayCompositionV1.Failure { throw Failure.invalidDefinition(failure) }
    }
}
