import AppKit
import FreefallCore

/// A window outside the current Space cannot be captured through a display.
/// Keep its window number and exact Quartz geometry together for the entire
/// observation. Never reuse this binding after a move, resize or relaunch.
struct IndependentWindow: Equatable, Sendable {
    let id: CGWindowID
    let frame: CGRect

    static func candidates(pid: pid_t) -> [IndependentWindow] {
        let rows = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return rows.compactMap { row in
            guard (row[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (row[kCGWindowLayer as String] as? Int) == 0,
                  let id = row[kCGWindowNumber as String] as? CGWindowID,
                  let b = row[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = b["X"], let y = b["Y"], let w = b["Width"], let h = b["Height"],
                  w >= 100, h >= 80 else { return nil }
            return IndependentWindow(id: id, frame: CGRect(x: x, y: y, width: w, height: h))
        }
    }

    /// Accessibility and Quartz sometimes round a window edge differently.
    func matches(_ rect: CGRect) -> Bool {
        abs(frame.minX - rect.minX) <= 2 && abs(frame.minY - rect.minY) <= 2 &&
            abs(frame.width - rect.width) <= 2 && abs(frame.height - rect.height) <= 2
    }

    static func preferred(_ windows: [IndependentWindow], focus: CGRect?) -> IndependentWindow? {
        if windows.count == 1 { return windows.first }
        guard let focus else { return nil }
        let matches = windows.filter { $0.matches(focus) }
        return matches.count == 1 ? matches.first : nil
    }

    /// Called off the main queue. A minimized window has no live content.
    static func focusedWindow(_ pid: pid_t) -> AXNode? {
        let app = AXNode.application(pid: pid)
        AXUIElementSetMessagingTimeout(app.element, 0.4)
        guard let window = app.node(kAXFocusedWindowAttribute) ?? app.node(kAXMainWindowAttribute),
              window.pid == pid else { return nil }
        AXUIElementSetMessagingTimeout(window.element, 0.4)
        return window
    }

    static func resolve(_ pid: pid_t) -> IndependentWindow? {
        let window = focusedWindow(pid)
        if window?.attr(kAXMinimizedAttribute) as? Bool == true { return nil }
        return preferred(candidates(pid: pid), focus: window?.frame)
    }

    /// Resolve a single Accessibility tree for the captured window. Inactive
    /// apps may expose AXWindows without a focused or main window. The
    /// result permits direct control actions only, never unfocused key events.
    func clickRoot(_ pid: pid_t) -> AXNode? {
        let windows = Self.candidates(pid: pid)
        guard windows.contains(self) else { return nil }
        if let focus = Self.focusedWindow(pid) {
            guard let rect = focus.frame, matches(rect), Self.preferred(windows, focus: rect) == self,
                  focus.attr(kAXMinimizedAttribute) as? Bool != true else { return nil }
            return focus
        }
        guard windows.count == 1 else { return nil }
        let roots = AXNode.application(pid: pid).windows.filter {
            $0.pid == pid && $0.frame.map(matches) == true && $0.attr(kAXMinimizedAttribute) as? Bool != true
        }
        return roots.count == 1 ? roots.first : nil
    }

    func acceptsInput(_ pid: pid_t) -> Bool {
        guard let window = Self.focusedWindow(pid), let rect = window.frame, matches(rect),
              window.attr(kAXMinimizedAttribute) as? Bool != true else { return false }
        return Self.preferred(Self.candidates(pid: pid), focus: rect) == self
    }
}
