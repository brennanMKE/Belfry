// OutputKeptTests.swift

#if os(macOS)
@testable import BelfryCLIKit
@testable import BelfryHost
import BelfryProtocol
@testable import BelfryServer
@testable import BelfryShell
import Foundation
import os
import Testing

/// Issue 0192: how much output belfry-host keeps per terminal is a setting in `limits.json`, and
/// `ServerInfo` says it.
@Suite(.timeLimit(.minutes(1))) struct OutputKeptTests {
    let logger = Logger(subsystem: "co.sstools.Belfry.tests", category: "limits")

    @Test func theHostKeepsFourMiBByDefaultAndSaysSo() async throws {
        try await RunningHost.with { running in
            #expect(running.host.provider.outputKeptBytes == 4 << 20)
            #expect(running.host.api?.servedInfo.outputKeptBytes == 4 << 20)
            #expect(running.host.api?.servedInfo.offers(ServerCapability.streamModes) == true)
            #expect(running.host.api?.servedInfo.offers(ServerCapability.streamInputProgress) == true)
            let local = try await rawRequest(running.host.configuration.socketPath, .get, BelfryPaths.info)
            let info = try BelfryJSON.decoder().decode(ServerInfo.self, from: local.body)
            #expect(info.outputKeptBytes == 4 << 20 && info.offers(ServerCapability.streamModes))
        }
    }

    @Test func theSettingIsReadAtStartAndKeptWhenAnotherLimitChanges() async throws {
        try await RunningHost.with(prepare: { folder in
            try HostLimitSettings(outputKeptBytes: 16 << 20).save(to: HostLimitSettings.url(in: URL(fileURLWithPath: folder)))
        }) { running in
            #expect(running.host.provider.outputKeptBytes == 16 << 20)
            #expect(running.host.api?.servedInfo.outputKeptBytes == 16 << 20)
            let admin = UnixSocketLocalTierClient(socketPath: running.host.configuration.socketPath, client: BelfryLocalAdmin.client)
            _ = try await admin.setTerminalLimits(LocalTerminalLimitsRequest(activePerCreator: 100))
            let url = HostLimitSettings.url(in: URL(fileURLWithPath: running.folder))
            #expect(try HostLimitSettings.load(from: url) == HostLimitSettings(activePerCreator: 100, outputKeptBytes: 16 << 20))
        }
    }

    @Test func aValueOutOfBoundsKeepsTheDefault() {
        for value in [0, (64 << 10) - 1, (16 << 20) + 1] {
            #expect(HostLimitSettings(outputKeptBytes: value).outputKept(4 << 20, logger: logger) == 4 << 20)
        }
        #expect(HostLimitSettings(outputKeptBytes: 64 << 10).outputKept(4 << 20, logger: logger) == 64 << 10)
        #expect(HostLimitSettings().outputKept(4 << 20, logger: logger) == 4 << 20)
    }
}
#endif
