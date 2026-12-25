// CreateRequestID.swift

import Foundation

/// A create's `requestID` (issue 0226, `ServerCapability.terminalsCreateOnce`): a client-chosen id
/// that makes the create safe to repeat. A create that repeats an id the same caller used within
/// `window` answers what the first one answered and starts nothing; a first create that failed
/// isn't remembered. 1 to `maxBytes` printable ASCII characters, no spaces (a UUID fits).
public enum CreateRequestID {
    public static let maxBytes = 128
    /// How long a create's answer is remembered after it was made.
    public static let window: TimeInterval = 600
    /// How many answers a server remembers; past it the oldest is forgotten first.
    public static let maxRemembered = 1024

    public static func isValid(_ id: String) -> Bool {
        (1...maxBytes).contains(id.utf8.count) && id.utf8.allSatisfy { (0x21...0x7E).contains($0) }
    }

    /// Why `id` is invalid, or nil.
    public static func problem(with id: String?) -> String? {
        guard let id, !isValid(id) else { return nil }
        return "requestID must be 1 to \(maxBytes) printable ASCII characters without spaces"
    }
}
