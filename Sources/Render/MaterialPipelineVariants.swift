/// Eager, bounded shader specialization. Build once during loading. A missing
/// variant always leaves the caller's ordinary pipeline available.
public struct MaterialPipelineVariants<State> {
    public enum InvalidPlan: Error { case invalidKeys }
    private let states: [Int32: State]
    public let unavailable: [Int32]

    public init(keys: [Int32], build: (Int32) throws -> State) throws {
        guard keys.count <= 8, keys.allSatisfy({ $0 >= 0 }),
              Set(keys).count == keys.count else { throw InvalidPlan.invalidKeys }
        var compiled = [Int32: State]()
        var failed = [Int32]()
        for key in keys {
            do { compiled[key] = try build(key) }
            catch { failed.append(key) }
        }
        states = compiled
        unavailable = failed
    }

    /// Never round a malformed floating-point material tag to a valid variant.
    public subscript(tag: Float) -> State? {
        guard let key = Int32(exactly: tag) else { return nil }
        return states[key]
    }
}
