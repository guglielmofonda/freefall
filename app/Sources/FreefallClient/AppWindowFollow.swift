import AppKit
import FreefallCore

/// A task can switch apps without changing the persistent capture settings.
/// The first frame from each new stream is a boundary for pending input.
final class AppWindowFollow {
    let process: ProcessIdentity
    var source: ScreenCapturer?
    var firstFrame: UInt32?
    var timeout: DispatchWorkItem?
    var requestedActivation = false
    var requiresForeground = false
    var checkedOtherSpaces = false
    var retries = 0

    init(_ process: ProcessIdentity) { self.process = process }

    func stop() {
        timeout?.cancel()
        source?.stop()
        source = nil
    }

    static func enabled(_ config: SessionConfig) -> Bool {
        config.captureEnabled && config.captureMode == .screen && config.targetApp == nil &&
            config.capture.targetApp == nil && (config.mode == .background || config.mode == .drive)
    }

    static func windows(_ pid: pid_t) -> [CGRect] {
        ScreenCapturer.windowBounds(pid: pid).compactMap {
            guard $0.w >= 8, $0.h >= 8 else { return nil }
            return CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h)
        }
    }

    /// Quartz returns windows front to back. Prefer the display showing
    /// most of the front window, even if the pointer is on another display.
    static func display(windows: [CGRect], displays: [DisplayGeometry]) -> DisplayGeometry? {
        for window in windows where window.width >= 32 && window.height >= 32 {
            var best: DisplayGeometry?
            var area: CGFloat = 0
            for d in displays {
                let part = CGRect(x: d.x, y: d.y, width: d.widthPt, height: d.heightPt).intersection(window)
                if !part.isNull, part.width * part.height > area {
                    best = d
                    area = part.width * part.height
                }
            }
            if let best { return best }
        }
        return nil
    }
}

extension ClientSession {
    /// Capture callbacks are serialized on main. Independent SCStreams each
    /// start at sequence 1, but the brain must see a single increasing series.
    func publishCapture(_ frame: CapturedFrame) {
        var next = frame
        captureSerial &+= 1
        next.seq = captureSerial
        sendFrame(next)
    }

    func endFollow() {
        guard let view = following else { return }
        view.stop()
        following = nil
        desktopAfter = captureSerial &+ 1
        lastFocus = nil
        lastFocusAfter = nil
        frames.removeAll()
        latest = nil
    }

    /// Only ask after a directly targeted row or Search control refused
    /// verification. No ordinary mouse event, key or failed send is replayed.
    func offerForeground(for command: Command, cmd: WireCommand, result: ExecOutcome) -> Bool {
        guard case .click(_, _, .left, 1) = command, config.mode == .background,
              !result.ok, result.via == "ax-press",
              result.error == "row_not_selected" || result.error == "search_focus_lost",
              let view = following, !view.requiresForeground, view.firstFrame != nil,
              let model = overlay?.model, model.confirm == nil, pendingForeground == nil,
              stopShortcutAvailable, ProcessIdentity.of(view.process.pid) == view.process,
              let app = NSRunningApplication(processIdentifier: view.process.pid), !app.isActive else { return false }
        let key = UUID().uuidString
        pendingForeground = (key, cmd)
        let name = String((app.localizedName ?? "app").prefix(32))
        model.requestConfirm(id: key, summary: "Bring \(name) forward to continue?", countdown: min(10, confirmCountdown))
        // Hover can pause the pill. Stay within the wire command's timeout.
        DispatchQueue.main.asyncAfter(deadline: .now() + 16) { [weak self] in
            guard let self, self.pendingForeground?.id == key, self.overlay?.model.confirm?.id == key else { return }
            self.overlay?.model.answerConfirm(false)
        }
        return true
    }

    func answerForeground(id: String, approved: Bool) -> Bool {
        guard let pending = pendingForeground, pending.id == id else { return false }
        pendingForeground = nil
        guard !stopped, inFlight?.cmd_id == pending.cmd.cmd_id else { return true }
        guard approved, let view = following, view.firstFrame != nil,
              ProcessIdentity.of(view.process.pid) == view.process,
              let app = NSRunningApplication(processIdentifier: view.process.pid), let url = app.bundleURL else {
            finish(pending.cmd, ExecOutcome(ok: false, error: "foreground_declined", via: "none"))
            return true
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in }
        // Capture again after activation. The planner, never this callback,
        // decides what is still needed from the fresh image.
        var refresh = ExecOutcome(ok: false, error: "foreground_ready", via: "workspace")
        refresh.openedProcess = view.process
        followOpen(pending.cmd, refresh, requiresForeground: true)
        return true
    }

