// PromptFormatTests.swift

#if os(macOS)
import BelfryProtocol
@testable import BelfryServer
import Foundation
import Testing

/// What promptwatch's final format 1 added after the first draft (issue 0278): confidence, reason,
/// programs without a PID, and which lines a `ready` lists.
@Suite(.timeLimit(.minutes(1))) struct PromptFormatTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// The Windows project's `issues/0026/sample-events-sessions.jsonl` at 1d40490.
    static let sessions = #"""
{"v":1,"event":"ready","time":"2026-12-29T21:00:00.000Z"}
{"v":1,"event":"appeared","time":"2026-12-29T21:01:00.000Z","id":"p-b10000000001","firstSeen":"2026-12-29T21:01:00.000Z","kind":"privacy","confidence":"possible","state":"visible","window":{"number":4901,"ownerPid":402,"ownerStart":1798470000000000}}
{"v":1,"event":"updated","time":"2026-12-29T21:01:01.200Z","id":"p-b10000000001","kind":"camera","confidence":"certain","permission":"kTCCServiceCamera","accessing":{"pid":920,"start":1798578060000000,"name":"sample-tool","path":"/usr/local/bin/sample-tool","parents":[{"pid":790,"start":1798576000000000},{"pid":655,"start":1798575000000000}]},"requesting":{"pid":920,"start":1798578060000000,"name":"sample-tool","path":"/usr/local/bin/sample-tool"},"responsible":{"pid":655,"start":1798575000000000,"name":"Example","path":"/Applications/Example.app/Contents/MacOS/Example","identifier":"com.example.host"}}
{"v":1,"event":"appeared","time":"2026-12-29T21:02:00.000Z","id":"p-b20000000002","firstSeen":"2026-12-29T21:02:00.000Z","kind":"keychain-or-password","confidence":"certain","state":"visible","window":{"number":4902,"ownerPid":733,"ownerStart":1798578120000000}}
{"v":1,"event":"updated","time":"2026-12-29T21:02:01.300Z","id":"p-b20000000002","kind":"password","permission":"system.privilege.admin","accessing":{"pid":931,"start":1798578119000000,"name":"sample-installer","path":"/usr/local/bin/sample-installer","parents":[{"pid":790,"start":1798576000000000},{"pid":655,"start":1798575000000000}]}}
{"v":1,"event":"cleared","time":"2026-12-29T21:05:00.000Z","id":"p-b10000000001"}
{"v":1,"event":"blind","time":"2026-12-29T21:05:00.000Z","reason":"session-not-in-front"}
{"v":1,"event":"appeared","time":"2026-12-29T21:05:00.000Z","id":"p-b20000000002","firstSeen":"2026-12-29T21:02:00.000Z","kind":"password","confidence":"certain","permission":"system.privilege.admin","state":"visible","window":{"number":4902,"ownerPid":733,"ownerStart":1798578120000000},"accessing":{"pid":931,"start":1798578119000000,"name":"sample-installer","path":"/usr/local/bin/sample-installer","parents":[{"pid":790,"start":1798576000000000},{"pid":655,"start":1798575000000000}]}}
{"v":1,"event":"ready","time":"2026-12-29T21:05:00.000Z","complete":false,"reason":"session-not-in-front"}
{"v":1,"event":"cleared","time":"2026-12-29T21:06:00.000Z","id":"p-b20000000002"}
{"v":1,"event":"appeared","time":"2026-12-29T21:07:00.000Z","id":"p-b30000000003","firstSeen":"2026-12-29T21:07:00.000Z","kind":"keychain-or-password","confidence":"certain","state":"visible","window":{"number":4903,"ownerPid":733,"ownerStart":1798578120000000}}
{"v":1,"event":"updated","time":"2026-12-29T21:07:01.100Z","id":"p-b30000000003","kind":"keychain","accessing":{"pid":944,"start":1798578419000000,"name":"sample-sync","path":"/usr/local/bin/sample-sync","parents":[{"pid":790,"start":1798576000000000},{"pid":655,"start":1798575000000000}]}}
{"v":1,"event":"appeared","time":"2026-12-29T21:10:00.000Z","id":"p-b30000000003","firstSeen":"2026-12-29T21:07:00.000Z","kind":"keychain","confidence":"certain","state":"visible","window":{"number":4903,"ownerPid":733,"ownerStart":1798578120000000},"accessing":{"pid":944,"start":1798578419000000,"name":"sample-sync","path":"/usr/local/bin/sample-sync","parents":[{"pid":790,"start":1798576000000000},{"pid":655,"start":1798575000000000}]}}
{"v":1,"event":"ready","time":"2026-12-29T21:10:00.000Z"}
{"v":1,"event":"cleared","time":"2026-12-29T21:11:00.000Z","id":"p-b30000000003"}
{"v":1,"event":"blind","time":"2026-12-29T21:15:00.000Z","reason":"login-window"}
{"v":1,"event":"ready","time":"2026-12-29T21:15:00.000Z","complete":false,"reason":"login-window"}
{"v":1,"event":"ready","time":"2026-12-29T21:20:00.000Z"}
"""#.split(separator: "\n").map(String.init)

    /// The Windows project's `issues/0024/sample-events-confidence.jsonl` at 1d40490.
    static let confidence = #"""
{"v":1,"event":"ready","time":"2026-12-28T21:00:00.000Z"}
{"v":1,"event":"appeared","time":"2026-12-28T21:01:00.000Z","id":"p-a10000000001","firstSeen":"2026-12-28T21:01:00.000Z","kind":"privacy","confidence":"possible","state":"visible","window":{"number":4801,"ownerPid":402,"ownerStart":1798470000000000}}
{"v":1,"event":"updated","time":"2026-12-28T21:01:01.200Z","id":"p-a10000000001","kind":"contacts","confidence":"certain","permission":"kTCCServiceAddressBook","accessing":{"pid":920,"start":1798491660000000,"name":"sample-tool","path":"/usr/local/bin/sample-tool","parents":[{"pid":790,"start":1798488000000000},{"pid":655,"start":1798481000000000}]},"requesting":{"pid":920,"start":1798491660000000,"name":"sample-tool","path":"/usr/local/bin/sample-tool"},"responsible":{"pid":655,"start":1798481000000000,"name":"Example","path":"/Applications/Example.app/Contents/MacOS/Example","identifier":"com.example.host"}}
{"v":1,"event":"cleared","time":"2026-12-28T21:01:30.000Z","id":"p-a10000000001"}
{"v":1,"event":"appeared","time":"2026-12-28T21:02:00.000Z","id":"p-a20000000002","firstSeen":"2026-12-28T21:02:00.000Z","kind":"privacy","confidence":"possible","state":"visible","window":{"number":4802,"ownerPid":402,"ownerStart":1798470000000000}}
{"v":1,"event":"cleared","time":"2026-12-28T21:12:00.000Z","id":"p-a20000000002"}
{"v":1,"event":"appeared","time":"2026-12-28T21:13:00.000Z","id":"p-a30000000003","firstSeen":"2026-12-28T21:13:00.000Z","kind":"privacy","confidence":"possible","state":"visible","window":{"number":4803,"ownerPid":402,"ownerStart":1798470000000000}}
{"v":1,"event":"cleared","time":"2026-12-28T21:13:01.400Z","id":"p-a30000000003"}
"""#.split(separator: "\n").map(String.init)

    struct Reader {
        var table = PromptTable()

        mutating func send(_ line: String) throws {
            let event = try #require(PromptEvent(line: Data(line.utf8)))
            _ = table.apply(event, now: PromptFormatTests.now)
        }

        var open: [String] { table.prompts.keys.sorted() }
    }

    @Test func aSessionThatGoesBehindSaysWhyAndKeepsItsPrompts() throws {
        var reader = Reader()
        var steps: [(open: [String], watcher: PromptTable.Watcher, reason: PromptWatchReason?)] = []
        for line in Self.sessions {
            try reader.send(line)
            steps.append((reader.open, reader.table.watcher, reader.table.reason))
        }
        let a = "p-b10000000001", b = "p-b20000000002", c = "p-b30000000003"
        #expect(steps.map(\.open) == [[], [a], [a], [a, b], [a, b], [b], [b], [b], [b], [], [c], [c], [c], [c], [], [], [], []])
        let behind = PromptWatchReason.sessionNotInFront, login = PromptWatchReason.loginWindow
        #expect(steps.map(\.reason) == [nil, nil, nil, nil, nil, nil, behind, behind, behind, behind, behind, behind, behind, nil, nil, login, login, nil])
        #expect(steps[6].watcher == .blind && steps[8].watcher == .ready(complete: false) && steps[13].watcher == .ready(complete: true))
        #expect(steps[16].watcher == .ready(complete: false) && steps[17].watcher == .ready(complete: true))
    }

    @Test func confidenceFollowsTheEvents() throws {
        var reader = Reader()
        var seen: [PromptConfidence?] = []
        for line in Self.confidence {
            try reader.send(line)
            seen.append(reader.table.prompts.values.first?.confidence)
        }
        #expect(seen == [nil, .possible, .certain, nil, .possible, nil, .possible, nil])
        try reader.send(#"{"v":1,"event":"appeared","id":"x"}"#)
        #expect(reader.table.prompts["x"]?.confidence == nil)
        try reader.send(#"{"v":1,"event":"updated","id":"x","confidence":"a b"}"#)
        #expect(reader.table.prompts["x"]?.confidence == nil)
    }

    /// A prompt can appear, become unknown and go between two full lists.
    @Test func onlyTheUnbrokenRunBeforeReadyIsListed() throws {
        for between in [#"{"v":1,"event":"updated","id":"a","state":"unknown","reason":"screen-locked"}"#,
                        #"{"v":1,"event":"updated","id":"b","kind":"camera"}"#, #"{"v":1,"event":"updated","id":"other"}"#,
                        #"{"v":1,"event":"cleared","id":"other"}"#] {
            var reader = Reader()
            try reader.send(#"{"v":1,"event":"appeared","id":"a"}"#)
            try reader.send(between)
            try reader.send(#"{"v":1,"event":"appeared","id":"b"}"#)
            try reader.send(#"{"v":1,"event":"ready"}"#)
            #expect(reader.open == ["b"], "\(between)")
        }
        // An event this version doesn't know is ignored and doesn't end the run.
        var reader = Reader()
        try reader.send(#"{"v":1,"event":"appeared","id":"a"}"#)
        try reader.send(#"{"v":1,"event":"later"}"#)
        try reader.send(#"{"v":1,"event":"ready"}"#)
        #expect(reader.open == ["a"])
    }

    @Test func theReasonGoesWithAFullListAndWithTheDetector() throws {
        var reader = Reader()
        try reader.send(#"{"v":1,"event":"appeared","id":"a"}"#)
        try reader.send(#"{"v":1,"event":"updated","id":"a","state":"unknown","reason":"screen-locked"}"#)
        #expect(reader.table.reason == .screenLocked)
        try reader.send(#"{"v":1,"event":"ready"}"#)
        #expect(reader.table.reason == nil)
        for ends in [true, false] {
            try reader.send(#"{"v":1,"event":"blind","reason":"new-reason"}"#)
            #expect(reader.table.reason == .unknown("new-reason"))
            if ends { reader.table.end() } else { reader.table.begin() }
            #expect(reader.table.reason == nil)
        }
        try reader.send(#"{"v":1,"event":"blind","reason":"not a token"}"#)
        #expect(reader.table.reason == nil && reader.table.watcher == .blind)
    }

    @Test func aResponsibleAppWithoutAPIDGivesOnlyItsName() async throws {
        let line = #"{"v":1,"event":"appeared","id":"a","kind":"local-network","confidence":"certain","responsible":{"name":"Batty"}}"#
        var reader = Reader()
        try reader.send(line)
        let prompt = try #require(reader.table.prompts["a"])
        #expect(prompt.kind == .localNetwork && prompt.responsible?.pid == nil)
        let resolver = FakePrograms().resolver
        #expect(await resolver.resolve(accessing: nil, responsible: prompt.responsible) == PromptFacts(origin: .notKnown, appName: "Batty"))
        // With a PID that proves nothing, the name isn't passed on.
        #expect(await resolver.resolve(accessing: nil, responsible: PromptsServiceTests.process(999, nil, name: "Batty")) == PromptFacts(origin: .notKnown))
    }

    @Test func aPermissionMayHaveDots() throws {
        var reader = Reader()
        try reader.send(#"{"v":1,"event":"appeared","id":"a","kind":"password","permission":"system.privilege.admin"}"#)
        #expect(reader.table.prompts["a"]?.permission?.rawValue == "system.privilege.admin")
        try reader.send(#"{"v":1,"event":"updated","id":"a","permission":"a/b"}"#)
        #expect(reader.table.prompts["a"]?.permission?.rawValue == "system.privilege.admin")
        #expect(!PromptsService.isValidID("a.b") && !PromptsService.isValidPermission("") && !PromptsService.isValidPermission("a b"))
    }

    @Test func theNewFieldsAreOptionalOnTheWire() throws {
        let old = PromptsSnapshot(prompts: [PermissionPrompt(id: "a", kind: .camera, firstSeenAt: Self.now, origin: .notKnown)],
                                  asOf: Self.now, watcher: .running)
        let text = String(decoding: try BelfryJSON.encoder().encode(old), as: UTF8.self)
        #expect(!text.contains("confidence") && !text.contains("reason"))
        var new = old
        new.reason = .sessionNotInFront
        new.prompts[0].confidence = .possible
        let sent = String(decoding: try BelfryJSON.encoder().encode(new), as: UTF8.self)
        #expect(sent.contains(#""reason":"session-not-in-front""#) && sent.contains(#""confidence":"possible""#))
        #expect(try BelfryJSON.decoder().decode(PromptsSnapshot.self, from: Data(sent.utf8)) == new)
    }
}
#endif
