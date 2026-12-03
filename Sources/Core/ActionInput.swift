/// A physical input address. Device slots and element codes are assigned by the caller.
public enum InputControl: Hashable, Sendable {
    case key(UInt16)
    case controllerButton(device: UInt8, code: UInt16)
    case controllerAxis(device: UInt8, code: UInt16)

    fileprivate var device: UInt8? {
        switch self {
        case .key: nil
        case let .controllerButton(device, _), let .controllerAxis(device, _): device
        }
    }
}

/// Ordered transitions assigned to a simulation tick by the caller. A native adapter should
/// filter OS key repeats and emit fresh transitions on the same serial timeline as lifecycle events.
public enum ActionInputEvent: Sendable {
    case key(UInt16, down: Bool)
    case button(device: UInt8, code: UInt16, down: Bool)
    case axis(device: UInt8, code: UInt16, value: Float)
    case focus(Bool)
    case connected(UInt8)
    case disconnected(UInt8)
}

public enum ActionInputError: Error, Equatable {
    case tooManyBindings, duplicateControl, invalidDeadZone, tooManyEvents, nonfiniteAxis
}

/// Experimental, platform-independent input for one fixed-step consumer. Action identifiers
/// belong to the game. One call to advance consumes one tick, including ticks with no events.
public struct ActionInput<Action: Hashable & Sendable>: Sendable {
    public struct Binding: Equatable, Sendable {
        public let control: InputControl
        public let action: Action
        public let inverted: Bool

        public init(_ control: InputControl, to action: Action, inverted: Bool = false) {
            self.control = control
            self.action = action
            self.inverted = inverted
        }
    }

    public struct Bindings: Sendable {
        fileprivate let ordered: [Binding]
        fileprivate let byControl: [InputControl: Binding]
        fileprivate let byAction: [Action: [Binding]]
        fileprivate let deadZone: Float

        /// At most one action per control. Several controls may contribute to the same action.
        /// Axis magnitudes at or below the dead zone are zero. Larger values retain their scale.
        public init(_ ordered: [Binding], deadZone: Float = 0) throws {
            guard ordered.count <= ActionInput.maximumBindings else { throw ActionInputError.tooManyBindings }
            guard deadZone.isFinite, (0..<1).contains(deadZone) else { throw ActionInputError.invalidDeadZone }
            var byControl: [InputControl: Binding] = [:]
            for binding in ordered {
                guard byControl.updateValue(binding, forKey: binding.control) == nil else {
                    throw ActionInputError.duplicateControl
                }
            }
            self.ordered = ordered
            self.byControl = byControl
            self.byAction = Dictionary(grouping: ordered, by: \.action)
            self.deadZone = deadZone
        }
    }

    public enum Edge: Equatable, Sendable {
        case pressed(Action), released(Action)
    }

    public struct Snapshot: Equatable, Sendable {
        /// Nonzero final action values. The strongest absolute contribution wins.
        /// Equal magnitudes use the first mapped control in binding order.
        public let values: [Action: Float]
        /// Transitions between inactive (zero) and active (nonzero), in event order.
        /// A direct sign change stays active. A complete tap produces both edges.
        public let edges: [Edge]
    }

    public static var maximumBindings: Int { 128 }
    public static var maximumEventsPerTick: Int { 256 }

    private var bindings: Bindings
    private var focused: Bool
    private var connected: Set<UInt8> = []
    private var held: [InputControl: Float] = [:]
    private var values: [Action: Float] = [:]

    /// Controllers start disconnected. Focus and connection changes require fresh device input
    /// before a cleared control can become active again.
    public init(bindings: Bindings, focused: Bool = true) {
        self.bindings = bindings
        self.focused = focused
    }

    /// An optional replacement takes effect before this tick's events. It releases all old
    /// contributions in declaration order and starts the new map neutral. Supplying a map is
    /// an explicit reset, even when identical. Focus loss and disconnect use the same release
    /// order, scoped to the affected devices. Earlier accepted edges stay in the tick.
    /// Invalid batches throw before changing bindings, device state or actions.
    public mutating func advance(_ events: [ActionInputEvent], replacingBindings: Bindings? = nil) throws -> Snapshot {
        guard events.count <= Self.maximumEventsPerTick else { throw ActionInputError.tooManyEvents }
        for case let .axis(_, _, value) in events where !value.isFinite {
            throw ActionInputError.nonfiniteAxis
        }

        var edges: [Edge] = []
        if let replacingBindings {
            clear(device: nil, edges: &edges)
            bindings = replacingBindings
        }
        for event in events {
            switch event {
            case let .focus(newFocus):
                focused = newFocus
                if !focused { clear(device: nil, edges: &edges) }
            case let .connected(device):
                connected.insert(device)
            case let .disconnected(device):
                if connected.remove(device) != nil { clear(device: device, edges: &edges) }
            case let .key(code, down):
                if focused { update(.key(code), down ? 1 : 0, edges: &edges) }
            case let .button(device, code, down):
                if focused && connected.contains(device) {
                    update(.controllerButton(device: device, code: code), down ? 1 : 0, edges: &edges)
                }
            case let .axis(device, code, value):
                if focused && connected.contains(device) {
                    let normalized = abs(value) <= bindings.deadZone ? 0 : min(1, max(-1, value))
                    update(.controllerAxis(device: device, code: code), normalized, edges: &edges)
                }
            }
        }
        return Snapshot(values: values, edges: edges)
    }

    private mutating func clear(device: UInt8?, edges: inout [Edge]) {
        guard !held.isEmpty else { return }
        for binding in bindings.ordered where device == nil || binding.control.device == device {
            update(binding.control, 0, edges: &edges)
        }
    }

    private mutating func update(_ control: InputControl, _ raw: Float, edges: inout [Edge]) {
        guard let binding = bindings.byControl[control] else { return }
        let value = binding.inverted ? -raw : raw
        guard value != held[control, default: 0] else { return }
        held[control] = value == 0 ? nil : value
        let action = binding.action
        var strongest: Float = 0
        for source in bindings.byAction[action, default: []] {
            let contribution = held[source.control, default: 0]
            if abs(contribution) > abs(strongest) { strongest = contribution }
        }
        let wasActive = values[action] != nil
        values[action] = strongest == 0 ? nil : strongest
        if !wasActive && strongest != 0 { edges.append(.pressed(action)) }
        if wasActive && strongest == 0 { edges.append(.released(action)) }
    }
}
