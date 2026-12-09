// AccountStore.swift

import Foundation
import os

/// The account a server is bound to: an OpenID Connect issuer and the owner's subject there.
public struct AccountOwner: Codable, Sendable, Hashable {
    public var issuer: String
    public var subject: String

    public init(issuer: String, subject: String) {
        self.issuer = issuer
        self.subject = subject
    }
}

/// What a server keeps for account binding: the owner, and the issuer's key set as last
/// fetched, so a restart while the issuer is unreachable still verifies tokens.
public struct AccountRecord: Codable, Sendable, Equatable {
    public var owner: AccountOwner?
    /// The issuer's JWKS document, as fetched. Public keys only.
    public var jwks: Data?

    public init(owner: AccountOwner? = nil, jwks: Data? = nil) {
        self.owner = owner
        self.jwks = jwks
    }
}

public protocol AccountStore: Sendable {
    func load() -> AccountRecord
    func update(_ change: (inout AccountRecord) -> Void)
}

public final class InMemoryAccountStore: AccountStore, @unchecked Sendable {
    private let lock = NSLock()
    private var record: AccountRecord

    public init(_ record: AccountRecord = AccountRecord()) {
        self.record = record
    }

    public func load() -> AccountRecord { lock.withLock { record } }
    public func update(_ change: (inout AccountRecord) -> Void) { lock.withLock { change(&record) } }
}

/// The account record in a JSON file only the user can read (0600 in a 0700 folder), loaded once
/// and rewritten on every change. Holds no secrets: an issuer, a subject and public keys.
public final class FileAccountStore: AccountStore, @unchecked Sendable {
    public enum Error: Swift.Error, Equatable {
        case unreadable(String)
    }

    public let url: URL
    private let lock = NSLock()
    private var record: AccountRecord

    /// Loads `url`, or starts empty when it doesn't exist. Throws when it exists and can't be
    /// read, rather than forgetting the owner on the next save.
    public init(url: URL) throws(Error) {
        self.url = url
        guard let data = FileManager.default.contents(atPath: url.path) else {
            record = AccountRecord()
            return
        }
        do {
            record = try JSONDecoder().decode(AccountRecord.self, from: data)
        } catch {
            throw .unreadable("\(error)")
        }
    }

    public func load() -> AccountRecord { lock.withLock { record } }

    public func update(_ change: (inout AccountRecord) -> Void) {
        lock.withLock {
            let before = record
            change(&record)
            guard record != before else { return }
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
                try PrivateFile.write(try encoder.encode(record), to: url)
            } catch {
                Self.logger.error("Couldn't save the account record: \(String(describing: error), privacy: .public)")
            }
        }
    }

    private static let logger = Logger(subsystem: "Belfry", category: "AccountStore")
}
