// BelfryTests.swift

import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import Foundation
import Testing

@Suite struct StreamFrameTests {
    @Test(arguments: [
        StreamFrame.output(Data("hello\r\n".utf8)),
        .input(Data([0x1b, 0x5b, 0x41])),
        .resize(TerminalGrid(columns: 120, rows: 40, pixelWidth: 1440, pixelHeight: 960)),
        .geometry(TerminalGrid(columns: 80, rows: 24)),
        .exited(code: -9, runtimeMilliseconds: 86_400_123),
        .metadata(TerminalMetadata(title: "vim", workingDirectory: "/tmp")),
        .role(.observer),
        .error("nope"),
        .replay(Data("scrollback".utf8)),
        .replayEnd,
    ])
    func roundTrips(_ frame: StreamFrame) throws {
        #expect(try StreamFrame(decoding: frame.encoded()) == frame)
    }

    @Test func rejectsUnknownAndMalformed() {
        #expect(throws: StreamFrame.DecodeError.empty) { try StreamFrame(decoding: Data()) }
        #expect(throws: StreamFrame.DecodeError.unknownType(99)) { try StreamFrame(decoding: Data([99])) }
        #expect(throws: StreamFrame.DecodeError.malformed(3)) { try StreamFrame(decoding: Data([3, 0, 80, 0, 24])) }
    }
}

@Suite struct StreamGateTests {
    @Test func observerCannotSendInputOrResize() {
        for frame in [StreamFrame.input(Data("ls\n".utf8)), .resize(TerminalGrid(columns: 10, rows: 10))] {
            guard case .refuse = StreamGate.check(frame, role: .observer) else {
                Issue.record("observer frame \(frame) was forwarded")
                continue
            }
            #expect(StreamGate.check(frame, role: .controller) == .forward)
        }
    }

    @Test func serverFramesFromClientsAreRefused() {
        guard case .refuse = StreamGate.check(.output(Data()), role: .controller) else {
            Issue.record("client sent output and it was forwarded")
            return
        }
    }
}

@Suite struct ProtocolVersionTests {
    @Test func negotiatesHighestCommonVersion() {
        #expect(BelfryProtocolVersion.negotiate(local: 1...3, remote: 2...5) == 3)
        #expect(BelfryProtocolVersion.negotiate(local: 1...1, remote: 2...2) == nil)
    }
}

@Suite struct PairingCodeTests {
    let server = KeyPin(publicKeyBytes: Data("server".utf8))
    let client = KeyPin(publicKeyBytes: Data("client".utf8))
    let nonceA = Data(repeating: 1, count: 32)
    let nonceB = Data(repeating: 2, count: 32)

    @Test func sameInputsSameCode() {
        let a = PairingCode.derive(serverPin: server, clientPin: client, serverNonce: nonceA, clientNonce: nonceB)
        let b = PairingCode.derive(serverPin: server, clientPin: client, serverNonce: nonceA, clientNonce: nonceB)
        #expect(a == b)
        #expect(a.count == PairingCode.digits)
    }

    @Test func machineInTheMiddleChangesTheCode() {
        let attacker = KeyPin(publicKeyBytes: Data("attacker".utf8))
        let clientSees = PairingCode.derive(serverPin: attacker, clientPin: client, serverNonce: nonceA, clientNonce: nonceB)
        let serverSees = PairingCode.derive(serverPin: server, clientPin: attacker, serverNonce: nonceA, clientNonce: nonceB)
        #expect(clientSees != serverSees)
    }
}

@Suite struct ServerHelperTests {
    @Test func parsesQuery() {
        let items = BelfryServer.queryItems("terminal=abc%2D1&role=observer&flag")
        #expect(items["terminal"] == "abc-1")
        #expect(items["role"] == "observer")
        #expect(items["flag"] == "")
    }
}
