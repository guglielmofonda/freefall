import ApplicationServices
import Foundation

/// Some controls advertise an action but silently ignore it while inactive.
/// Verify the specific result without reading chat names or message contents.
enum VerifiedClick: Equatable {
    case search, row

    static func control(role: String, subrole: String, selected: Bool?, actions: [String]) -> Self? {
        guard actions.contains(kAXPressAction) else { return nil }
        if role == "AXStaticText" && subrole == "AXSearchField" { return .search }
        // Catalyst exposes selectable rows as buttons in a scrolling list.
        // Ordinary buttons, toggles and tabs need not become selected.
        if role == "AXButton" || (role == "AXStaticText" && selected == true), selected != nil,
           actions.contains("AXScrollDownByPage") || actions.contains("AXScrollUpByPage") { return .row }
        return nil
    }

    var error: String { self == .search ? "search_focus_lost" : "row_not_selected" }

    /// Never replay an accepted action or follow it with a synthetic click.
    func pressOnce(press: () -> Bool, check: () -> Bool, pause: () -> Void = { usleep(20_000) }) -> Bool {
        if check() { return true }
        guard press() else { return false }
        for _ in 0..<20 {
            if check() { return true }
            pause()
        }
        return check()
    }
}
