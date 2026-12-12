// PlatformTests.swift

import BelfryProtocol
import Foundation
import Testing

@Suite struct PlatformTests {
    /// `ServerInfo` as it was before `platform` and `capabilities`.
    struct OldServerInfo: Codable, Equatable {
        var name: String
        var serverVersion: String
        var protocolMin: Int
        var protocolMax: Int
        var keyHash: String
        var account: AccountRequirements?
    }

    static let platform = ServerPlatform(os: .linux, osVersion: "6.8.0", architecture: "x86_64", hostName: "cameron")

    @Test func anOldClientReadsANewServersInfo() throws {
        let new = ServerInfo(name: "cameron", serverVersion: "belfry-host", keyHash: "ab", platform: Self.platform, capabilities: [])
        let data = try BelfryJSON.encoder().encode(new)
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains("\"platform\":{") && text.contains("\"os\":\"linux\"") && text.contains("\"capabilities\":[]"))
        let old = try BelfryJSON.decoder().decode(OldServerInfo.self, from: data)
        #expect(old == OldServerInfo(name: "cameron", serverVersion: "belfry-host", protocolMin: 1, protocolMax: 1, keyHash: "ab"))
        #expect(try BelfryJSON.decoder().decode(ServerInfo.self, from: data) == new)
    }

    @Test func aNewClientReadsAnOldServersInfo() throws {
        let data = try BelfryJSON.encoder().encode(OldServerInfo(name: "mini", serverVersion: "0", protocolMin: 1, protocolMax: 1, keyHash: "cd"))
        let info = try BelfryJSON.decoder().decode(ServerInfo.self, from: data)
        #expect(info == ServerInfo(name: "mini", serverVersion: "0", keyHash: "cd"))
        #expect(info.platform == nil && info.capabilities == nil)
        #expect(!String(decoding: try BelfryJSON.encoder().encode(info), as: UTF8.self).contains("platform"))
    }

    @Test func capabilitiesRoundTripWithDialectsAndUnknownNames() throws {
        let names = ["host/1", "processes/1", "git/1", "files/1", "logs/1+macos", "terminals/1", "telepathy/3+vulcan"]
        let info = ServerInfo(name: "cameron", serverVersion: "belfry-host", keyHash: "ab", capabilities: names)
        let data = try BelfryJSON.encoder().encode(info)
        #expect(!String(decoding: data, as: UTF8.self).contains("feeds"))
        #expect(try BelfryJSON.decoder().decode(ServerInfo.self, from: data).capabilities == names)
    }

    @Test func theRetiredFeedsKeyIsIgnored() throws {
        let json = #"{"name":"mini","serverVersion":"0","protocolMin":1,"protocolMax":1,"keyHash":"cd","feeds":[]}"#
        let info = try BelfryJSON.decoder().decode(ServerInfo.self, from: Data(json.utf8))
        #expect(info.capabilities == nil)
    }

    @Test func anUnknownOSDecodesAndRoundTrips() throws {
        let json = #"{"os":"freebsd","osVersion":"14.1","architecture":"arm64","hostName":"bsd"}"#
        let platform = try BelfryJSON.decoder().decode(ServerPlatform.self, from: Data(json.utf8))
        #expect(platform.os == .other("freebsd") && platform.os.rawValue == "freebsd")
        #expect(try BelfryJSON.decoder().decode(ServerPlatform.self, from: BelfryJSON.encoder().encode(platform)) == platform)
        #expect(ServerOS(rawValue: "macOS") == .macOS && ServerOS(rawValue: "linux") == .linux)
        #expect(ServerOS.macOS.rawValue == "macOS" && ServerOS.linux.rawValue == "linux")
    }

    @Test func currentDescribesThisMachine() {
        let current = ServerPlatform.current()
        let version = ProcessInfo.processInfo.operatingSystemVersion
        #if os(macOS)
        let os = ServerOS.macOS
        #else
        let os = ServerOS.linux
        #endif
        #expect(current.os == os)
        #expect(current.osVersion == "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)")
        #expect(["arm64", "x86_64"].contains(current.architecture))
        #expect(!current.hostName.isEmpty && !current.hostName.contains("\0"))
        #expect(current.summary.hasPrefix("\(os.rawValue) \(current.osVersion) \(current.architecture) on "))
    }
}
