// DataVerb.swift

import BelfryProtocol
import Foundation

/// Where `belfry data` subscribes (issue 0162).
public enum DataTarget: Sendable, Equatable {
    /// A paired host by name; nil is the default host.
    case paired(String?)
    /// This machine's server, reached on its paired-device API as this machine's own device. The
    /// address and key come from its local socket, which only this user can reach.
    case local(LocalDataServer)
}

public struct LocalDataServer: Sendable, Equatable {
    /// The server's name, written as each line's `host`.
    public var name: String
    public var apiPort: UInt16
    /// The server's public-key hash: the pin the connection is checked against.
    public var keyHash: String

    public init(name: String, apiPort: UInt16, keyHash: String) {
        self.name = name
        self.apiPort = apiPort
        self.keyHash = keyHash
    }

    /// The local server `report` describes, or why it can't serve `belfry data`.
    public static func from(_ report: BelfryStatusReport, cli: String) throws -> LocalDataServer {
        guard let port = report.ports.api else {
            throw CLIFailure(code: .failed, message: "the server here runs without its paired-device API, which `\(cli) data` reads; pass --host <name>")
        }
        guard let keyHash = report.key?.keyHash, keyHash.count == 64, keyHash.allSatisfy(\.isHexDigit) else {
            throw CLIFailure(code: .failed, message: "the server here doesn't report its key (it is older than this \(cli)); update it, or pass --host <name>")
        }
        return LocalDataServer(name: report.name, apiPort: port, keyHash: keyHash.lowercased())
    }
}

/// What `belfry data <service> [topic] [params]` subscribes to, parsed and checked before
/// anything connects.
public struct DataVerbRequest: Sendable, Equatable {
    public var open: DataOpen
    /// Stop after this many snapshots or events batches; nil runs until interrupted.
    public var count: Int?

    /// The default topic of each service `belfry data` streams.
    static let defaultTopics: [String: String] = [
        DataServiceName.host: HostService.topic,
        DataServiceName.processes: ProcessesService.listTopic,
        DataServiceName.git: GitService.statusTopic,
        DataServiceName.logs: LogsService.Topic.stream,
        DataServiceName.terminals: TerminalsService.topic,
        DataServiceName.volumes: VolumesService.topic,
        DataServiceName.prompts: PromptsService.topic,
    ]

    /// What each service needs of the device, for refusal messages.
    static let permissions: [String: String] = [
        DataServiceName.host: "controlOwn, observeOthers or observeLocal",
        DataServiceName.terminals: "controlOwn, observeOthers or observeLocal",
        DataServiceName.volumes: "controlOwn, observeOthers or observeLocal",
        DataServiceName.processes: "controlOwn",
        DataServiceName.prompts: "controlOwn",
        DataServiceName.git: "controlOwn",
        DataServiceName.files: "controlOwn",
        DataServiceName.logs: "controlOwn and logs",
    ]

    /// The major version `belfry data` asks for when the service is named without one.
    public static let defaultVersion = 1

    public init(open: DataOpen, count: Int?) {
        self.open = open
        self.count = count
    }

    public init(_ parsed: ParsedArguments, cli: String) throws {
        if parsed.sawSeparator { throw UsageError("unexpected --") }
        guard let token = parsed.positionals.first else {
            throw UsageError("which service? host, volumes, prompts, processes, git, logs or terminals (`\(cli) help data`)")
        }
        guard parsed.positionals.count <= 2 else { throw UsageError("unexpected \(parsed.positionals[2])") }
        let service: String
        let version: Int
        if token.contains("/") {
            guard let capability = DataCapability(token), capability.dialect == nil else {
                throw UsageError("not a service: \(token) (a name, or name/major such as host/1)")
            }
            (service, version) = (capability.name, capability.major)
        } else {
            guard DataCapability("\(token)/1") != nil else { throw UsageError("not a service: \(token)") }
            (service, version) = (token, Self.defaultVersion)
        }
        if service == DataServiceName.files {
            throw UsageError("files/1 answers requests and sends no updates, so there is nothing to stream")
        }
        let topic: String
        if parsed.positionals.count == 2 {
            topic = parsed.positionals[1]
        } else if let known = Self.defaultTopics[service] {
            topic = known
        } else {
            throw UsageError("\(service) has no default topic; name one: `\(cli) data \(token) <topic>`")
        }

        var params: [String: JSONValue] = [:]
        if let text = parsed.value("params") {
            guard case .object(let object)? = try? BelfryJSON.decoder().decode(JSONValue.self, from: Data(text.utf8)) else {
                throw UsageError("--params needs a JSON object")
            }
            params = object
        }
        if let text = parsed.value("interval") {
            guard let seconds = Double(text), seconds.isFinite, seconds > 0 else {
                throw UsageError("--interval needs a positive number of seconds")
            }
            params["interval"] = seconds == seconds.rounded() ? .int(Int64(seconds)) : .double(seconds)
        }
        if let path = parsed.value("path") { params["path"] = .string(path) }
        let targets = [parsed.value("pid"), parsed.value("name"), parsed.value("terminal")].compactMap { $0 }
        if targets.count > 1 { throw UsageError("give one of --pid, --name, --terminal") }
        if let pid = parsed.value("pid") {
            guard let number = Int32(pid), number > 0 else { throw UsageError("--pid needs a process id") }
            params["target"] = .object(["pid": .int(Int64(number))])
        } else if let name = parsed.value("name") {
            params["target"] = .object(["name": .string(name)])
        } else if let id = parsed.value("terminal") {
            params["target"] = .object(["terminal": .object(["id": .string(id)])])
        }
        if service == DataServiceName.processes, topic == ProcessesService.processTopic, params["target"] == nil {
            throw UsageError("processes process needs --pid, --name or --terminal")
        }
        if service == DataServiceName.git, topic == GitService.statusTopic, params["path"] == nil {
            throw UsageError("git status needs --path <folder>")
        }

        if parsed.has("once"), parsed.value("count") != nil { throw UsageError("give --once or --count, not both") }
        var count: Int?
        if parsed.has("once") { count = 1 }
        if let text = parsed.value("count") {
            guard let number = Int(text), number > 0 else { throw UsageError("--count needs a positive number") }
            count = number
        }
        self.init(open: DataOpen(service: service, version: version, topic: topic,
                                 params: params.isEmpty ? nil : .object(params)),
                  count: count)
    }

