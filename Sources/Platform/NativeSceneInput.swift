import AegisCore
import AppKit
import GameController
import MetalKit

/// Stable, game-neutral element codes for the extended Game Controller profile.
public enum NativeControllerButton: UInt16, Sendable {
    case south = 0, east, west, north, leftShoulder, rightShoulder, leftTrigger, rightTrigger
    case menu, options, dpadUp, dpadDown, dpadLeft, dpadRight, leftThumbstick, rightThumbstick
}
public enum NativeControllerAxis: UInt16, Sendable {
    case leftX = 0, leftY, rightX, rightY, leftTrigger, rightTrigger
}

/// Main-thread input queue for a generic scene host. The consumer drains once per simulation
/// tick and passes the batch to ActionInput. Overflow discards the incomplete batch and emits
/// a focus reset plus current device connections on the next drain. Fresh input is then required.
@MainActor
public final class NativeSceneInput {
    public static let maximumControllers = 4
    public static let maximumPendingEvents = 256
    public private(set) var overflowCount: UInt64 = 0
    public let feedback = NativeControllerFeedback()
    private var events: [ActionInputEvent] = []
    private var overflowed = false
    private var focused = false
    private var connections = Set<UInt8>()
    private var controllers: [UInt8: ControllerSubscription] = [:]
    private var generations: [UInt8: UInt64] = [:]
    private var observers: [NSObjectProtocol] = []
    private var isRunning = false
    private var sessionGeneration: UInt64 = 0

    public init() {}

    /// Always returns a batch within ActionInput's per-tick limit. On overflow it returns a
    /// reset and current focus/connections instead of a partial, potentially stuck input stream.
    public func drain() -> [ActionInputEvent] {
        if overflowed {
            overflowed = false
            events.removeAll(keepingCapacity: true)
            var reset: [ActionInputEvent] = [.focus(false)]
            for slot in UInt8(0)..<UInt8(Self.maximumControllers) { reset.append(.disconnected(slot)) }
            for slot in connections.sorted() { reset.append(.connected(slot)) }
            if focused { reset.append(.focus(true)) }
            return reset
        }
        let result = events
        events.removeAll(keepingCapacity: true)
        return result
    }

    /// Apply queued events and an optional binding replacement at one simulation tick.
    /// Construct bindings before calling this method so an invalid mapping cannot discard input.
    public func advance<Action>(_ input: inout ActionInput<Action>,
                                replacingBindings: ActionInput<Action>.Bindings? = nil) throws
        -> ActionInput<Action>.Snapshot where Action: Hashable & Sendable {
        try input.advance(drain(), replacingBindings: replacingBindings)
    }

    func enqueue(_ event: ActionInputEvent) {
        switch event {
        case let .axis(device, code, value):
            guard value.isFinite else { return }
            // Only adjacent identical samples are redundant. Keep every threshold crossing.
            if case let .axis(previousDevice, previousCode, previousValue)? = events.last,
               device == previousDevice, code == previousCode, value == previousValue { return }
        case let .focus(value):
            focused = value
            feedback.setFocused(value)
        case let .connected(slot): connections.insert(slot)
        case let .disconnected(slot): connections.remove(slot)
        default: break
        }
        guard !overflowed else { return }
        guard events.count < Self.maximumPendingEvents else {
            overflowed = true
            overflowCount &+= 1
            feedback.invalidatePrepared()
            events.removeAll(keepingCapacity: true)
            return
        }
        events.append(event)
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        sessionGeneration &+= 1
        let generation = sessionGeneration
        enqueue(.focus(false))
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] note in
            let controller = MainQueueController(note.object as? GCController)
            MainActor.assumeIsolated {
                if let self, self.sessionGeneration == generation, let controller = controller.value {
                    self.connect(controller)
                }
            }
        })
        observers.append(center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] note in
            let controller = MainQueueController(note.object as? GCController)
            MainActor.assumeIsolated {
                if let self, self.sessionGeneration == generation, let controller = controller.value {
                    self.disconnect(controller)
                }
            }
        })
        for controller in GCController.controllers() { connect(controller) }
    }

    func stop() {
        // Discard unconsumed presses before handing the queue back to a reusable consumer.
        // Retain only the release/reset transitions for the retiring session.
        events.removeAll(keepingCapacity: true)
        overflowed = false
        isRunning = false
        feedback.stop()
        sessionGeneration &+= 1
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        for slot in controllers.keys.sorted() {
            generations[slot, default: 0] &+= 1
            controllers.removeValue(forKey: slot)?.restore()
        }
        // The consumer may not have received a pending disconnect yet,
        // including one discarded above after overflow. Reset every supported
        // slot, not just those presently connected to this native session.
        for slot in UInt8(0)..<UInt8(Self.maximumControllers) { enqueue(.disconnected(slot)) }
        enqueue(.focus(false))
    }

    private func connect(_ controller: GCController) {
        guard isRunning, let pad = controller.extendedGamepad,
              !controllers.values.contains(where: { $0.controller === controller }),
              let slot = (UInt8(0)..<UInt8(Self.maximumControllers)).first(where: { controllers[$0] == nil })
        else { return }
        let generation = generations[slot, default: 0] &+ 1
        generations[slot] = generation
        let subscription = ControllerSubscription(controller: controller, gamepad: pad, slot: slot,
                                                    generation: generation, input: self)
        controllers[slot] = subscription
        feedback.connect(controller, slot: slot, generation: generation)
        enqueue(.connected(slot))
    }

    private func disconnect(_ controller: GCController) {
        guard let slot = controllers.first(where: { $0.value.controller === controller })?.key else { return }
        generations[slot, default: 0] &+= 1
        controllers.removeValue(forKey: slot)?.restore()
        feedback.disconnect(slot)
        enqueue(.disconnected(slot))
        // The callback is queued on main. Do not reattach the just-disconnected controller
        // even if the framework's current-controller list has not yet been updated.
        for candidate in GCController.controllers() where candidate !== controller { connect(candidate) }
    }

    fileprivate func deliver(_ event: ActionInputEvent, slot: UInt8, generation: UInt64) {
        guard generations[slot] == generation, controllers[slot] != nil else { return }
        enqueue(event)
    }
}

