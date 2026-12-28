// VolumeReader.swift

import BelfryProtocol
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Dispatch
import Foundation
import Synchronization

/// What one volume answered about its space.
public struct VolumeSpace: Sendable, Equatable {
    public var totalBytes: DataBytes
    public var availableBytes: DataBytes
    /// Nil when it isn't measured for this volume.
    public var importantAvailableBytes: DataBytes?

    public init(totalBytes: DataBytes, availableBytes: DataBytes, importantAvailableBytes: DataBytes? = nil) {
        self.totalBytes = totalBytes
        self.availableBytes = availableBytes
        self.importantAvailableBytes = importantAvailableBytes
    }
}

/// Reads the mounted volumes in-process, without spawning and without opening, listing or reading
/// anything on a volume, so macOS has nothing to ask the person at the server about. The readers
/// are `DarwinVolumeReader` and `LinuxVolumeReader`.
public protocol VolumeReader: Sendable {
    /// The `VolumesService.Group`s this reader fills.
    var groups: [String] { get }
    /// The volumes to show, in the snapshot's order, with the sizes the kernel already has (0 when
    /// it has none). Never waits for a volume.
    func volumes() throws -> [Volume]
    /// Asks one volume for its space now. It can block for as long as the volume doesn't answer;
    /// nil when it can't be read.
    func space(of volume: Volume) -> VolumeSpace?
    /// An element each time a volume was mounted or unmounted, until the stream is dropped.
    func changes() -> AsyncStream<Void>
}

public struct VolumeReaderError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The call that failed; never a path or a name.
    public var call: String
    public var code: Int32

    public init(call: String, code: Int32) {
        self.call = call
        self.code = code
    }

    public var description: String { "\(call) failed (\(code))" }
}

/// Turns a reader's volumes into snapshots. Each volume is asked for its space on its own thread;
/// one that hasn't answered at the deadline is sent as `notResponding` with the last sizes known,
/// and isn't asked again until that call returns, so a hung mount holds one thread at most.
public final class VolumeMeter: Sendable {
    public static let deadline = Duration.seconds(2)

    private struct State {
        var asking: Set<String> = []
        /// The last space each mounted volume answered with.
        var known: [String: VolumeSpace] = [:]
    }

    private let reader: any VolumeReader
    private let waitForDeadline: @Sendable () async -> Void
    private let state = Mutex(State())

    /// `waitForDeadline` returns when the deadline has passed, or early when cancelled.
    public init(reader: any VolumeReader,
                waitForDeadline: @escaping @Sendable () async -> Void = { try? await Task.sleep(for: VolumeMeter.deadline) }) {
        self.reader = reader
        self.waitForDeadline = waitForDeadline
    }

    /// Volumes that haven't answered yet, for tests.
    var askingCount: Int { state.withLock { $0.asking.count } }

    public var groups: [String] { reader.groups }
    public func changes() -> AsyncStream<Void> { reader.changes() }

    public func sample(at date: Date) async throws -> VolumesSnapshot {
        let volumes = try reader.volumes()
        let toAsk = state.withLock { state in
            let mounted = Set(volumes.map(Self.key))
            state.known = state.known.filter { mounted.contains($0.key) }
            return volumes.filter { state.asking.insert(Self.key($0)).inserted }
        }
        let answers = await ask(toAsk)
        let known = state.withLock { $0.known }
        return VolumesSnapshot(volumes: volumes.map { volume in
            let key = Self.key(volume)
            if let answer = answers[key] { return Self.filled(volume, with: answer, state: answer == nil ? .notResponding : .ok, last: known[key]) }
            return Self.filled(volume, with: nil, state: .notResponding, last: known[key])
        }, sampledAt: date)
    }

    /// The answers that came before the deadline, by key; a nil answer is a call that failed.
    private func ask(_ volumes: [Volume]) async -> [String: VolumeSpace?] {
        guard !volumes.isEmpty else { return [:] }
        let (stream, continuation) = AsyncStream<(String, VolumeSpace?)>.makeStream()
        for volume in volumes {
            let key = Self.key(volume)
            DispatchQueue.global(qos: .utility).async { [self] in
                let space = reader.space(of: volume)
                state.withLock { state in
                    state.asking.remove(key)
                    if let space { state.known[key] = space }
                }
                continuation.yield((key, space))
            }
        }
        let deadline = Task { [waitForDeadline] in
            await waitForDeadline()
            continuation.finish()
        }
        defer { deadline.cancel() }
        var answers: [String: VolumeSpace?] = [:]
        for await (key, space) in stream {
            answers[key] = .some(space)
            if answers.count == volumes.count { break }
        }
        return answers
    }

