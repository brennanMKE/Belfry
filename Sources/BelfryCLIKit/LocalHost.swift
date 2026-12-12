// LocalHost.swift

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation
#if canImport(SystemConfiguration)
import SystemConfiguration
#endif

/// What `tailscale status --json` and `tailscale serve status --json` said, read only; the
/// executables run them (BelfryShell's `TailscaleCLI`), the CLI library only reads the JSON.
public struct TailscaleSnapshot: Sendable, Equatable {
    public var status: Data?
    public var serve: Data?

    public init(status: Data? = nil, serve: Data? = nil) {
        self.status = status
        self.serve = serve
    }

    /// This machine's tailnet name without the trailing dot, e.g. `mini.tail1234.ts.net`.
    public var dnsName: String? {
        guard let status, let object = try? JSONSerialization.jsonObject(with: status) as? [String: Any],
              let me = object["Self"] as? [String: Any], let name = me["DNSName"] as? String else { return nil }
        let trimmed = name.hasSuffix(".") ? String(name.dropLast()) : name
        return trimmed.isEmpty ? nil : trimmed
    }

    public enum ServeMapping: String, Sendable, Encodable {
        /// `https://<name>:<tailnet port>` proxies to `http://127.0.0.1:<web port>`.
        case mapped
        /// The tailnet port is served, but to something else.
        case elsewhere
        case notMapped
        /// No serve status to read.
        case unknown
    }

    /// Whether `tailscale serve` maps `tailnetPort` to the loopback `webPort`.
    public func serveMapping(tailnetPort: UInt16, webPort: UInt16) -> ServeMapping {
        guard let serve, let object = try? JSONSerialization.jsonObject(with: serve) as? [String: Any] else { return .unknown }
        let web = object["Web"] as? [String: Any] ?? [:]
        var served = false
        for (hostPort, value) in web {
            let port = hostPort.split(separator: ":").last.flatMap { UInt16($0) } ?? 443
            guard port == tailnetPort else { continue }
            served = true
            let handlers = (value as? [String: Any])?["Handlers"] as? [String: Any] ?? [:]
            for handler in handlers.values {
                guard let proxy = (handler as? [String: Any])?["Proxy"] as? String,
                      let url = URL(string: proxy.contains("://") ? proxy : "http://\(proxy)") else { continue }
                if ["127.0.0.1", "localhost"].contains(url.host ?? ""), url.port.map(UInt16.init) == webPort { return .mapped }
            }
        }
        return served ? .elsewhere : .notMapped
    }
}

enum LocalHost {
    /// The Bonjour host name (`scutil --get LocalHostName`), without `.local`.
    @Sendable static func bonjourName() -> String? {
        #if canImport(SystemConfiguration)
        if let name = SCDynamicStoreCopyLocalHostName(nil) as String?, !name.isEmpty { return name }
        #endif
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count) == 0 else { return nil }
        let name = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return name.split(separator: ".").first.map(String.init)
    }

    /// Whether a TCP connect to 127.0.0.1:`port` is accepted. Loopback answers at once.
    @Sendable static func isListening(_ port: UInt16) -> Bool {
        #if canImport(Glibc)
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
    }

    /// `name` beside this executable (symlinks resolved), when it is there.
    static func sibling(_ name: String) -> String? {
        guard let folder = Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent() else { return nil }
        let path = folder.appendingPathComponent(name).path
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }
}
