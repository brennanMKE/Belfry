// TailnetStatus+Discovery.swift

#if canImport(Security)
import BelfryProtocol
import Foundation

extension TailnetStatus {
    /// Candidate servers on `port`, one per peer from `candidatePeers`.
    public func candidates(port: UInt16, sameUserOnly: Bool = true, onlineOnly: Bool = true) -> [DiscoveredServer] {
        candidatePeers(sameUserOnly: sameUserOnly, onlineOnly: onlineOnly).compactMap { peer in
            guard let host = peer.host else { return nil }
            return DiscoveredServer(name: peer.hostName.isEmpty ? host : peer.hostName, host: host, port: port,
                                    source: .tailnet(login: peer.login), txt: nil)
        }
    }
}
#endif