    /// A volume mounted elsewhere, or another one mounted there, is asked afresh.
    private static func key(_ volume: Volume) -> String { volume.id + "\n" + volume.mountPath }

    static func filled(_ volume: Volume, with answer: VolumeSpace?, state: VolumeState, last: VolumeSpace?) -> Volume {
        var filled = volume
        filled.state = state
        guard let space = answer ?? last else { return filled }
        filled.totalBytes = space.totalBytes
        filled.availableBytes = min(space.availableBytes, space.totalBytes)
        // 0 beside free space is the system having no answer, and would read as a full disk.
        if let important = space.importantAvailableBytes, important > 0 || filled.availableBytes == 0 {
            filled.importantAvailableBytes = important
            filled.purgeableBytes = important > filled.availableBytes ? important - filled.availableBytes : 0
        }
        return filled
    }
}

enum VolumeNaming {
    /// A stable id for a volume without a UUID, which doesn't show what it was made from.
    static func hashedID(_ parts: String...) -> String {
        SHA256.hash(data: Data(parts.joined(separator: "\n").utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// The root first, then by mount path; a second volume with an id already used gets a hashed one.
    static func ordered(_ volumes: [Volume]) -> [Volume] {
        var used: Set<String> = []
        return volumes.sorted { ($0.isRoot ? 0 : 1, $0.mountPath) < ($1.isRoot ? 0 : 1, $1.mountPath) }.map { volume in
            var volume = volume
            if !used.insert(volume.id).inserted {
                volume.id = hashedID(volume.id, volume.mountPath)
                used.insert(volume.id)
            }
            return volume
        }
    }

    /// The host in a network mount's source: `//user@host/share`, `https://host/path`,
    /// `host:/export`, `user@host:path`. Only a host name or address is returned; nil for anything
    /// that doesn't parse as one, so a user, password, port or share never gets out.
    static func server(of source: String) -> String? {
        var rest = Substring(source)
        let isURL: Bool
        if let scheme = rest.range(of: "://") {
            rest = rest[scheme.upperBound...]
            isURL = true
        } else {
            isURL = rest.hasPrefix("//")
            if isURL { rest = rest.dropFirst(2) }
        }
        var authority: Substring
        if isURL {
            let end = rest.firstIndex(of: "/") ?? rest.endIndex
            authority = rest[..<end]
            // An unescaped "/" in a password would leave the user's name where the host goes.
            if !authority.contains("@"), rest[end...].contains("@") { return nil }
        } else if let bracket = rest.range(of: "]:") {
            authority = rest[..<bracket.lowerBound] + "]"
        } else if let colon = rest.range(of: ":/") ?? rest.range(of: ":") {
            authority = rest[..<colon.lowerBound]
        } else {
            return nil
        }
        if let at = authority.lastIndex(of: "@") { authority = authority[authority.index(after: at)...] }
        if authority.hasPrefix("[") {
            guard let close = authority.firstIndex(of: "]") else { return nil }
            let address = authority[authority.index(after: authority.startIndex)..<close]
            guard address.contains(":"), address.allSatisfy({ $0.isASCII && ($0.isHexDigit || ":.%".contains($0) || $0.isLetter || $0.isNumber) }) else { return nil }
            return String(address)
        }
        let pieces = authority.split(separator: ":", omittingEmptySubsequences: false)
        if pieces.count == 2 {
            guard !pieces[1].isEmpty, pieces[1].allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            authority = pieces[0]
        } else if pieces.count > 2 {
            // An IPv6 address without brackets: hex groups only.
            guard authority.allSatisfy({ $0 == ":" || $0.isHexDigit }) else { return nil }
            return String(authority)
        }
        guard var host = String(authority).removingPercentEncoding else { return nil }
        if let service = host.range(of: #"\._[A-Za-z0-9-]+\._(tcp|udp)(\..*)?$"#, options: .regularExpression) {
            host.removeSubrange(service)
        }
        guard !host.isEmpty, host.utf8.count <= 255,
              !host.unicodeScalars.contains(where: { "/@:\\".unicodeScalars.contains($0) || $0.properties.generalCategory == .control })
        else { return nil }
        return host
    }

    static func lastComponent(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }
}
