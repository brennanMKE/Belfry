// TailnetStatus.swift

import Foundation

/// The parts of `tailscale status --json` discovery needs. Belfry never runs `tailscale`
/// itself: the host app (or `belfry-host`) runs it, or asks the Tailscale LocalAPI
/// (`/localapi/v0/status` returns the same JSON), and hands the bytes in.
public struct TailnetStatus: Sendable, Equatable {
    public struct Node: Sendable, Hashable {
        public var hostName: String
        /// MagicDNS name without the trailing dot; empty when MagicDNS is off.
        public var dnsName: String
        public var addresses: [String]
        public var userID: Int64
        /// The owner's login, when the status names it.
        public var login: String?
        public var os: String?
        public var online: Bool

        public init(hostName: String, dnsName: String, addresses: [String], userID: Int64, login: String?,
                    os: String? = nil, online: Bool) {
            self.hostName = hostName
            self.dnsName = dnsName
            self.addresses = addresses
            self.userID = userID
            self.login = login
            self.os = os
            self.online = online
        }

        /// Where to reach the node: its MagicDNS name, else its first IPv4 address, else any.
        public var host: String? {
            if !dnsName.isEmpty { return dnsName }
            return addresses.first { !$0.contains(":") } ?? addresses.first
        }
    }

    public enum ParseError: Error, Equatable {
        case notTailscaleStatus
        /// Tailscale is installed but not running or not signed in.
        case notRunning(backendState: String)
    }

    public var me: Node
    public var peers: [Node]

    public init(me: Node, peers: [Node]) {
        self.me = me
        self.peers = peers
    }

    public init(json: Data) throws {
        let raw: RawStatus
        do {
            raw = try JSONDecoder().decode(RawStatus.self, from: json)
        } catch {
            throw ParseError.notTailscaleStatus
        }
        if let state = raw.BackendState, state != "Running" { throw ParseError.notRunning(backendState: state) }
        guard let me = raw.Self else { throw ParseError.notTailscaleStatus }
        let users = raw.User ?? [:]
        func node(_ peer: RawNode) -> Node {
            let dns = peer.DNSName ?? ""
            return Node(hostName: peer.HostName ?? "", dnsName: dns.hasSuffix(".") ? String(dns.dropLast()) : dns,
                        addresses: peer.TailscaleIPs ?? [], userID: peer.UserID ?? 0,
                        login: peer.UserID.flatMap { users[String($0)]?.LoginName }, os: peer.OS,
                        online: peer.Online ?? false)
        }
        self.me = node(me)
        self.peers = (raw.Peer ?? [:]).values.map(node).sorted { ($0.dnsName, $0.hostName) < ($1.dnsName, $1.hostName) }
    }

    /// The peers worth probing for a Belfry server: owned by the same tailnet user as this Mac
    /// (so shared-in nodes, tagged nodes and other people's devices are left out) and online.
    /// Being on the tailnet is not trust; a candidate still has to be paired.
    public func candidatePeers(sameUserOnly: Bool = true, onlineOnly: Bool = true) -> [Node] {
        peers.filter { peer in
            (!sameUserOnly || (peer.userID != 0 && peer.userID == me.userID)) && (!onlineOnly || peer.online)
                && peer.host != nil
        }
    }

    /// Candidate servers on `port`, one per peer from `candidatePeers`.
    public func candidates(port: UInt16, sameUserOnly: Bool = true, onlineOnly: Bool = true) -> [DiscoveredServer] {
        candidatePeers(sameUserOnly: sameUserOnly, onlineOnly: onlineOnly).compactMap { peer in
            guard let host = peer.host else { return nil }
            return DiscoveredServer(name: peer.hostName.isEmpty ? host : peer.hostName, host: host, port: port,
                                    source: .tailnet(login: peer.login), txt: nil)
        }
    }
}

private struct RawStatus: Decodable {
    var BackendState: String?
    var `Self`: RawNode?
    var Peer: [String: RawNode]?
    var User: [String: RawUser]?
}

private struct RawNode: Decodable {
    var HostName: String?
    var DNSName: String?
    var TailscaleIPs: [String]?
    var UserID: Int64?
    var OS: String?
    var Online: Bool?
}

private struct RawUser: Decodable {
    var LoginName: String?
}