// The enclosing NotificationCenter observer uses OperationQueue.main and the wrapper is
// consumed synchronously inside MainActor.assumeIsolated on that same queue.
private struct MainQueueController: @unchecked Sendable {
    let value: GCController?
    init(_ value: GCController?) { self.value = value }
}

@MainActor
final class NativeSceneInputView: MTKView {
    weak var input: NativeSceneInput?
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) {
        guard let input else { super.keyDown(with: event); return }
        if !event.isARepeat { input.enqueue(.key(event.keyCode, down: true)) }
    }
    override func keyUp(with event: NSEvent) {
        guard let input else { super.keyUp(with: event); return }
        input.enqueue(.key(event.keyCode, down: false))
    }
    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        if result { input?.enqueue(.focus(false)) }
        return result
    }
    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        if result, window?.isKeyWindow == true { input?.enqueue(.focus(true)) }
        return result
    }
}

/// Owns GameController handlers only during a native host session. Previous handlers and their
/// queue are restored on shutdown. Each callback carries the event's value rather than polling.
@MainActor
private final class ControllerSubscription {
    let controller: GCController
    private let oldQueue: DispatchQueue
    private var buttonHandlers: [(GCControllerButtonInput, GCControllerButtonValueChangedHandler?)] = []
    private var axisHandlers: [(GCControllerAxisInput, GCControllerAxisValueChangedHandler?)] = []

    init(controller: GCController, gamepad: GCExtendedGamepad, slot: UInt8,
         generation: UInt64, input: NativeSceneInput) {
        self.controller = controller
        oldQueue = controller.handlerQueue
        controller.handlerQueue = .main
        func button(_ element: GCControllerButtonInput?, _ code: NativeControllerButton,
                    axis: NativeControllerAxis? = nil) {
            guard let element else { return }
            buttonHandlers.append((element, element.valueChangedHandler))
            element.valueChangedHandler = { [weak input] _, value, pressed in
                MainActor.assumeIsolated {
                    input?.deliver(.button(device: slot, code: code.rawValue, down: pressed),
                                   slot: slot, generation: generation)
                    if let axis {
                        input?.deliver(.axis(device: slot, code: axis.rawValue, value: value),
                                       slot: slot, generation: generation)
                    }
                }
            }
        }
        func axis(_ element: GCControllerAxisInput, _ code: NativeControllerAxis) {
            axisHandlers.append((element, element.valueChangedHandler))
            element.valueChangedHandler = { [weak input] _, value in
                MainActor.assumeIsolated {
                    input?.deliver(.axis(device: slot, code: code.rawValue, value: value),
                                   slot: slot, generation: generation)
                }
            }
        }
        button(gamepad.buttonA, .south); button(gamepad.buttonB, .east)
        button(gamepad.buttonX, .west); button(gamepad.buttonY, .north)
        button(gamepad.leftShoulder, .leftShoulder); button(gamepad.rightShoulder, .rightShoulder)
        button(gamepad.leftTrigger, .leftTrigger, axis: .leftTrigger)
        button(gamepad.rightTrigger, .rightTrigger, axis: .rightTrigger)
        button(gamepad.buttonMenu, .menu); button(gamepad.buttonOptions, .options)
        button(gamepad.dpad.up, .dpadUp); button(gamepad.dpad.down, .dpadDown)
        button(gamepad.dpad.left, .dpadLeft); button(gamepad.dpad.right, .dpadRight)
        button(gamepad.leftThumbstickButton, .leftThumbstick); button(gamepad.rightThumbstickButton, .rightThumbstick)
        axis(gamepad.leftThumbstick.xAxis, .leftX); axis(gamepad.leftThumbstick.yAxis, .leftY)
        axis(gamepad.rightThumbstick.xAxis, .rightX); axis(gamepad.rightThumbstick.yAxis, .rightY)
    }

    func restore() {
        for (element, handler) in buttonHandlers { element.valueChangedHandler = handler }
        for (element, handler) in axisHandlers { element.valueChangedHandler = handler }
        controller.handlerQueue = oldQueue
        buttonHandlers.removeAll()
        axisHandlers.removeAll()
    }
}
