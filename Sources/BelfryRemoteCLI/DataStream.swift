// DataStream.swift

#if os(macOS)
import BelfryClient
import BelfryCLIKit
import BelfryIdentity
import BelfryProtocol
import Foundation

/// `belfry data` (issue 0162): one subscription on a `/v1/connect` data connection, as this
/// machine's paired device, written as `DataLine`s.
struct DataStream {
    let request: DataVerbRequest
    let target: DataTarget
    let context: CLIContext

    var cli: String { context.cliName }

    private struct Endpoint {
        /// Written as each line's `host` and named in errors.
        var label: String
        var url: URL
        var keyHash: String
        var isLocal: Bool
    }

    func run() async throws {
        let store = RemoteVerbs.store(variant: context.variant, environment: context.environment)
        let endpoint = try resolve(store)
        let identity: DeviceIdentity
        do {
            identity = try store.identity(name: context.localHostName() ?? ProcessInfo.processInfo.hostName)
        } catch {
            throw CLIFailure(code: .failed, message: "can't load this machine's client key: \(error)")
        }
        let client = BelfryClient(baseURL: endpoint.url, serverPin: KeyPin(hex: endpoint.keyHash), identity: identity)
        let connection: BelfryDataConnection
        do {
            connection = try await client.openDataConnection()
        } catch {
            throw connectFailure(error, endpoint)
        }
        defer { connection.close() }

        let subscription: BelfryDataSubscription<Data>
        do {
            subscription = try await connection.subscribe(request.open)
        } catch BelfryDataError.refused(let error) {
            throw request.refusal(error, host: endpoint.label, offered: connection.hello.capabilities, cli: cli)
        } catch BelfryDataError.disconnected(let end) {
            throw CLIFailure(code: .failed, message: "\(endpoint.label): the connection ended (\(Self.describe(end)))")
        }

        var written = 0
        do {
            for try await update in subscription {
                let kind = update.kind == .snapshot ? "snapshot" : "events"
                context.write(DataLine.update(kind: kind, open: request.open, host: endpoint.label, epoch: update.epoch,
                                              seq: update.seq, json: update.value))
                written += 1
                if let count = request.count, written >= count {
                    await subscription.close()
                    return
                }
            }
        } catch BelfryDataError.ended(let ended) {
            context.write(DataLine.ended(open: request.open, host: endpoint.label, epoch: connection.epoch,
                                         reason: ended.reason.rawValue, message: ended.message))
            if ended.reason == .targetEnded { return }
            let message = ended.message.map { ": \($0)" } ?? ""
            throw CLIFailure(code: .failed, message: "\(endpoint.label) ended \(request.capability) \(request.open.topic) (\(ended.reason))\(message)")
        } catch BelfryDataError.disconnected(let end) {
            throw CLIFailure(code: .failed, message: "\(endpoint.label): the connection ended (\(Self.describe(end))); run it again")
        }
    }

    private func resolve(_ store: BelfryClientStore) throws -> Endpoint {
        let hosts: PairedHosts
        do {
            hosts = try store.hosts()
        } catch {
            throw CLIFailure(code: .failed, message: "can't read the paired hosts: \(error)")
        }
        switch target {
        case .paired(let name):
            let host = try hosts.resolve(name, cli: cli)
            return Endpoint(label: host.name, url: host.url, keyHash: host.keyHash, isLocal: false)
        case .local(let server):
            // A paired entry for this server knows an address it answers on; else loopback, which
            // the default listener (every address) accepts. Either way only its key is trusted.
            let url = hosts.hosts.first { $0.keyHash.lowercased() == server.keyHash }?.url
                ?? URL(string: "https://127.0.0.1:\(server.apiPort)")!
            return Endpoint(label: server.name, url: url, keyHash: server.keyHash, isLocal: true)
        }
    }

    private func connectFailure(_ error: any Error, _ endpoint: Endpoint) -> CLIFailure {
        let pairing = endpoint.isLocal
            ? "pair this machine's client key with it once (`\(cli) pair`, then `\(cli) hosts pair 127.0.0.1`, in a terminal), or pass --host <name>"
            : "pair this device with it again (`\(cli) hosts pair`)"
        let place = endpoint.isLocal ? "the server here" : endpoint.label
        let reach = "can't reach \(place) at \(endpoint.url.absoluteString)"
        switch error {
        case BelfryDataError.disconnected(.policy(let reason)):
            return CLIFailure(code: .failed, message: "\(place) refused this device (\(reason.isEmpty ? "not paired" : reason)); \(pairing)")
        case BelfryDataError.disconnected(.http(let status)) where status == 404:
            return CLIFailure(code: .failed, message: "\(place) doesn't serve data connections (/v1/connect); update its Belfry")
        case BelfryDataError.disconnected(.failed(nil, let reason)):
            // A server turns an unpaired key away in the TLS handshake, before it can say why.
            return CLIFailure(code: .failed, message: "\(reach) (\(reason)); if it doesn't know this device, \(pairing)")
        case BelfryDataError.disconnected(let end):
            return CLIFailure(code: .failed, message: "\(reach): \(Self.describe(end))")
        case is BelfryDeviceRefused:
            return CLIFailure(code: .failed, message: "\(place) at \(endpoint.url.absoluteString) refused this device in the TLS handshake, most likely because it doesn't know it; \(pairing)")
        case BelfryClientError.unauthorized:
            return CLIFailure(code: .failed, message: "\(place) is bound to an account and needs its owner's sign-in, which `\(cli) data` can't give")
        case let error as URLError:
            return CLIFailure(code: .failed, message: "\(reach) (\(error.localizedDescription)); if it doesn't know this device, \(pairing)")
        default:
            return CLIFailure(code: .failed, message: "\(reach): \(error)")
        }
    }


    static func describe(_ end: BelfryDataConnectionEnd) -> String {
        switch end {
        case .closed: "closed"
        case .restarting(let reason): "the server is restarting" + (reason.isEmpty ? "" : ": \(reason)")
        case .policy(let reason): "refused" + (reason.isEmpty ? "" : ": \(reason)")
        case .permissionsChanged: "this device's permissions changed"
        case .protocolError(let code, let reason): "protocol error \(code)" + (reason.isEmpty ? "" : ": \(reason)")
        case .unauthorized: "the owner's sign-in is needed"
        case .http(let status): "HTTP \(status)"
        case .failed(let code, let reason): (code.map { "closed \($0)" } ?? "failed") + (reason.isEmpty ? "" : ": \(reason)")
        }
    }
}
#endif
