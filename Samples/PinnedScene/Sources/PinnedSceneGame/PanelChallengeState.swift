/// The pinned sample's complete objective state. It is game-owned and does not depend on
/// renderer colors or AEGIS gameplay APIs.
public struct PanelChallengeState: Codable, Equatable, Sendable {
    public static let markerOffset: Float = 2
    public static let movementRange: ClosedRange<Float> = -3...3
    private static let interactionRadius: Float = 0.2

    public var offset: Float
    public var completed: Bool

    public init(offset: Float = 0, completed: Bool = false) {
        self.offset = offset
        self.completed = completed
    }

    public static func canActivate(at offset: Float) -> Bool {
        offset.isFinite && abs(offset - markerOffset) <= interactionRadius
    }

    public var canInteract: Bool {
        !completed && Self.canActivate(at: offset)
    }

    /// Applies the same bounded horizontal movement, interaction and reset used by native play.
    public func advancing(elapsedSeconds: Double, horizontal: Float,
                          action: Bool = false, reset: Bool = false) -> Self {
        if reset { return Self() }
        guard !completed else { return self }

        let elapsed = elapsedSeconds.isFinite ? min(0.1, max(0, elapsedSeconds)) : 0
        let direction = horizontal.isFinite ? min(1, max(-1, horizontal)) : 0
        let moved = offset + direction * Float(elapsed) * 3
        let nextOffset = min(Self.movementRange.upperBound, max(Self.movementRange.lowerBound, moved))
        return Self(offset: nextOffset, completed: action && Self.canActivate(at: nextOffset))
    }

    public var overlayContent: PanelChallengeOverlayContent {
        PanelChallengeOverlayContent(state: self)
    }
}

/// Plain-language content shared by the visible panel and its native accessibility label.
public struct PanelChallengeOverlayContent: Codable, Equatable, Sendable {
    public let headline: String
    public let status: String
    public let detail: String
    public let controls: [String]
    public let accessibilityLabel: String

    public init(state: PanelChallengeState) {
        headline = "Objective"
        if state.completed {
            status = "✓ Complete"
            detail = "Objective complete. Press R to reset."
        } else if state.canInteract {
            status = "Ready to interact"
            detail = "Marker nearby. Press E to interact."
        } else {
            status = "In progress"
            detail = "Move left or right to reach the marker. Press E when nearby."
        }
        controls = [
            "A / ←  Move left",
            "D / →  Move right",
            "E  Interact",
            "R  Reset"
        ]
        accessibilityLabel = "\(headline). Status: \(status). \(detail) Controls: \(controls.joined(separator: ". "))."
    }
}
