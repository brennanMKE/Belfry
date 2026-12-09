// PairingDisplay.swift

import BelfryProtocol
import Foundation

/// How the pairing window shows codes and time, and what its polling loop does next.
public enum PairingDisplay {
    /// `123456` as `123 456`, for comparing at a glance; anything else as given.
    public static func code(_ code: String) -> String {
        guard code.count == 6, code.allSatisfy(\.isASCII), code.allSatisfy(\.isNumber) else { return code }
        return "\(code.prefix(3)) \(code.suffix(3))"
    }

    /// `4:05 left`, `0:00 left` once it has passed.
    public static func remaining(until deadline: Date, now: Date) -> String {
        let seconds = max(0, Int(deadline.timeIntervalSince(now).rounded(.up)))
        return String(format: "%d:%02d left", seconds / 60, seconds % 60)
    }

    /// The pairing window's next step after reading `state`.
    public enum Step: Sendable, Equatable {
        /// Open the server's pairing window (it was closed when the window appeared).
        case open
        /// Ask again, answered as soon as a request comes or goes or the window closes.
        case waitForChange(known: [String])
        /// Ask again after a short pause: the server's window is closed, or an approved device
        /// is still confirming on its side (which doesn't change the request list).
        case pause(Duration)
    }

    public static let closedPause = Duration.seconds(2)
    public static let awaitingPause = Duration.seconds(1)

    /// `mayOpen` is true only for the first read after the window appears, and never in a
    /// read-only check; `awaitingApproval` is true while an approved device hasn't completed.
    public static func next(after state: LocalPairingState, mayOpen: Bool, awaitingApproval: Bool) -> Step {
        guard state.open else { return mayOpen ? .open : .pause(closedPause) }
        if awaitingApproval { return .pause(awaitingPause) }
        return .waitForChange(known: state.requests.map(\.id))
    }

    /// Closing the app's window closes the server's only when the app opened it and no approved
    /// device is still completing (closing would cancel it).
    public static func closesServerWindow(openedByApp: Bool, awaitingApproval: Bool) -> Bool {
        openedByApp && !awaitingApproval
    }

    /// The line shown after Approve.
    public static func approvedNotice(_ name: String, paired: Bool) -> String {
        paired ? "Paired \(name)." : "Approved \(name). Waiting for it to confirm on its side…"
    }
}
