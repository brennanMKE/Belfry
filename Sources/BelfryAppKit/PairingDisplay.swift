// PairingDisplay.swift

#if os(macOS)
import BelfryProtocol
import Foundation

/// How the pairing window shows the PIN and time, and what its polling loop does next.
public enum PairingDisplay {
    /// `4:05 left`, `0:00 left` once it has passed.
    public static func remaining(until deadline: Date, now: Date) -> String {
        let seconds = max(0, Int(deadline.timeIntervalSince(now).rounded(.up)))
        return String(format: "%d:%02d left", seconds / 60, seconds % 60)
    }

    /// The pairing window's next step after reading `state`.
    public enum Step: Sendable, Equatable {
        /// Open the server's pairing window (it was closed when the window appeared).
        case open
        /// Ask again, answered as soon as a PIN is shown or replaced, a PIN try fails, the
        /// pairing ends, or the window closes.
        case waitForChange(known: [String])
        /// Ask again after a short pause: the server's window is closed.
        case pause(Duration)
    }

    public static let closedPause = Duration.seconds(2)

    /// `mayOpen` is true only for the first read after the window appears, and never in a
    /// read-only check.
    public static func next(after state: LocalPairingState, mayOpen: Bool) -> Step {
        guard state.open else { return mayOpen ? .open : .pause(closedPause) }
        return .waitForChange(known: state.waitKnown)
    }

    /// `4821` as `4 8 2 1`, for reading across a room; anything else as given.
    public static func pin(_ pin: String) -> String {
        guard pin.count == 4, pin.allSatisfy(\.isASCII), pin.allSatisfy(\.isNumber) else { return pin }
        return pin.map(String.init).joined(separator: " ")
    }

    /// Under the PIN: who asks and how many tries are left.
    public static func pinCaption(_ pairing: LocalPINPairing) -> String {
        let tries = "\(pairing.triesLeft) \(pairing.triesLeft == 1 ? "try" : "tries") left"
        return "Type this PIN on \(DisplayText.oneLine(pairing.deviceName)). \(tries)\(pairing.pinsLeft == 0 ? " (last PIN)" : "")."
    }

    /// The line shown once a device has paired.
    public static func pairedNotice(_ name: String) -> String {
        "Paired \(name)."
    }
}
#endif
