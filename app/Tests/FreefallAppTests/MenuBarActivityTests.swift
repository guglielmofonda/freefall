import FreefallClient
import Testing
@testable import FreefallApp

@Test func connectedRestingLabelWithClosedMicShowsIdleTemplate() {
    let activity = MenuBarActivity(label: BuddyState(label: "Listening"), microphoneOpen: false)
    #expect(activity.displayLabel == .idle)
    #expect(!activity.isActive)
    #expect(StatusIcon.image(running: activity.isActive).isTemplate)
}

@Test(arguments: [BuddyState.idle, .listening])
func openMicShowsListeningEvenBeforeBrainUpdatesLabel(label: BuddyState) {
    let activity = MenuBarActivity(label: label, microphoneOpen: true)
    #expect(activity.displayLabel == .listening)
    #expect(activity.isActive)
}

@Test(arguments: [BuddyState.thinking, .working, .waiting])
func tasksKeepTheirStatusWithTheMicClosed(label: BuddyState) {
    let activity = MenuBarActivity(label: label, microphoneOpen: false)
    #expect(activity.displayLabel == label)
    #expect(activity.isActive)
}

@Test func pausedTaskKeepsItsLabelAndReflectsWhetherTheMicIsOpen() {
    let closed = MenuBarActivity(label: .paused, microphoneOpen: false)
    let open = MenuBarActivity(label: .paused, microphoneOpen: true)
    #expect(closed.displayLabel == .paused)
    #expect(!closed.isActive)
    #expect(open.isActive)
}

@MainActor
@Test func readyOnlyWhenConnectedAndNotRecording() {
    let app = onboardingState()
    let buddy = app.overlay.model
    #expect(buddy.labelText.isEmpty)
    app.status = .connecting
    buddy.setLabel("Listening")
    #expect(buddy.labelText.isEmpty)
    app.status = .connected
    buddy.setLabel("Listening")
    #expect(buddy.state == .idle)
    #expect(buddy.labelText == "Ready")
    #expect(!app.menuBarActivity.isActive)

    app.listening = true
    #expect(buddy.state == .listening)
    #expect(buddy.labelText == "Listening")
    buddy.setLabel("Listening")
    #expect(buddy.state == app.menuBarActivity.displayLabel)

    buddy.set(state: .thinking)
    app.listening = false
    #expect(buddy.labelText == "Thinking")
    buddy.setLabel("Working", detail: "Finding a window")
    #expect(buddy.labelText == "Finding a window")
    buddy.setLabel("Listening")
    #expect(buddy.labelText == "Ready")
    app.status = .unreachable("Disconnected")
    #expect(buddy.labelText.isEmpty)
}

@MainActor
@Test func liveAndLateMessagesFollowLocalMicrophone() {
    let app = onboardingState()
    let buddy = app.overlay.model
    app.status = .connected
    app.live = true
    buddy.setLabel("Listening")
    #expect(buddy.labelText == "Listening")
    buddy.set(state: .done)
    buddy.advance(pointer: .zero, now: BuddyModel.now + 5)
    #expect(buddy.labelText == "Listening")
    app.live = false
    buddy.set(state: .listening)
    #expect(buddy.state == .idle)
    #expect(buddy.labelText == "Ready")
    buddy.showError("Failed")
    #expect(buddy.state == .error)
    buddy.advance(pointer: .zero, now: BuddyModel.now + 6)
    #expect(buddy.labelText == "Ready")
    buddy.requestConfirm(id: "test", summary: "Confirm", countdown: 5)
    app.status = .connecting
    #expect(buddy.confirm?.id == "test")
    #expect(buddy.labelText == "Waiting for you")
}
