// Account.swift

import Foundation

/// What a server with account binding asks of its callers, published in `ServerInfo.account`:
/// a bearer token from `issuer` for `audience` whose subject is the server's owner, and for
/// creating or controlling a terminal one from a sign-in at most `recentSignInSeconds` old.
public struct AccountRequirements: Codable, Sendable, Equatable {
    public var issuer: String
    public var audience: String
    public var recentSignInSeconds: Int

    public init(issuer: String, audience: String, recentSignInSeconds: Int) {
        self.issuer = issuer
        self.audience = audience
        self.recentSignInSeconds = recentSignInSeconds
    }
}

/// A `WWW-Authenticate: Bearer` challenge (RFC 6750, step-up from RFC 9470). The server sends it
/// with every 401: no `error` when the token is missing, `invalidToken` when it is malformed,
/// expired, from another issuer or audience or not the owner's, `insufficientUserAuthentication`
/// with `maxAge` when the action needs a more recent sign-in.
public struct BelfryAuthChallenge: Sendable, Equatable {
    public enum Code: String, Sendable {
        case invalidToken = "invalid_token"
        case insufficientUserAuthentication = "insufficient_user_authentication"
    }

    public static let realm = "Belfry"

    public var error: Code?
    public var description: String?
    /// Seconds since sign-in the server accepts, with `insufficientUserAuthentication`.
    public var maxAge: Int?

    public init(error: Code? = nil, description: String? = nil, maxAge: Int? = nil) {
        self.error = error
        self.description = description
        self.maxAge = maxAge
    }

    public var headerValue: String {
        var parameters = ["realm=\"\(Self.realm)\""]
        if let error { parameters.append("error=\"\(error.rawValue)\"") }
        if let description {
            let safe = description.filter { $0 != "\"" && $0 != "\\" && $0.isASCII && !$0.isNewline }
            parameters.append("error_description=\"\(safe)\"")
        }
        if let maxAge { parameters.append("max_age=\(maxAge)") }
        return "Bearer " + parameters.joined(separator: ", ")
    }

    /// Parses a Bearer challenge; nil for any other scheme.
    public init?(headerValue: String) {
        let trimmed = headerValue.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bearer") else { return nil }
        var parameters: [String: String] = [:]
        var rest = Substring(trimmed.dropFirst("bearer".count))
        while let equals = rest.firstIndex(of: "=") {
            let name = rest[..<equals].trimmingCharacters(in: CharacterSet(charactersIn: " ,")).lowercased()
            rest = rest[rest.index(after: equals)...]
            let value: String
            if rest.first == "\"" {
                rest = rest.dropFirst()
                let end = rest.firstIndex(of: "\"") ?? rest.endIndex
                value = String(rest[..<end])
                rest = end < rest.endIndex ? rest[rest.index(after: end)...] : ""
            } else {
                let end = rest.firstIndex(of: ",") ?? rest.endIndex
                value = rest[..<end].trimmingCharacters(in: .whitespaces)
                rest = rest[end...]
            }
            parameters[name] = value
        }
        self.init(error: parameters["error"].flatMap(Code.init(rawValue:)), description: parameters["error_description"],
                  maxAge: parameters["max_age"].flatMap { Int($0) })
    }
}
