// WebSetup.swift

import BelfryProtocol
import Foundation

/// How the web UI's setup code (issue 0035) is described, by `web setup-code` and Belfry.app.
public enum WebSetupText {
    /// One line for the code's state.
    public static func describe(_ setup: LocalWebSetupCode, cli: String) -> String {
        switch setup.state {
        case .available:
            let code = setup.code ?? "?"
            let more = setup.passkeys == 0 ? "" : " (\(passkeys(setup.passkeys)) exist; it adds another from a browser not signed in)"
            return "setup code \(code) (one use): enter it in the web UI under Add a passkey\(more)"
        case .used:
            return "the setup code was used (\(passkeys(setup.passkeys))); `\(cli) web setup-code --new` makes another"
        case .locked:
            return "the setup code is locked after too many wrong tries; `\(cli) web setup-code --new` makes another"
        case .unknown:
            return "the setup code isn't available; `\(cli) web setup-code --new` makes another"
        }
    }

    static func passkeys(_ count: Int) -> String {
        count == 1 ? "1 passkey" : "\(count) passkeys"
    }

    /// The Status window's row, or nil once a passkey exists.
    public static func statusRow(_ setup: LocalWebSetupCode?) -> String? {
        guard let setup, setup.passkeys == 0 else { return nil }
        switch setup.state {
        case .available: return "Set up web sign-in: code \(setup.code ?? "?") (one use)"
        case .used: return "Set up web sign-in: the code was used"
        case .locked: return "Set up web sign-in: the code is locked after too many wrong tries"
        case .unknown: return "Set up web sign-in: the code isn't available"
        }
    }

    /// Whether the Status window offers New setup code.
    public static func offersNewCode(_ setup: LocalWebSetupCode?) -> Bool {
        guard let setup, setup.passkeys == 0 else { return false }
        return setup.state != .available
    }

    /// Said beside Open Web UI when the web UI is only on this Mac (`--local-only`).
    public static func localOnlyNote(origin: String?) -> String? {
        guard let origin, let host = URL(string: origin)?.host?.lowercased() else { return nil }
        guard ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host) else { return nil }
        return "The web UI is only on this Mac (--local-only): a passkey made there works only on this Mac."
    }
}

extension Command {
    func web() async throws -> String {
        let positionals = parsed.positionals
        guard positionals.first == "setup-code" else {
            throw UsageError("web takes setup-code, not \(positionals.first ?? "nothing")")
        }
        try noExtraPositionals(1)
        let setup = try await client.webSetupCode(renew: parsed.has("new"))
        if json { return try BelfryCLI.encode(setup) }
        return WebSetupText.describe(setup, cli: context.cliName) + "\n"
    }
}