    func followOpen(_ cmd: WireCommand, _ result: ExecOutcome, requiresForeground: Bool = false) {
        endFollow()
        guard let id = result.openedProcess, id.pid != executor.ownPID else {
            work.sync { executor.follow(nil) }
            desktopAfter = captureSerial &+ 1
            finish(cmd, ExecOutcome(ok: false, error: "open_window_unavailable", via: "workspace"))
            return
        }
        let view = AppWindowFollow(id)
        view.requiresForeground = requiresForeground
        following = view
        lastFocus = nil
        lastFocusAfter = nil
        let timeout = DispatchWorkItem { [weak self, weak view] in
            guard let self, let view, self.following === view, view.firstFrame == nil else { return }
            self.windowUnavailable(view, cmd)
        }
        view.timeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: timeout)
        findWindow(view, cmd, result)
    }

    func windowUnavailable(_ view: AppWindowFollow, _ cmd: WireCommand) {
        guard following === view else { return }
        view.stop()
        // Leave the failed view in place until the task ends. No fallthrough
        // to the desktop or to the previously opened process.
        if view.firstFrame == nil {
            finish(cmd, ExecOutcome(ok: false, error: "open_window_unavailable", via: "workspace"))
        }
        view.firstFrame = nil
    }

    func findWindow(_ view: AppWindowFollow, _ cmd: WireCommand, _ result: ExecOutcome) {
        guard following === view, view.timeout?.isCancelled == false else { return }
        let id = view.process
        guard ProcessIdentity.of(id.pid) == id, let app = NSRunningApplication(processIdentifier: id.pid) else {
            windowUnavailable(view, cmd)
            return
        }
        let needsFocus = (config.mode == .drive || view.requiresForeground) && Apps.frontmost?.processIdentifier != id.pid
        if needsFocus && !view.requiresForeground && !view.requestedActivation {
            view.requestedActivation = true
            app.activate(options: [])
        }
        guard !needsFocus, let display = AppWindowFollow.display(windows: AppWindowFollow.windows(id.pid),
                                                                displays: Displays.all()) else {
            view.retries += 1
            if view.retries >= 4, !view.checkedOtherSpaces, !view.requiresForeground {
                view.checkedOtherSpaces = true
                work.async { [weak self, weak view] in
                    guard let self, let view, ProcessIdentity.of(id.pid) == id else { return }
                    let window = self.config.mode == .background ? IndependentWindow.resolve(id.pid) : nil
                    DispatchQueue.main.async {
                        guard self.following === view, view.timeout?.isCancelled == false else { return }
                        if let window, let display = AppWindowFollow.display(windows: [window.frame], displays: Displays.all()) {
                            self.events.log("Window follow: matched a window on another desktop")
                            self.startFollowing(view, cmd, result, display: display, window: window)
                        } else {
                            self.events.log("Window follow: no unique window available yet")
                            self.findWindow(view, cmd, result)
                        }
                    }
                }
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self, weak view] in
                if let view { self?.findWindow(view, cmd, result) }
            }
            return
        }
        startFollowing(view, cmd, result, display: display)
    }

    private func startFollowing(_ view: AppWindowFollow, _ cmd: WireCommand, _ result: ExecOutcome,
                                display: DisplayGeometry, window: IndependentWindow? = nil) {
        let id = view.process
        var options = config.capture
        options.independentWindow = window
        options.mode = .app
        options.targetApp = String(id.pid)
        options.displayID = display.id
        options.fixedDisplay = true
        options.cropToTarget = true
        options.targetWait = 2
        let source = ScreenCapturer(options: options, clock: clock) { [weak self, weak view] frame in
            DispatchQueue.main.async {
                guard let self, let view, self.following === view, view.source?.bound == id else { return }
                if view.firstFrame == nil {
                    guard ProcessIdentity.of(id.pid) == id,
                          (self.config.mode != .drive && !view.requiresForeground) || Apps.frontmost?.processIdentifier == id.pid else {
                        self.windowUnavailable(view, cmd)
                        return
                    }
                    view.timeout?.cancel()
                    self.events.log(window == nil ? "Window follow: app frame ready" : "Window follow: independent frame ready")
                    self.work.sync {
                        self.executor.follow(id, on: display, window: window, needsForeground: view.requiresForeground)
                    }
                    self.publishCapture(frame)
                    view.firstFrame = self.captureSerial
                    var ready = result
                    ready.observed["window_frame"] = String(self.captureSerial)
                    self.finish(cmd, ready)
                } else {
                    self.publishCapture(frame)
                }
            }
        }
        view.source = source
        let failed = { [weak self, weak view] in
            DispatchQueue.main.async {
                if let self, let view, self.following === view, view.source != nil {
                    self.events.log("Window follow: stream unavailable")
                    self.windowUnavailable(view, cmd)
                }
            }
        }
        source.onError = { _ in failed() }
        Task {
            do { try await source.start() } catch { failed() }
        }
    }
}
