import XCTest
@testable import PinnedSceneGame

final class PanelChallengeStateTests: XCTestCase {
    func testInitialStatePromptsMovementAndDoesNotOfferInteraction() {
        let state = PanelChallengeState()
        let content = state.overlayContent

        XCTAssertEqual(state, PanelChallengeState(offset: 0, completed: false))
        XCTAssertFalse(state.canInteract)
        XCTAssertEqual(content.status, "In progress")
        XCTAssertTrue(content.detail.contains("Move left or right"))
        XCTAssertTrue(content.accessibilityLabel.contains("Status: In progress"))
    }

    func testActionOutsideRangeDoesNotCompleteObjective() {
        let state = PanelChallengeState().advancing(elapsedSeconds: 0, horizontal: 0, action: true)

        XCTAssertEqual(state, PanelChallengeState())
        XCTAssertFalse(state.canInteract)
    }

    func testApproachingMarkerOffersTextualInteractionPrompt() {
        var state = PanelChallengeState()
        for _ in 0..<40 {
            state = state.advancing(elapsedSeconds: 1.0 / 60, horizontal: 1)
        }

        XCTAssertEqual(state.offset, PanelChallengeState.markerOffset, accuracy: 1e-5)
        XCTAssertTrue(state.canInteract)
        XCTAssertEqual(state.overlayContent.status, "Ready to interact")
        XCTAssertEqual(state.overlayContent.detail, "Marker nearby. Press E to interact.")
    }

    func testInteractionCompletesAndShowsNonColorFeedback() {
        let nearby = PanelChallengeState(offset: PanelChallengeState.markerOffset)
        let completed = nearby.advancing(elapsedSeconds: 0, horizontal: 0, action: true)

        XCTAssertTrue(completed.completed)
        XCTAssertFalse(completed.canInteract)
        XCTAssertEqual(completed.overlayContent.status, "✓ Complete")
        XCTAssertEqual(completed.overlayContent.detail, "Objective complete. Press R to reset.")
        XCTAssertTrue(completed.overlayContent.accessibilityLabel.contains("Objective complete"))
    }

    func testCompletedStateStaysCompleteUntilReset() {
        let completed = PanelChallengeState(offset: PanelChallengeState.markerOffset, completed: true)
            .advancing(elapsedSeconds: 0.1, horizontal: -1, action: true)

        XCTAssertEqual(completed, PanelChallengeState(offset: PanelChallengeState.markerOffset, completed: true))
    }

    func testResetReturnsCompletedObjectiveToInitialState() {
        let completed = PanelChallengeState(offset: PanelChallengeState.markerOffset, completed: true)
        let reset = completed.advancing(elapsedSeconds: 0.1, horizontal: 1, action: true, reset: true)

        XCTAssertEqual(reset, PanelChallengeState())
        XCTAssertEqual(reset.overlayContent.status, "In progress")
        XCTAssertTrue(reset.overlayContent.detail.contains("Move left or right"))
    }

    func testControlHintsMatchThePinnedHostsBindings() {
        let controls = PanelChallengeState().overlayContent.controls

        XCTAssertEqual(controls, ["A / ←  Move left", "D / →  Move right", "E  Interact", "R  Reset"])
        XCTAssertTrue(PanelChallengeState().overlayContent.accessibilityLabel.contains(controls.joined(separator: ". ")))
    }
}
