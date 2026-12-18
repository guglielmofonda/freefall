import ApplicationServices
import Foundation
import FreefallCore
import Testing
@testable import FreefallClient

@Suite struct VerifiedClickTests {
    @Test func recognizesSearchAndSelectableRowsWithoutRelyingOnAppNames() {
        let press = [kAXPressAction as String]
        let list = press + ["AXScrollUpByPage"]
        #expect(VerifiedClick.control(role: "AXStaticText", subrole: "AXSearchField", selected: nil, actions: press) == .search)
        #expect(VerifiedClick.control(role: "AXButton", subrole: "", selected: false, actions: list) == .row)
        #expect(VerifiedClick.control(role: "AXButton", subrole: "", selected: true, actions: list) == .row)
        #expect(VerifiedClick.control(role: "AXStaticText", subrole: "", selected: nil, actions: press) == nil)
        #expect(VerifiedClick.control(role: "AXButton", subrole: "", selected: nil, actions: list) == nil)
        #expect(VerifiedClick.control(role: "AXButton", subrole: "", selected: false, actions: press) == nil)
        #expect(VerifiedClick.control(role: "AXStaticText", subrole: "AXSearchField", selected: nil, actions: []) == nil)
    }

    @Test func aDelayedUpdateIsVerifiedWithoutRepeatingThePress() {
        var presses = 0, waits = 0
        let accepted = VerifiedClick.row.pressOnce(press: { presses += 1; return true },
                                                    check: { waits == 3 }, pause: { waits += 1 })
        #expect(accepted && presses == 1 && waits == 3)
    }

    @Test func aSuccessfulPostAloneDoesNotCountAsSelectionOrFocus() {
        for control in [VerifiedClick.search, .row] {
            var presses = 0
            let accepted = control.pressOnce(press: { presses += 1; return true }, check: { false }, pause: {})
            #expect(!accepted && presses == 1)
            #expect(!control.pressOnce(press: { false }, check: { false }, pause: {}))
        }
    }

    @Test func focusLossPreventsFallbackTypingIntoTheComposer() {
        let recorder = RecordingPoster()
        let executor = Executor(mode: .background, poster: recorder)
        let missing = ProcessIdentity(pid: 2_000_001, startSec: 1, startUsec: 2)
        executor.follow(missing)
        executor.identity = { _ in missing }
        executor.windows = { _ in [.init(x: 0, y: 0, width: 900, height: 900)] }
        executor.searchTarget = AXNode.application(pid: missing.pid)
        let result = executor.execute(.type(text: "query"), mapping: nil)
        #expect(result.error == "search_focus_lost" && recorder.log.isEmpty)
        executor.follow(nil)
        #expect(executor.searchTarget == nil)
    }

    @Test func alreadySelectedRowsAreNotPressedTwice() {
        let actions = ["AXPress", "AXScrollDownByPage"]
        #expect(VerifiedClick.control(role: "AXStaticText", subrole: "", selected: true, actions: actions) == .row)
        var presses = 0
        #expect(VerifiedClick.row.pressOnce(press: { presses += 1; return true }, check: { true }))
        #expect(presses == 0)
    }

    @Test func losingTheForegroundAfterApprovalBlocksInput() {
        let recorder = RecordingPoster()
        let executor = Executor(mode: .background, poster: recorder)
        let id = ProcessIdentity(pid: 2_000_001, startSec: 1, startUsec: 2)
        executor.follow(id, needsForeground: true)
        executor.identity = { _ in id }
        executor.windows = { _ in [.init(x: 0, y: 0, width: 900, height: 900)] }
        executor.foregroundPID = { 2_000_002 }
        #expect(executor.execute(.type(text: "query"), mapping: nil).error == "window_changed")
        #expect(recorder.log.isEmpty)
    }

    @MainActor @Test func decliningOrStoppingNeverReplaysTheClick() {
        let session = ClientSession(config: SessionConfig())
        let cmd = WireCommand(cmdID: "test", line: "click 100 200", frameSeq: 20, mode: "background")
        var error: String?
        session.events.commandDone = { _, out in error = out.error }
        session.inFlight = cmd
        session.pendingForeground = ("ask", cmd)
        #expect(!session.answerForeground(id: "unrelated", approved: true))
        #expect(session.answerForeground(id: "ask", approved: false))
        #expect(error == "foreground_declined")
        #expect(session.inFlight == nil && session.executor.postedCount == 0)
        session.pendingForeground = ("late", cmd)
        session.inFlight = cmd
        session.halt(nack: nil)
        #expect(!session.answerForeground(id: "late", approved: true))
        #expect(session.following == nil && session.executor.postedCount == 0)
    }

    @Test func onlyBackgroundAppOpensReuseWindows() {
        let id = ProcessIdentity(pid: 111, startSec: 42, startUsec: 5)
        let app = OpenTarget.app(path: "/Applications/Example.app")
        var queries = 0
        func find(_ url: URL) -> ProcessIdentity? {
            queries += 1
            return url.lastPathComponent == "Example.app" ? id : nil
        }
        #expect(Executor.reusableApp(app, activate: false, lookup: find) == id)
        #expect(Executor.reusableApp(app, activate: true, lookup: find) == nil)
        #expect(Executor.reusableApp(.folder(path: "/tmp"), activate: false, lookup: find) == nil)
        let link = OpenTarget.link(url: URL(string: "https://example.com")!, browser: nil)
        #expect(Executor.reusableApp(link, activate: false, lookup: find) == nil)
        #expect(queries == 1)
        #expect(Executor.reusableApp(app, activate: false, lookup: { _ in nil }) == nil)
    }
}
