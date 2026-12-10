// Platform.swift

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation

/// The operating system a server runs. Decodes any string, so an older client keeps working when a
/// newer server names an OS it doesn't know.
public enum ServerOS: Sendable, Hashable, Codable, RawRepresentable, CustomStringConvertible {
    case macOS
    case linux
    case other(String)

    public init(rawValue: String) {
        switch rawValue {
        case "macOS": self = .macOS
        case "linux": self = .linux
        default: self = .other(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .macOS: "macOS"
        case .linux: "linux"
        case .other(let value): value
        }
    }

    public init(from decoder: any Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }
}

/// What a server runs on, in `ServerInfo.platform`.
public struct ServerPlatform: Codable, Sendable, Hashable {
    public var os: ServerOS
    /// `major.minor.patch`.
    public var osVersion: String
    /// `arm64` or `x86_64`.
    public var architecture: String
    public var hostName: String

    public init(os: ServerOS, osVersion: String, architecture: String, hostName: String) {
        self.os = os
        self.osVersion = osVersion
        self.architecture = architecture
        self.hostName = hostName
    }

    /// The running system. Uses `gethostname`, not `ProcessInfo.hostName`, which can wait on DNS.
    public static func current() -> ServerPlatform {
        #if os(macOS)
        let os = ServerOS.macOS
        #elseif os(Linux)
        let os = ServerOS.linux
        #else
        let os = ServerOS.other("unknown")
        #endif
        #if arch(arm64)
        let architecture = "arm64"
        #elseif arch(x86_64)
        let architecture = "x86_64"
        #else
        let architecture = "unknown"
        #endif
        let version = ProcessInfo.processInfo.operatingSystemVersion
        var buffer = [CChar](repeating: 0, count: 256)
        let host = gethostname(&buffer, buffer.count - 1) == 0
            ? String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) : ""
        return ServerPlatform(os: os, osVersion: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)",
                              architecture: architecture, hostName: host)
    }

    /// One line for people: `macOS 26.0.0 arm64 on mini`.
    public var summary: String {
        "\(os) \(osVersion) \(architecture)" + (hostName.isEmpty ? "" : " on \(hostName)")
    }
}
