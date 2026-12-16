// ClientStore.swift

import BelfryProtocol
import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// A server this Mac's clients paired with: where it is and the key it must present.
public struct PairedHost: Codable, Sendable, Equatable {
    public var name: String
    public var url: URL
    /// The server's `KeyPin`, hex. The only thing about the server that is trusted.
    public var keyHash: String
    public var pairedAt: Date

    public init(name: String, url: URL, keyHash: String, pairedAt: Date) {
        self.name = name
        self.url = url
        self.keyHash = keyHash
        self.pairedAt = pairedAt
    }

    public var pin: KeyPin { KeyPin(hex: keyHash) }
}

/// `hosts.json`: the paired hosts and which one a client uses when none is named.
public struct PairedHosts: Codable, Sendable, Equatable {
    public var hosts: [PairedHost] = []
    public var defaultHost: String?

    public init(hosts: [PairedHost] = [], defaultHost: String? = nil) {
        self.hosts = hosts
        self.defaultHost = defaultHost
    }

    public func host(named name: String) -> PairedHost? { hosts.first { $0.name == name } }

    /// The default host, else the only one.
    public var preferred: PairedHost? {
        if let defaultHost, let host = host(named: defaultHost) { return host }
        return hosts.count == 1 ? hosts[0] : nil
    }

    /// Adds or replaces the host of that name; the first one becomes the default.
    public mutating func upsert(_ host: PairedHost) {
        hosts.removeAll { $0.name == host.name }
        hosts.append(host)
        hosts.sort { $0.name < $1.name }
        if defaultHost == nil { defaultHost = host.name }
    }

    public mutating func remove(_ name: String) {
        hosts.removeAll { $0.name == name }
        if defaultHost == name { defaultHost = hosts.first?.name }
    }
}

/// The one client identity of this user on this Mac (issue 0146): a device key and the hosts it
/// paired with, shared by every client here, the `belfry` CLIs and Batty alike, so a host is
/// paired once per Mac rather than once per app. The folder is
/// `<Application Support>/co.sstools.Belfry.client` (0700), or `BELFRY_CLIENT_HOME`.
///
/// Several apps write it, so every change and the key's creation happen under an exclusive lock
/// on `.lock` in the folder, and `hosts.json` (0600) is replaced in one step.
public struct BelfryClientStore: Sendable {
    public static let folderName = "co.sstools.Belfry.client"

    public let folder: URL

    public init(folder: URL) {
        self.folder = folder
    }

    /// `BELFRY_CLIENT_HOME`, else `BELFRY_CLI_HOME` (0143's name for it), else the shared folder.
    public static func standard(environment: [String: String] = ProcessInfo.processInfo.environment) -> BelfryClientStore {
        for name in ["BELFRY_CLIENT_HOME", "BELFRY_CLI_HOME"] {
            if let path = environment[name], !path.isEmpty {
                return BelfryClientStore(folder: URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true))
            }
        }
        return BelfryClientStore(folder: applicationSupportFolder.appendingPathComponent(folderName, isDirectory: true))
    }

    public static var applicationSupportFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
    }

    public var hostsURL: URL { folder.appendingPathComponent("hosts.json") }
    public var keyURL: URL { folder.appendingPathComponent("device.key") }

    public enum Failure: Error, Equatable, Sendable, CustomStringConvertible {
        case unreadable(String)
        case unwritable(String)

        public var description: String {
            switch self {
            case .unreadable(let detail): "can't read the paired hosts: \(detail)"
            case .unwritable(let detail): "can't save the paired hosts: \(detail)"
            }
        }
    }

    public func hosts() throws(Failure) -> PairedHosts {
        guard FileManager.default.fileExists(atPath: hostsURL.path) else { return PairedHosts() }
        do {
            return try BelfryJSON.decoder().decode(PairedHosts.self, from: Data(contentsOf: hostsURL))
        } catch {
            throw .unreadable("\(hostsURL.path): \(error.localizedDescription)")
        }
    }

    /// Reads, changes and saves `hosts.json` under the lock, so two apps can't lose each other's
    /// changes.
    @discardableResult
    public func updateHosts<T>(_ change: (inout PairedHosts) throws -> T) throws -> T {
        try locked {
            var hosts = try self.hosts()
            let result = try change(&hosts)
            try save(hosts)
            return result
        }
    }

    /// This Mac's client key, made (under the lock, so only one app makes it) the first time.
    public func deviceKey(protection: FileDeviceKeyStore.Protection = .preferSecureEnclave) throws -> DeviceKey {
        try locked { try FileDeviceKeyStore(url: keyURL, protection: protection).loadOrCreate() }
    }

    public func identity(name: String, protection: FileDeviceKeyStore.Protection = .preferSecureEnclave) throws -> DeviceIdentity {
        try DeviceIdentity(key: try deviceKey(protection: protection), name: name)
    }

    /// Moves an older client folder's key and hosts in when this store has no key yet (the
    /// per-app folders 0143 used, or an app's own pairing), so nothing has to pair again.
    /// Returns whether it took them. A store that already has a key takes nothing: those hosts
    /// were paired with the other key and would refuse this one.
    @discardableResult
    public func adopt(keyFile: URL, hosts legacy: PairedHosts) throws -> Bool {
        try locked {
            let manager = FileManager.default
            guard !manager.fileExists(atPath: keyURL.path), manager.fileExists(atPath: keyFile.path) else { return false }
            try prepareFolder()
            try manager.copyItem(at: keyFile, to: keyURL)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
            var merged = try self.hosts()
            for host in legacy.hosts where merged.host(named: host.name) == nil { merged.upsert(host) }
            if merged.defaultHost == nil || merged.host(named: merged.defaultHost ?? "") == nil {
                merged.defaultHost = legacy.defaultHost.flatMap { merged.host(named: $0)?.name } ?? merged.hosts.first?.name
            }
            try save(merged)
            return true
        }
    }

    private func save(_ hosts: PairedHosts) throws {
        try prepareFolder()
        let temporary = folder.appendingPathComponent(".hosts.json.\(getpid())")
        let data: Data
        do { data = try BelfryJSON.encoder().encode(hosts) } catch { throw Failure.unwritable("\(error)") }
        try? FileManager.default.removeItem(at: temporary)
        guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]),
              rename(temporary.path, hostsURL.path) == 0 else {
            try? FileManager.default.removeItem(at: temporary)
            throw Failure.unwritable("\(hostsURL.path): \(String(cString: strerror(errno)))")
        }
    }

    private func prepareFolder() throws {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw Failure.unwritable("\(folder.path): \(error.localizedDescription)")
        }
    }

    private func locked<T>(_ body: () throws -> T) throws -> T {
        try prepareFolder()
        let descriptor = open(folder.appendingPathComponent(".lock").path, O_RDWR | O_CREAT, 0o600)
        guard descriptor >= 0 else { throw Failure.unwritable("can't lock \(folder.path): \(String(cString: strerror(errno)))") }
        defer { close(descriptor) }
        while flock(descriptor, LOCK_EX) != 0 {
            guard errno == EINTR else { throw Failure.unwritable("can't lock \(folder.path): \(String(cString: strerror(errno)))") }
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }
}
