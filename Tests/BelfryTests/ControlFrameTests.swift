// ControlFrameTests.swift

import BelfryProtocol
@testable import BelfryServer
import Foundation
import Testing
#if os(macOS)
import BelfryShell
#endif

/// Issue 0194: every attached stream hears when the terminal's controller is set, replaced or
/// goes away.
@Suite(.timeLimit(.minutes(1)))
struct ControlFrameTests {
    let book = ClientIdentity(deviceName: "book", keyHash: "b00c")
    let air = ClientIdentity(deviceName: "air", keyHash: "a1a1")

    @Test func theWireShapeIsPinned() throws {
        #expect(ServerCapability.streamControl == "stream.control")
        let set = StreamFrame.control(TerminalControl(controller: "book", controlledBy: .device(name: "book", keyHash: "b00c")))
        let encoded = set.encoded()
        #expect(encoded.first == 20)
        let object = try #require(try JSONSerialization.jsonObject(with: encoded.dropFirst()) as? [String: Any])
        #expect(object["controller"] as? String == "book")
        #expect(object["controlledBy"] as? [String: String] == ["type": "device", "deviceName": "book", "keyHash": "b00c"])
        #expect(try StreamFrame(decoding: encoded) == set)

        let cleared = StreamFrame.control(.uncontrolled).encoded()
        #expect(cleared == Data([20]) + Data("{}".utf8))
        #expect(try StreamFrame(decoding: cleared) == .control(.uncontrolled))
        #expect(!TerminalControl.uncontrolled.isControlled)

        let newer = Data([20]) + Data(#"{"controller":"air","controlledBy":{"type":"local","client":"batty"},"since":1}"#.utf8)
        #expect(try StreamFrame(decoding: newer) == .control(TerminalControl(controller: "air", controlledBy: .local(client: "batty"))))
        #expect(throws: StreamFrame.DecodeError.malformed(20)) { try StreamFrame(decoding: Data([20]) + Data("[]".utf8)) }
        #expect(StreamGate.isLiveServerFrame(.control(.uncontrolled)))
    }

    #if os(macOS)
    private func control(_ frames: inout AsyncStream<StreamFrame>.Iterator, seen: inout [StreamFrame]) async throws -> TerminalControl {
        while let frame = await frames.next() {
            seen.append(frame)
            if case .control(let control) = frame { return control }
        }
        throw LoopbackError.streamEnded
    }

    @Test func observersHearTheControllerAttachBeReplacedAndDetach() async throws {
        let provider = ShellProviderTests().makeProvider()
        let info = try await provider.create(CreateTerminalRequest(command: "cat"), for: book)
        let observer = try await provider.attach(info.id, role: .observer, for: .local("kolo"))
        var observed = observer.frames.makeAsyncIterator()
        var seen: [StreamFrame] = []

        let first = try await provider.attach(info.id, role: .controller, for: book)
        var firstFrames = first.frames.makeAsyncIterator()
        #expect(try await control(&observed, seen: &seen) == TerminalControl(controller: "book", controlledBy: .device(name: "book", keyHash: "b00c")))

        let second = try await provider.attach(info.id, role: .controller, for: air)
        let byAir = TerminalControl(controller: "air", controlledBy: .device(name: "air", keyHash: "a1a1"))
        #expect(try await control(&observed, seen: &seen) == byAir)
        var demoted: [StreamFrame] = []
        #expect(try await control(&firstFrames, seen: &demoted) == byAir)
        #expect(demoted.contains(.role(.observer)))
        #expect(demoted.firstIndex(of: .role(.observer))! < demoted.count - 1)

        // The new controller learns its role from attaching, not from a control frame: its own
        // echoed input arrives with no control frame ahead of it.
        var secondFrames = second.frames.makeAsyncIterator()
        await second.receive(.input(Data("hi\n".utf8)))
        var own: [StreamFrame] = []
        var echoed = ""
        while !echoed.contains("hi"), let frame = await secondFrames.next() {
            own.append(frame)
            if case .output(let bytes) = frame { echoed += String(decoding: bytes, as: UTF8.self) }
        }
        #expect(echoed.contains("hi"))
        #expect(!own.contains { if case .control = $0 { true } else { false } })

        await second.detach()
        #expect(try await control(&observed, seen: &seen) == .uncontrolled)
        #expect(try await control(&firstFrames, seen: &demoted) == .uncontrolled)
        let after = try #require(await provider.terminals().first { $0.id == info.id })
        #expect(after.controller == nil && after.controlledBy == nil)

        try await provider.terminate(info.id, by: book)
    }

    @Test func releasingControlTellsTheObservers() async throws {
        let provider = ShellProviderTests().makeProvider()
        let batty = ClientIdentity.local("batty")
        let created = try await provider.create(CreateTerminalRequest(command: "cat"), for: batty)
        let observer = try await provider.attach(created.id, role: .observer, for: .local("kolo"))
        var observed = observer.frames.makeAsyncIterator()
        var seen: [StreamFrame] = []
        let controller = try await provider.attach(created.id, role: .controller, for: batty)
        #expect(try await control(&observed, seen: &seen) == TerminalControl(controller: "batty", controlledBy: .local(client: "batty")))

        try await provider.releaseControl(created.id)
        #expect(try await control(&observed, seen: &seen) == .uncontrolled)
        var last: StreamFrame?
        for await frame in controller.frames { last = frame }
        #expect(last == .error(BelfryCloseReason.detached))

        try await provider.terminate(created.id, by: batty)
    }

    @Test func anObserverLeavingChangesNothing() async throws {
        let provider = ShellProviderTests().makeProvider()
        let created = try await provider.create(CreateTerminalRequest(command: "cat"), for: book)
        let watcher = try await provider.attach(created.id, role: .observer, for: .local("kolo"))
        var watched = watcher.frames.makeAsyncIterator()
        var seen: [StreamFrame] = []
        let leaving = try await provider.attach(created.id, role: .observer, for: air)
        await leaving.detach()
        // The next control frame the watcher gets is the one for this attach, not one for the
        // observer that left.
        _ = try await provider.attach(created.id, role: .controller, for: book)
        #expect(try await control(&watched, seen: &seen) == TerminalControl(controller: "book", controlledBy: .device(name: "book", keyHash: "b00c")))
        try await provider.terminate(created.id, by: book)
    }
    #endif
}
