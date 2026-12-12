// DeviceAddresses.swift

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation

/// One address an interface has, as `getifaddrs` lists it.
public struct InterfaceAddress: Sendable, Equatable {
    public var interface: String
    /// Numeric, without a scope (`192.168.1.20`, `fd00::5`).
    public var address: String

    public init(interface: String, address: String) {
        self.interface = interface
        self.address = address
    }

    public var isIPv6: Bool { address.contains(":") }
}

/// Where a device reaches this machine's paired-device API (issue 0107): `host:port` strings in
/// the order to try them, the first recommended.
public struct DeviceAddresses: Sendable, Equatable, Encodable {
    public struct Address: Sendable, Equatable, Encodable {
        public enum Kind: String, Sendable, Encodable {
            case tailnetName, tailnetIPv4, tailnetIPv6, bonjour, lanIPv4, lanIPv6
        }

        /// `host:port`, an IPv6 host in brackets.
        public var address: String
        public var kind: Kind
        public var recommended: Bool

        public init(address: String, kind: Kind, recommended: Bool) {
            self.address = address
            self.kind = kind
            self.recommended = recommended
        }

        public var label: String {
            switch kind {
            case .tailnetName: "tailnet name"
            case .tailnetIPv4: "tailnet IPv4"
            case .tailnetIPv6: "tailnet IPv6"
            case .bonjour: "Bonjour, same network"
            case .lanIPv4: "LAN IPv4"
            case .lanIPv6: "LAN IPv6"
            }
        }
    }

    public var port: UInt16
    public var addresses: [Address]
    /// Whether `tailscale status` was read and Tailscale is running.
    public var tailscale: Bool
    /// Why there are no tailnet addresses, when there aren't.
    public var tailscaleNote: String?

    public init(port: UInt16, addresses: [Address], tailscale: Bool, tailscaleNote: String?) {
        self.port = port
        self.addresses = addresses
        self.tailscale = tailscale
        self.tailscaleNote = tailscaleNote
    }

    public var recommended: String? { addresses.first?.address }

    /// The addresses for `port`: the tailnet MagicDNS name, the tailnet IPs (IPv4, then IPv6), then
    /// `<bonjourName>.local` (pass nil where there is no Bonjour) and the LAN IPv4s (IPv6 only
    /// when there is no IPv4).
    /// Loopback, link-local, tailnet and container or VPN interfaces are left out of the LAN.
    public static func make(port: UInt16, tailnet: TailnetStatus?, tailscaleNote: String? = nil,
                            interfaces: [InterfaceAddress], bonjourName: String?) -> DeviceAddresses {
        var hosts: [(String, Address.Kind)] = []
        if let me = tailnet?.me {
            if !me.dnsName.isEmpty { hosts.append((me.dnsName, .tailnetName)) }
            hosts += me.addresses.filter { !$0.contains(":") }.map { ($0, .tailnetIPv4) }
            hosts += me.addresses.filter { $0.contains(":") }.map { ($0, .tailnetIPv6) }
        }
        if let bonjourName, !bonjourName.isEmpty { hosts.append(("\(bonjourName).local", .bonjour)) }
        let lan = interfaces.filter { isLAN($0) }
        let lanIPv4 = lan.filter { !$0.isIPv6 }
        hosts += lanIPv4.map { ($0.address, .lanIPv4) }
        // A Mac has a handful of rotating temporary IPv6 addresses; list them only when there is
        // no IPv4 to give.
        if lanIPv4.isEmpty { hosts += lan.filter(\.isIPv6).map { ($0.address, .lanIPv6) } }
        var seen = Set<String>()
        var addresses: [Address] = []
        for (host, kind) in hosts where seen.insert(host.lowercased()).inserted {
            addresses.append(Address(address: hostPort(host, port), kind: kind, recommended: addresses.isEmpty))
        }
        return DeviceAddresses(port: port, addresses: addresses, tailscale: tailnet != nil,
                               tailscaleNote: tailnet == nil ? (tailscaleNote ?? "Tailscale isn't available") : nil)
    }

    /// Reads `tailscale status --json` bytes: the status, or why there is none.
    public static func tailnet(fromStatusJSON json: Data?) -> (TailnetStatus?, String?) {
        guard let json else { return (nil, "Tailscale isn't available (no tailscale command, or it didn't answer)") }
        do {
            return (try TailnetStatus(json: json), nil)
        } catch TailnetStatus.ParseError.notRunning(let state) {
            return (nil, "Tailscale isn't running (\(state))")
        } catch {
            return (nil, "Tailscale's status couldn't be read")
        }
    }

    public static func hostPort(_ host: String, _ port: UInt16) -> String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    static let skippedInterfacePrefixes = [
        "lo", "docker", "br-", "veth", "virbr", "vnet", "vmnet", "vboxnet", "cni", "flannel", "cali", "weave", "lxc", "lxd",
        "podman", "kube", "tailscale", "utun", "tun", "tap", "wg", "zt", "awdl", "llw", "anpi", "bridge", "gif", "stf", "ipsec",
    ]

