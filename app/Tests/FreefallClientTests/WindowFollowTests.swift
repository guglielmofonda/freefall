import CoreGraphics
import Foundation
import FreefallCore
import Testing
@testable import FreefallClient

@Suite struct WindowFollowTests {
    let first = ProcessIdentity(pid: 2000001, startSec: 10, startUsec: 2)
    let second = ProcessIdentity(pid: 2000002, startSec: 11, startUsec: 3)
    let left = DisplayGeometry(id: 1, x: -900, y: 0, widthPt: 900, heightPt: 600, scale: 2)
    let main = DisplayGeometry(id: 2, x: 0, y: 0, widthPt: 1200, heightPt: 800, scale: 1)

    @Test func preferFrontWindowAndLargestIntersectionAcrossDisplays() {
        let span = CGRect(x: -660, y: 50, width: 900, height: 300)
        let other = CGRect(x: 100, y: 100, width: 600, height: 500)
        let off = CGRect(x: 9000, y: 0, width: 400, height: 400)
        let tiny = CGRect(x: 0, y: 0, width: 10, height: 10)
        #expect(AppWindowFollow.display(windows: [tiny, off, span, other], displays: [main, left])?.id == 1)
        #expect(AppWindowFollow.display(windows: [other, span], displays: [left, main])?.id == 2)
        #expect(AppWindowFollow.display(windows: [off, tiny], displays: [main, left]) == nil)
    }

    @Test func neverChangeScopeForPrivateOrSimulatedSessions() {
        var config = SessionConfig()
        for mode in InputMode.allCases {
            config.mode = mode
            #expect(AppWindowFollow.enabled(config) == (mode == .drive || mode == .background))
        }
        config.mode = .background
        config.targetApp = "Pinned"
        #expect(!AppWindowFollow.enabled(config))
        config.targetApp = nil
        config.captureMode = .app
        #expect(!AppWindowFollow.enabled(config))
        config.captureMode = .screen
        config.captureEnabled = false
        #expect(!AppWindowFollow.enabled(config))
    }

    @Test func isolatedClicksAndKeysFollowEachOpenEvenWhenCovered() {
        let recorder = RecordingPoster()
        let e = Executor(mode: .background, poster: recorder)
        e.identity = { $0 == first.pid ? first : second }
        e.foregroundPID = { 999 }
        e.windows = { _ in [CGRect(x: 0, y: 0, width: 400, height: 300)] }
        e.preferAX = false
        for id in [first, second] {
            e.follow(id)
            let map = Displays.mapping(for: main)
            #expect(e.targetPID(at: CGPoint(x: 50, y: 50)) == id.pid)
            #expect(e.execute(.click(x: 50, y: 50, button: .left, count: 1), mapping: map).ok)
            #expect(e.execute(.type(text: "draft"), mapping: map).ok)
            #expect(!recorder.log.isEmpty)
            #expect(recorder.log.allSatisfy { $0.1 == .process(id.pid) })
            recorder.clear()
            #expect(e.execute(.click(x: 800, y: 50, button: .left, count: 1), mapping: map).error == "window_changed")
            #expect(recorder.log.isEmpty)
        }
        e.follow(nil)
        #expect(e.lastPID == nil)
    }

    @Test func noInputAfterProcessReuseWindowLossOrDriveFocusLoss() {
        let recorder = RecordingPoster()
        for mode in [InputMode.background, .drive] {
            let e = Executor(mode: mode, poster: recorder)
            e.follow(first)
            e.windows = { _ in [CGRect(x: 0, y: 0, width: 400, height: 300)] }
            e.identity = { ProcessIdentity(pid: $0, startSec: 12, startUsec: 0) }
            #expect(e.targetPID(at: nil) == nil)
            #expect(e.execute(.type(text: "draft"), mapping: nil).error == "window_changed")
            e.identity = { _ in first }
            e.foregroundPID = { second.pid }
            if mode == .drive {
                #expect(e.execute(.press(keys: ["return"]), mapping: nil).error == "window_changed")
            }
            e.foregroundPID = { first.pid }
            e.windows = { _ in [] }
            #expect(e.execute(.type(text: "draft"), mapping: nil).error == "window_changed")
            #expect(recorder.log.isEmpty)
        }
    }

    @MainActor @Test func staleFramesCannotTypeAndStoppingRestoresTheDesktop() {
        let s = ClientSession(config: SessionConfig())
        let view = AppWindowFollow(first)
        s.following = view
        view.firstFrame = 20
        s.executor.follow(first)
        var error: String?
        s.events.commandDone = { _, out in error = out.error }
        s.queue = [WireCommand(cmdID: "old", line: "type \"draft\"", frameSeq: 19, mode: "background")]
        s.pump()
        #expect(error == "stale_target")
        #expect(s.executor.postedCount == 0)
        s.halt(nack: nil)
        #expect(s.following == nil)
        #expect(s.executor.followed == nil)
        #expect(s.executor.lastPID == nil)
        #expect(s.latest == nil)
    }

    @Test func anotherSpaceNeedsOneWindowOrAnUnambiguousFocusedMatch() {
        let a = IndependentWindow(id: 1, frame: CGRect(x: 0, y: 30, width: 590, height: 600))
        let b = IndependentWindow(id: 2, frame: CGRect(x: 600, y: 30, width: 600, height: 600))
        let same = IndependentWindow(id: 3, frame: b.frame)
        #expect(IndependentWindow.preferred([a, b], focus: nil) == nil)
        #expect(IndependentWindow.preferred([a, b], focus: b.frame) == b)
        #expect(IndependentWindow.preferred([a, b], focus: a.frame.offsetBy(dx: 1, dy: -1)) == a)
        #expect(IndependentWindow.preferred([a, b, same], focus: b.frame) == nil)
        #expect(IndependentWindow.preferred([a], focus: nil) == a)
        #expect(IndependentWindow.preferred([], focus: nil) == nil)
    }
}
