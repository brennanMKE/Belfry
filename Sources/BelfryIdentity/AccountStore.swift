// AccountStore.swift

import BelfryProtocol
import Foundation
#if canImport(os)
import os
#endif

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

/// `update` throws when the change can't be persisted, and then leaves the record as it was.
public protocol AccountStore: Sendable {
    func load() -> AccountRecord
    func update(_ change: (inout AccountRecord) -> Void) throws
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
        case unwritable(String)
    }

    public let url: URL
    private let lock = NSLock()
    private var record: AccountRecord

    /// Loads `url`, or starts empty when it doesn't exist (ENOENT). Throws for any file it can't
    /// read or decode, rather than forgetting the owner on the next save.
    public init(url: URL) throws(Error) {
        self.url = url
        let contents: Data?
        do {
            contents = try PrivateFile.read(url)
        } catch {
            throw .unreadable("\(error)")
        }
        guard let data = contents else {
            record = AccountRecord()
            return
        }
        do {
            record = try JSONDecoder().decodeUntrusted(AccountRecord.self, from: data)
        } catch {
            throw .unreadable("\(error)")
        }
    }

    public func load() -> AccountRecord { lock.withLock { record } }

    public func update(_ change: (inout AccountRecord) -> Void) throws(Error) {
        lock.lock()
        defer { lock.unlock() }
        var changed = record
        change(&changed)
        guard changed != record else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            try PrivateFile.write(try encoder.encode(changed), to: url)
        } catch {
            Self.logger.error("Couldn't save the account record: \(String(describing: error), privacy: .public)")
            throw .unwritable("\(error)")
        }
        record = changed
    }

    private static var logger: Logger { BelfryLogging.logger("AccountStore") }
}
