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

    public func host(pin keyHash: String) -> PairedHost? { hosts.first { $0.keyHash == keyHash } }

    /// Adds a host, or replaces the one with the same key: a host is its key, and its name only a
    /// label, made unique (`yoyo-2`) when another key already uses it. The first host becomes the
    /// default. Returns the host as stored.
    @discardableResult
    public mutating func upsert(_ host: PairedHost) -> PairedHost {
        var host = host
        let replaced = self.host(pin: host.keyHash)
        hosts.removeAll { $0.keyHash == host.keyHash }
        let base = host.name
        var suffix = 2
        while self.host(named: host.name) != nil {
            host.name = "\(base)-\(suffix)"
            suffix += 1
        }
        hosts.append(host)
        hosts.sort { $0.name < $1.name }
        if defaultHost == nil || defaultHost == replaced?.name { defaultHost = host.name }
        return host
    }

    public mutating func remove(_ name: String) {
        hosts.removeAll { $0.name == name }
        if defaultHost == name { defaultHost = hosts.first?.name }
    }
}

/// The client identity of this user on this Mac for one variant (issues 0146, 0148): a device key
/// and the hosts it paired with, shared by every client of that variant here (`belfry` and Batty;
/// `belfry-beta` and Batty Beta), so a host is paired once per variant rather than once per app,
/// and a Beta never reads or writes the regular build's pairing. The folder is
/// `<Application Support>/<variant bundle id>.client` (0700), or `BELFRY_CLIENT_HOME`.
///
/// Several apps write it, so every change and the key's creation happen under an exclusive lock
/// on `.lock` in the folder, and `hosts.json` (0600) is replaced in one step.
public struct BelfryClientStore: Sendable {
    public static func folderName(for variant: BelfryVariant) -> String { variant.bundleIdentifier + ".client" }

    /// In a variant's own folder, written when the folder is made. 0.2.3 and 0.2.4 kept one store
    /// per Mac at what is now the regular build's path, without it.
    static let markerName = ".variant"

    public let folder: URL
    /// Set for a variant's standard folder, which is made with its marker in one step.
    let variant: BelfryVariant?

    public init(folder: URL) {
        self.init(folder: folder, variant: nil)
    }

    init(folder: URL, variant: BelfryVariant?) {
        self.folder = folder
        self.variant = variant
    }

    /// `BELFRY_CLIENT_HOME`, else `BELFRY_CLI_HOME` (0143's name for it), else the variant's folder.
    public static func standard(variant: BelfryVariant,
                                environment: [String: String] = ProcessInfo.processInfo.environment,
                                applicationSupport: URL = applicationSupportFolder) -> BelfryClientStore {
        for name in ["BELFRY_CLIENT_HOME", "BELFRY_CLI_HOME"] {
            if let path = environment[name], !path.isEmpty {
                return BelfryClientStore(folder: URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true))
            }
        }
        separatePerMacStore(in: applicationSupport)
        return BelfryClientStore(folder: applicationSupport.appendingPathComponent(folderName(for: variant), isDirectory: true),
                                 variant: variant)
    }

    /// 0.2.3 and 0.2.4 shared one store between the variants, at the regular build's path; on the
    /// Macs that have one, only Batty Beta and the Beta CLI ever paired it. It becomes Beta's, or,
    /// when Beta already has its own, is moved aside, so the regular build starts unpaired.
    static func separatePerMacStore(in applicationSupport: URL) {
        let manager = FileManager.default
        let shared = applicationSupport.appendingPathComponent(folderName(for: .prod), isDirectory: true)
        guard manager.fileExists(atPath: shared.path),
              !manager.fileExists(atPath: shared.appendingPathComponent(markerName).path) else { return }
        let beta = applicationSupport.appendingPathComponent(folderName(for: .beta), isDirectory: true)
        if rename(shared.path, beta.path) == 0 {
            try? Data(BelfryVariant.beta.rawValue.utf8).write(to: beta.appendingPathComponent(markerName))
            return
        }
        guard errno == ENOTEMPTY || errno == EEXIST else { return }
        let aside = applicationSupport.appendingPathComponent(folderName(for: .prod) + ".per-mac-\(Int(Date().timeIntervalSince1970))")
        _ = rename(shared.path, aside.path)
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
            return try BelfryJSON.decoder().decodeUntrusted(PairedHosts.self, from: Data(contentsOf: hostsURL))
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

    /// Moves an older client's key and hosts in (the per-CLI folders of 0143, or an app's own
    /// pairing), so nothing has to pair again. It does when this store has no key yet, or has one
    /// that nothing is paired with (a CLI that ran first and made a key, but never paired). It
    /// takes nothing once this store's key has paired hosts: the older hosts were paired with the
    /// other key and would refuse this one. Nor once this store has ever held a paired host, so
    /// hosts the user removed don't come back when another client first runs. Returns whether it
    /// took them.
    @discardableResult
    public func adopt(keyFile: URL, hosts legacy: PairedHosts) throws -> Bool {
        try locked {
            let manager = FileManager.default
            guard !manager.fileExists(atPath: pairedMarkerURL.path),
                  manager.fileExists(atPath: keyFile.path),
                  keyFile.standardizedFileURL.path != keyURL.standardizedFileURL.path else { return false }
            if manager.fileExists(atPath: keyURL.path) {
                guard try self.hosts().hosts.isEmpty else { return false }
                try manager.removeItem(at: keyURL)
            }
            try prepareFolder()
            try manager.copyItem(at: keyFile, to: keyURL)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
            var merged = try self.hosts()
            var defaultHost = merged.defaultHost
            for host in legacy.hosts {
                let stored = merged.upsert(host)
                if host.name == legacy.defaultHost { defaultHost = stored.name }
            }
            merged.defaultHost = defaultHost.flatMap { merged.host(named: $0)?.name } ?? merged.hosts.first?.name
            try save(merged)
            return true
        }
    }

    private var pairedMarkerURL: URL { folder.appendingPathComponent(".has-paired") }

    private func save(_ hosts: PairedHosts) throws {
        try prepareFolder()
        if !hosts.hosts.isEmpty, !FileManager.default.fileExists(atPath: pairedMarkerURL.path) {
            guard FileManager.default.createFile(atPath: pairedMarkerURL.path, contents: Data(), attributes: [.posixPermissions: 0o600]) else {
                throw Failure.unwritable("\(pairedMarkerURL.path): \(String(cString: strerror(errno)))")
            }
        }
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
        let manager = FileManager.default
        do {
            guard let variant, !manager.fileExists(atPath: folder.path) else {
                try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                return
            }
            // Made beside it with its marker, then renamed into place, so a folder at this path
            // without a marker is always one from 0.2.3 or 0.2.4.
            let parent = folder.deletingLastPathComponent()
            try manager.createDirectory(at: parent, withIntermediateDirectories: true)
            let staging = parent.appendingPathComponent(".\(folder.lastPathComponent).\(getpid()).\(UUID().uuidString)")
            try manager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try Data(variant.rawValue.utf8).write(to: staging.appendingPathComponent(Self.markerName))
            if rename(staging.path, folder.path) != 0 { try? manager.removeItem(at: staging) }
            guard manager.fileExists(atPath: folder.path) else { throw CocoaError(.fileWriteUnknown) }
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
