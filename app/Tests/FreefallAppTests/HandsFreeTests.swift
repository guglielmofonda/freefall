import AppKit
import FreefallClient
import FreefallCore
import Testing
@testable import FreefallApp

@Suite @MainActor struct HandsFreeTests {
    private let quiet = Data(count: 1920)
    private let sound = PCMChunker.littleEndian(Array(repeating: 1500, count: 960))

    private func segments(_ frames: [Data]) -> [Data] {
        var gate = SpeechSegmenter()
        return frames.compactMap { gate.push($0) }
    }

    @Test func silenceAndClicksDoNotMakeCommands() {
        #expect(segments(Array(repeating: quiet, count: 200)).isEmpty)
        #expect(segments([sound, sound] + Array(repeating: quiet, count: 30)).isEmpty)
        #expect(segments(Array(repeating: Data(count: 160), count: 200)).isEmpty)
    }

    @Test func boundedPrerollAndPause() {
        let start = Array(repeating: quiet, count: 40) + Array(repeating: sound, count: 8)
        let shortPause = Array(repeating: quiet, count: 19)
        let end = Array(repeating: sound, count: 4) + shortPause + [quiet]
        #expect(segments(start + shortPause).isEmpty)
        let clips = segments(start + shortPause + end)
        #expect(clips.map(\.count) == [(6 + 8 + 19 + 4 + 20) * 1920])
    }

    @Test func longRecordingIsDiscardedUntilSilence() {
        let long = Array(repeating: sound, count: 805)
        let pause = Array(repeating: quiet, count: 20)
        let short = Array(repeating: sound, count: 8) + pause
        #expect(segments(long + pause).isEmpty)
        #expect(segments(long + pause + short) == [short.reduce(Data(), +)])
    }

    private func simulatedListener() -> AppState {
        let app = onboardingState()
        app.voiceLocal = true
        app.brainReportsVoiceLocal = true
        app.status = .connected
        let session = ClientSession(config: SessionConfig())
        app.session = session
        app.wire(session)
        app.handsFree = HandsFreeListener()
        app.handsFreeActive = true
        return app
    }

    @Test func startsOffAndRequiresLocalSpeechAndPermissionToSend() {
        let app = onboardingState()
        #expect(app.handsFree == nil && !app.microphoneOpen)
        app.voiceLocal = true
        app.status = .connected
        app.session = ClientSession(config: SessionConfig())
        app.brainReportsVoiceLocal = false
        app.setHandsFree(true)
        #expect(!app.canUseHandsFree && app.handsFree == nil)
        app.brainReportsVoiceLocal = true
        #expect(app.canUseHandsFree)
        app.consent = Disclosure.Consent(accepted: [])
        #expect(!app.canUseHandsFree)
    }

    @Test func voiceStopIsLocalAndDraftIsPreserved() {
        let app = simulatedListener()
        app.draft = "unfinished"
        var sent: [String] = []
        #expect(app.menuBarActivity.displayLabel == .listening)
        #expect(app.overlay.model.labelText == "Listening")
        for text in ["  ", " Open Granola. ", "Stop listening!", "Late command"] {
            app.handleHandsFree(text, wasReady: true) { sent.append($0) }
        }
        #expect(sent == ["Open Granola."])
        #expect(app.draft == "unfinished")
        #expect(app.handsFree == nil && !app.microphoneOpen)
        #expect(app.overlay.model.labelText == "Ready")
        #expect(!HandsFreeListener.isStop("Type stop listening."))
    }

    @Test func cannotQueueOrAnswerAConfirmation() {
        let app = simulatedListener()
        var sent: [String] = []
        func tryCommand(_ ready: Bool = true) {
            app.handleHandsFree("Yes", wasReady: ready) { sent.append($0) }
        }
        tryCommand(false)
        app.label = .working
        tryCommand()
        app.label = .idle
        app.overlay.model.requestConfirm(id: "yes", summary: "Confirm", countdown: 10)
        tryCommand()
        app.handleHandsFree("Turn off hands-free.", wasReady: false) { sent.append($0) }
        #expect(sent.isEmpty && app.handsFree == nil)
        #expect(app.overlay.model.confirm?.id == "yes")
    }

    @Test func disconnectAndUserStopCancelPendingWork() {
        for disconnect in [true, false] {
            let app = simulatedListener()
            let pending = Task<Void, Never> {}
            app.handsFree?.pending = pending
            if disconnect { app.status = .unreachable("Offline") } else { app.session?.userStop() }
            #expect(pending.isCancelled)
            #expect(app.handsFree == nil && !app.microphoneOpen)
        }
    }

    @Test func sleepStopsListening() {
        var stopped = false
        let listener = HandsFreeListener()
        listener.observeSleep { stopped = true }
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        listener.cancel()
        #expect(stopped)
    }
}