    public var capability: String { "\(open.service)/\(open.version)" }

    /// The one line for a refused open: what the server said, and what the service needs.
    public func refusal(_ error: DataError, host: String, offered: [String], cli: String) -> CLIFailure {
        let said = error.message.map { ": \($0)" } ?? ""
        switch error.code {
        case .notPermitted:
            let needs = Self.permissions[open.service].map { " (it needs \($0); change it on \(host) with `\(cli) devices permissions`)" } ?? ""
            return CLIFailure(code: .failed, message: "\(host) refused \(capability) for this device\(needs)")
        case .unknownService, .unsupportedVersion:
            let same = offered.filter { $0.hasPrefix(open.service + "/") }
            let offers = same.isEmpty ? "" : "; it offers \(same.joined(separator: ", "))"
            return CLIFailure(code: .failed, message: "\(host) doesn't serve \(capability) to this device\(offers)")
        case .notFound:
            return CLIFailure(code: .notFound, message: "\(host): \(capability) \(open.topic): not found\(said)")
        default:
            return CLIFailure(code: .failed, message: "\(host) refused \(capability) \(open.topic) (\(error.code))\(said)")
        }
    }
}

/// The lines `belfry data` writes: one JSON object per line, keys sorted.
///
/// ```
/// {"data":{...},"epoch":"...","host":"yoyo","kind":"snapshot","seq":1,"service":"host","topic":"metrics","version":1}
/// ```
///
/// `data` is the service's payload exactly as the server sent it (a snapshot, or a
/// `DataEventBatch` for `kind` `events`). An `ended` line carries `reason` and `message` instead
/// of `data` and `seq`. Fields are only ever added.
public enum DataLine {
    struct Header: Encodable {
        var epoch: String
        var host: String
        var kind: String
        var seq: UInt64?
        var service: String
        var topic: String
        var version: Int
        var reason: String?
        var message: String?
    }

    /// A snapshot or events line around `json`, the payload's bytes.
    public static func update(kind: String, open: DataOpen, host: String, epoch: String, seq: UInt64, json: Data) -> String {
        let header = Header(epoch: epoch, host: host, kind: kind, seq: seq, service: open.service, topic: open.topic,
                            version: open.version)
        let body = (try? BelfryJSON.encoder().encode(header)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return "{\"data\":" + oneLine(json) + "," + body.dropFirst() + "\n"
    }

    /// The line written when the server ends the subscription.
    public static func ended(open: DataOpen, host: String, epoch: String, reason: String, message: String?) -> String {
        let header = Header(epoch: epoch, host: host, kind: "ended", service: open.service, topic: open.topic,
                            version: open.version, reason: reason, message: message)
        return ((try? BelfryJSON.encoder().encode(header)).map { String(decoding: $0, as: UTF8.self) } ?? "{}") + "\n"
    }

    /// `json` as one line of JSON: as sent when it already is, else re-encoded.
    static func oneLine(_ json: Data) -> String {
        if !json.contains(0x0A), !json.contains(0x0D), let first = json.first(where: { $0 > 0x20 }),
           first == UInt8(ascii: "{") || first == UInt8(ascii: "[") {
            return String(decoding: json, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        }
        guard let value = try? BelfryJSON.decoder().decode(JSONValue.self, from: json),
              let encoded = try? BelfryJSON.encoder().encode(value) else { return "null" }
        return String(decoding: encoded, as: UTF8.self)
    }
}