    /// Whether a device on the same network could reach `entry`.
    static func isLAN(_ entry: InterfaceAddress) -> Bool {
        let name = entry.interface.lowercased()
        if skippedInterfacePrefixes.contains(where: { name.hasPrefix($0) }) { return false }
        let address = entry.address.lowercased()
        if entry.isIPv6 {
            if address == "::1" || address == "::" { return false }
            if ["fe8", "fe9", "fea", "feb"].contains(where: { address.hasPrefix($0) }) { return false }
            if address.hasPrefix("fd7a:115c:a1e0:") { return false }
            return true
        }
        let octets = address.split(separator: ".").compactMap { UInt8($0) }
        guard octets.count == 4 else { return false }
        if octets[0] == 127 || octets[0] == 0 { return false }
        if octets[0] == 169 && octets[1] == 254 { return false }
        if octets[0] == 100 && (64...127).contains(octets[1]) { return false }
        return true
    }

    /// Lines for a terminal: each address with what it is, the first marked recommended.
    public func lines(indent: String = "  ") -> [String] {
        let width = addresses.map(\.address.count).max() ?? 0
        return addresses.map { entry in
            indent + entry.address.padding(toLength: width, withPad: " ", startingAt: 0)
                + "  (\(entry.recommended ? "recommended: " : "")\(entry.label))"
        }
    }

    /// What a person is told once pairing is open: where to add the server, the next step in
    /// Batty, that a PIN comes, and how this ends. `until` is the window's end ("9:54 PM");
    /// `urlsCommand` prints the addresses again. `addresses` nil: the device API is off.
    public static func pairingHeader(_ addresses: DeviceAddresses?, until: String, urlsCommand: String) -> String {
        var lines = ["Pairing is open until \(until).", ""]
        if let addresses {
            if !addresses.tailscale {
                lines.append("\(addresses.tailscaleNote ?? "Tailscale isn't available"), so only this network's addresses are listed.")
            }
            if let first = addresses.recommended {
                lines.append("Add this server on the other device at:")
                lines += addresses.lines()
                lines.append("")
                lines.append("In Batty: Settings › Remote Terminals › Add Server…, enter \(first)")
            } else {
                lines.append("No address found for the device API (port \(addresses.port)); `\(urlsCommand)` lists them.")
                lines.append("In Batty: Settings › Remote Terminals › Add Server…, enter this machine's name or IP, port \(addresses.port)")
            }
            lines.append("A 4-digit PIN will appear here when the device connects.")
        } else {
            lines.append("This server's device API is off, so no device can reach it to pair; restart it without --api-off.")
        }
        lines.append("")
        lines.append(waitingLine)
        return lines.joined(separator: "\n") + "\n\n"
    }

    public static let waitingLine = "Waiting for a device. This ends by itself when the device pairs or the window closes. "
        + "Ctrl-C closes the pairing window only; the server keeps running."

    /// "2-minute", "90-second".
    public static func windowAdjective(seconds: Int) -> String {
        if seconds >= 60, seconds % 60 == 0 { return "\(seconds / 60)-minute" }
        return "\(seconds)-second"
    }

    /// "2 minutes", "1 minute", "90 seconds".
    public static func windowLength(seconds: Int) -> String {
        if seconds >= 60, seconds % 60 == 0 {
            let minutes = seconds / 60
            return "\(minutes) minute\(minutes == 1 ? "" : "s")"
        }
        return "\(seconds) second\(seconds == 1 ? "" : "s")"
    }
}

public enum NetworkInterfaces {
    /// Every IPv4 and IPv6 address of every interface that is up, unfiltered; empty when
    /// `getifaddrs` fails.
    public static func current() -> [InterfaceAddress] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else {
            BelfryLogging.logger("network").error("getifaddrs failed: \(errno)")
            return []
        }
        defer { freeifaddrs(head) }
        var found: [InterfaceAddress] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let socketAddress = entry.pointee.ifa_addr, (entry.pointee.ifa_flags & UInt32(IFF_UP)) != 0 else { continue }
            let family = Int32(socketAddress.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            let ok: Bool = if family == AF_INET {
                socketAddress.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in
                    var address = pointer.pointee.sin_addr
                    return inet_ntop(AF_INET, &address, &buffer, socklen_t(buffer.count)) != nil
                }
            } else {
                socketAddress.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in
                    var address = pointer.pointee.sin6_addr
                    return inet_ntop(AF_INET6, &address, &buffer, socklen_t(buffer.count)) != nil
                }
            }
            guard ok else { continue }
            let address = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            found.append(InterfaceAddress(interface: String(cString: entry.pointee.ifa_name), address: address))
        }
        return found
    }
}
