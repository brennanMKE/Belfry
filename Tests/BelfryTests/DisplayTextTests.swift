// DisplayTextTests.swift

@testable import BelfryCLIKit
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import Foundation
import Testing

@Suite struct DisplayTextTests {
    static let hostile = [
        "evil\u{1B}[2J\u{1B}[H",          // ESC: clear screen, home
        "evil\u{9B}2J",                   // C1 CSI
        "evil\u{1B}]0;title\u{07}",       // OSC title, BEL
        "evil\u{1B}]52;c;aGk=\u{1B}\\",   // OSC 52 clipboard
        "evil\u{7F}",                     // DEL
        "evil\u{202E}txt.exe",            // bidi override
        "evil\u{2066}x\u{2069}",          // bidi isolate
        "evil\u{2028}Paired",             // line separator
        "evil\u{2029}Paired",             // paragraph separator
        "evil\rPaired",
        "evil\nPaired",
        "evil\u{FEFF}",
    ]

    @Test func everyHostileNameIsUnsafeAndComesOutSafe() {
        for name in Self.hostile {
            #expect(!DisplayText.isSafe(name), "\(name.debugDescription)")
            let shown = DisplayText.oneLine(name)
            #expect(DisplayText.isSafe(shown), "\(shown.debugDescription)")
            #expect(Format.oneLine(name) == shown)
            #expect(DisplayText.isSafe(LogText.name(name)))
        }
    }

    @Test func runsOfUnsafeCharactersBecomeOneSpace() {
        #expect(DisplayText.oneLine("a\r\n\tb") == "a b")
        #expect(DisplayText.oneLine("a\u{1B}[2Jb") == "a [2Jb")
        #expect(DisplayText.oneLine("plain") == "plain")
    }

    @Test func emojiSequencesAndAccentsAreKept() {
        for name in ["Brennan\u{2019}s iPhone", "Caf\u{E9}", "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} family", "\u{65E5}\u{672C}"] {
            #expect(DisplayText.isSafe(name))
            #expect(DisplayText.oneLine(name) == name)
            #expect(DeviceName.problem(with: name) == nil)
        }
    }

    @Test func deviceNamesWithControlsAreRefused() {
        for name in Self.hostile { #expect(DeviceName.problem(with: name) != nil, "\(name.debugDescription)") }
        #expect(DeviceName.problem(with: "") != nil)
        #expect(DeviceName.problem(with: String(repeating: "a", count: 65)) != nil)
        #expect(DeviceName.problem(with: String(repeating: "a", count: 64)) == nil)
    }

    @Test func thePairingScreenShowsAStoredHostileNameSafely() {
        let pin = LocalPINPairing(id: "p1", deviceName: "evil\u{1B}[2JPaired \u{9B}1m", keyHash: String(repeating: "ab", count: 32),
                                  pin: "1234", triesLeft: 3, pinsLeft: 2)
        let screen = Command.describePINChange(from: nil, to: pin) + Command.describe(
            LocalPairingState(open: true, expiresAt: Date(timeIntervalSince1970: 0), pin: pin))
        #expect(!screen.unicodeScalars.contains { $0.value == 0x1B || $0.value == 0x9B })
        #expect(!Command.describeEnding(.paired(pin.deviceName), windowSeconds: 120).unicodeScalars.contains { $0.value == 0x1B })
    }

    @Test func listRowsShowCreatorsAndTitlesSafely() {
        let creator = TerminalCreator.device(name: "evil\u{1B}]0;x\u{07}", keyHash: "ab")
        #expect(DisplayText.isSafe(Format.creator(creator)))
        #expect(Format.creatorName(creator).map(DisplayText.isSafe) == true)
    }

    @Test func startPINRefusesANameWithControlCharacters() async throws {
        let server = try DeviceIdentity.ephemeral(name: "mini")
        let client = try DeviceIdentity.ephemeral(name: "book")
        let coordinator = PairingCoordinator(serverName: "mini", serverPin: server.pin, devices: InMemoryPairedDeviceStore(),
                                             serverPublicKey: server.publicKeyBytes, schedulesExpiry: false)
        await coordinator.open()
        await #expect(throws: PINPairingFailure.invalidRequest("device name must be one line without control or format characters")) {
            _ = try await coordinator.startPIN(PINPairingStartRequest(deviceName: "evil\u{1B}[2J"), connectionKey: client.publicKeyBytes)
        }
        #expect(await coordinator.currentPIN == nil)
        _ = try await coordinator.startPIN(PINPairingStartRequest(deviceName: "  MacBook \n"), connectionKey: client.publicKeyBytes)
        #expect(await coordinator.pinRequest?.deviceName == "MacBook")
    }
}
