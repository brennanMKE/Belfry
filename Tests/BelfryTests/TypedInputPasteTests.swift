// TypedInputPasteTests.swift

import BelfryProtocol
import BelfryServer
@testable import BelfryShell
import Foundation
import Testing

/// Issue 0242: typed input waits for the shell's line editor and goes as bracketed pastes.
@Suite struct BracketedPasteWatchTests {
    func count(_ chunks: [String]) -> [Int] {
        var watch = BracketedPasteWatch()
        return chunks.map { watch.feed(Data($0.utf8)) }
    }

    @Test func seesBracketedPasteTurnedOnAloneOrWithOtherModes() {
        #expect(count(["\u{1B}[?2004h"]) == [1])
        #expect(count(["\u{1B}[?1;2004h", "\u{1B}[?2004;1049h", "\u{1B}[?1;2004;25h"]) == [1, 1, 1])
        #expect(count(["prompt% \u{1B}[?2004l\r\n\u{1B}[?2004hnext% \u{1B}[?2004h"]) == [2])
    }

    @Test func followsASequenceSplitAcrossOutput() {
        #expect(count(["text\u{1B}", "[?20", "04", "h"]) == [0, 0, 0, 1])
        #expect(count(["\u{1B}[", "?1;", "2004h"]) == [0, 0, 1])
    }

    @Test func ignoresOtherSequences() {
        #expect(count(["\u{1B}[?2004l", "\u{1B}[2004h", "\u{1B}[?20040h", "\u{1B}[?12004h", "\u{1B}[?2004 h",
                       "\u{1B}]0;\u{1B}[?2004h", "?2004h", "\u{1B}[?1049h"]) == [0, 0, 0, 0, 0, 1, 0, 0])
    }
}

@Suite struct TypedInputLineTests {
    static let start = "\u{1B}[200~"
    static let end = "\u{1B}[201~"

    func lines(_ input: String) -> [String] {
        var rest: Data? = Data(input.utf8)
        var out: [String] = []
        while let input = rest {
            let next = TypedInput.nextLine(of: input)
            out.append(String(decoding: next.bytes, as: UTF8.self))
            rest = next.rest
        }
        return out
    }

    @Test func eachLineIsAPasteAndACarriageReturn() {
        #expect(lines("echo a\tb\n") == [Self.start + "echo a\tb" + Self.end + "\r"])
        #expect(lines("cd src\nmake\n") == [Self.start + "cd src" + Self.end + "\r", Self.start + "make" + Self.end + "\r"])
        #expect(lines("one\r\ntwo\rthree\n") == [Self.start + "one" + Self.end + "\r", Self.start + "two" + Self.end + "\r",
                                                 Self.start + "three" + Self.end + "\r"])
    }

    @Test func textAfterTheLastNewlineIsPastedButNotRun() {
        #expect(lines("ls\npartial") == [Self.start + "ls" + Self.end + "\r", Self.start + "partial" + Self.end])
        #expect(lines("partial") == [Self.start + "partial" + Self.end])
    }

    @Test func anEmptyLineIsACarriageReturnAlone() {
        #expect(lines("\nls\n") == ["\r", Self.start + "ls" + Self.end + "\r"])
    }

    @Test func nothingInsideCanEndThePasteEarly() {
        #expect(lines("a\u{1B}[201~b\n") == [Self.start + "a[201~b" + Self.end + "\r"])
    }

    @Test func aLongLineIsOnePaste() {
        let long = String(repeating: "x", count: 5000)
        #expect(lines(long + "\n") == [Self.start + long + Self.end + "\r"])
    }
}

/// On real PTYs, against a Perl program that shows every byte it reads and turns bracketed paste
/// on like a line editor: once at start, and again after each carriage return (or, with `gated`,
/// after each `g` it reads).
@Suite(.timeLimit(.minutes(1))) struct ShellTypedInputPasteTests {
    let client = ClientIdentity.local("test")

    static let script = #"""
        $| = 1;
        my ($paste, $gated) = @ARGV;
        system("stty raw -echo");
        print "R";
        print "\e[?2004h" if $paste;
        while (sysread(STDIN, my $b, 1)) {
            if ($b eq "\r") { print "<CR>"; print "\e[?2004l\e[?2004h" if $paste && !$gated; }
            elsif ($b eq "\n") { print "<LF>"; }
            elsif ($b eq "\e") { print "<ESC>"; }
            elsif ($b eq "\t") { print "<TAB>"; }
            elsif ($b eq "g" && $gated) { print "\e[?2004l\e[?2004h"; }
            else { print $b; }
        }
        """#

    func scriptFile() throws -> String {
        let path = NSTemporaryDirectory() + "belfry-paste-\(UUID().uuidString.prefix(8)).pl"
        try Self.script.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    func makeProvider(_ clock: ManualDataClock, fallbackLimit: Duration? = nil) -> ShellProvider {
        var configuration = ShellProvider.Configuration(shell: "/bin/sh", loginShell: false,
                                                        environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
                                                        homeDirectory: NSTemporaryDirectory(), terminateGrace: .milliseconds(200))
        configuration.typedInputClock = clock
        if let fallbackLimit { configuration.typedInputFallbackLimit = fallbackLimit }
        return ShellProvider(configuration: configuration)
    }

    /// The output with the bracketed paste mode changes taken out.
    static func shown(_ echo: TerminalInputTests.Echo) -> String {
        String(decoding: echo.bytes, as: UTF8.self)
            .replacingOccurrences(of: "\u{1B}[?2004h", with: "").replacingOccurrences(of: "\u{1B}[?2004l", with: "")
    }

    func read(_ attachment: any TerminalAttachment, into echo: TerminalInputTests.Echo,
              until done: @escaping @Sendable (String) -> Bool) async throws {
        try await TerminalInputTests().read(attachment, into: echo) { done(Self.shown($0)) }
    }

    @Test func eachLineIsPastedWhenTheEditorReadsAndTheLastIsNotSubmitted() async throws {
        let clock = ManualDataClock()
        let provider = makeProvider(clock)
        let script = try scriptFile()
        defer { unlink(script) }
        let created = try await provider.create(
            CreateTerminalRequest(command: "exec perl '\(script)' 1", input: "echo a\tb\nsecond\npartial"), for: client)
        let attachment = try await provider.attach(created.id, role: .controller, for: client)
        let echo = TerminalInputTests.Echo()
        let expected = "R<ESC>[200~echo a<TAB>b<ESC>[201~<CR><ESC>[200~second<ESC>[201~<CR><ESC>[200~partial<ESC>[201~"
        try await read(attachment, into: echo) { $0.hasSuffix("partial<ESC>[201~") }
        await attachment.receive(.input(Data("Z".utf8)))
        try await read(attachment, into: echo) { $0.hasSuffix("Z") }
        #expect(Self.shown(echo) == expected + "Z")
        try await provider.terminate(created.id, by: client)
    }

    @Test func aProgramThatNeverTurnsPasteOnGetsKeystrokesOnceQuiet() async throws {
        let clock = ManualDataClock()
        let provider = makeProvider(clock)
        let script = try scriptFile()
        defer { unlink(script) }
        let created = try await provider.create(
            CreateTerminalRequest(command: "exec perl '\(script)' 0", input: "echo a b\n"), for: client)
        let attachment = try await provider.attach(created.id, role: .controller, for: client)
        let echo = TerminalInputTests.Echo()
        try await read(attachment, into: echo) { $0 == "R" }
        #expect(await clock.sleepers() == [.seconds(3)])
        clock.advance(by: .seconds(2))
        // Output pushes the fallback back: it waits for 3 s without any.
        await attachment.receive(.input(Data("x".utf8)))
        try await read(attachment, into: echo) { $0 == "Rx" }
        clock.advance(by: .seconds(1))
        #expect(await clock.sleepers { $0 == [.seconds(5)] } == [.seconds(5)])
        #expect(Self.shown(echo) == "Rx")
        clock.advance(by: .seconds(2))
        try await read(attachment, into: echo) { $0.hasSuffix("<LF>") }
        #expect(Self.shown(echo) == "Rxecho a b<LF>")
        #expect(await provider.terminals().first?.inputNotTyped == nil)
        try await provider.terminate(created.id, by: client)
    }

    @Test func theKeystrokeRule() {
        #expect(InputNotTyped.problem(with: Data("echo a b\n".utf8)) == nil)
        #expect(InputNotTyped.problem(with: Data("one\r\ntwo\rthree\n".utf8)) == nil)
        #expect(InputNotTyped.problem(with: Data((String(repeating: "x", count: 999) + "\n").utf8)) == nil)
        #expect(InputNotTyped.problem(with: Data((String(repeating: "x", count: 1000) + "\n").utf8)) == InputNotTyped.Reason.tooLong)
        #expect(InputNotTyped.problem(with: Data("a\tb\n".utf8)) == InputNotTyped.Reason.tab)
        #expect(InputNotTyped.problem(with: Data((String(repeating: "x", count: 2000) + "\t").utf8)) == InputNotTyped.Reason.tab)
        for control: UInt8 in [0x00, 0x03, 0x04, 0x15, 0x1B, 0x7F] {
            #expect(InputNotTyped.problem(with: Data([0x61, control, 0x0A])) == InputNotTyped.Reason.controlCharacter)
        }
        #expect(InputNotTyped.problem(with: Data("café ✓\n".utf8)) == nil)
    }

    /// Input that isn't safe as keystrokes is never typed when the program doesn't turn paste on:
    /// the terminal says so in its info, a `metadata` frame and across a hand-off.
    @Test(arguments: [("echo a\tb\n", InputNotTyped.Reason.tab), ("stop\u{3}\n", InputNotTyped.Reason.controlCharacter),
                      (String(repeating: "y", count: 1000) + "\n", InputNotTyped.Reason.tooLong)])
    func unsafeInputIsLeftUntypedAndReported(_ input: String, _ reason: String) async throws {
        let clock = ManualDataClock()
        let provider = makeProvider(clock)
        let script = try scriptFile()
        defer { unlink(script) }
        let created = try await provider.create(CreateTerminalRequest(command: "exec perl '\(script)' 0", input: input), for: client)
        let attachment = try await provider.attach(created.id, role: .controller, for: client)
        let echo = TerminalInputTests.Echo()
        try await read(attachment, into: echo) { $0 == "R" }
        #expect(await clock.sleepers() == [.seconds(3)])
        clock.advance(by: .seconds(3))
        let expected = InputNotTyped(reason: reason, bytes: input.utf8.count)
        try await TerminalInputTests().read(attachment, into: echo) { echo in
            echo.frames.contains { if case .metadata(let change) = $0 { change.inputNotTyped != nil } else { false } }
        }
        #expect(echo.frames.contains(.metadata(TerminalMetadata(inputNotTyped: expected))))
        #expect(await provider.terminals().first?.inputNotTyped == expected)
        await attachment.receive(.input(Data("Z".utf8)))
        try await read(attachment, into: echo) { $0.hasSuffix("Z") }
        #expect(Self.shown(echo) == "RZ")

        var state = await provider.prepareHandoff()
        await attachment.detach()
        #expect(state.terminals.first?.info.inputNotTyped == expected)
        let fd = try #require(state.terminals[0].masterFD)
        state.terminals[0].masterFD = dup(fd)
        let next = makeProvider(clock)
        #expect(await next.adopt(state).running == [created.id])
        #expect(await next.terminals().first?.inputNotTyped == expected)
        try await next.terminate(created.id, by: client)
        await provider.cancelHandoff()
    }

    /// A program the shell runs that turns bracketed paste on (an editor, an agent, `ssh`) is not
    /// the shell's line editor: the next line waits for the shell's own next prompt.
    static let jobScript = #"""
        use POSIX;
        $| = 1;
        $SIG{TTOU} = 'IGNORE';
        system("stty raw -echo");
        sub line { my $l = ""; while (sysread(STDIN, my $b, 1)) { return $l if $b eq "\r"; $l .= ($b eq "\e" ? "<ESC>" : $b); } return $l; }
        print "R\e[?2004h";
        print "[1:" . line() . "]";
        pipe(my $r, my $w);
        my $child = fork();
        if ($child == 0) {
            close $w;
            setpgid(0, 0);
            sysread($r, my $go, 1);
            print "\e[?2004hC>";
            my $s = "";
            while (sysread(STDIN, my $b, 1)) { last if $b eq "q"; $s .= ($b eq "\e" ? "<ESC>" : $b); }
            print "[c:$s]";
            POSIX::_exit(0);
        }
        close $r;
        setpgid($child, $child);
        POSIX::tcsetpgrp(0, $child);
        syswrite($w, "g");
        waitpid($child, 0);
        POSIX::tcsetpgrp(0, getpgrp());
        print "P>\e[?2004h";
        print "[2:" . line() . "]";
        sysread(STDIN, my $b, 1);
        """#

    @Test func aProgramTheShellRunsGetsNoLineWhenItTurnsPasteOn() async throws {
        let clock = ManualDataClock()
        let provider = makeProvider(clock)
        let path = NSTemporaryDirectory() + "belfry-job-\(UUID().uuidString.prefix(8)).pl"
        try Self.jobScript.write(toFile: path, atomically: true, encoding: .utf8)
        defer { unlink(path) }
        let created = try await provider.create(CreateTerminalRequest(command: "exec perl '\(path)'", input: "one\ntwo\n"), for: client)
        let attachment = try await provider.attach(created.id, role: .controller, for: client)
        let echo = TerminalInputTests.Echo()
        try await read(attachment, into: echo) { $0.hasSuffix("C>") }
        await attachment.receive(.input(Data("q".utf8)))
        try await read(attachment, into: echo) { $0.hasSuffix("[2:<ESC>[200~two<ESC>[201~]") }
        #expect(Self.shown(echo) == "R[1:<ESC>[200~one<ESC>[201~]C>[c:]P>[2:<ESC>[200~two<ESC>[201~]")
        try await provider.terminate(created.id, by: client)
    }

    @Test func theFallbackLimitHoldsHoweverMuchIsPrinted() async throws {
        let clock = ManualDataClock()
        let provider = makeProvider(clock, fallbackLimit: .seconds(4))
        let script = try scriptFile()
        defer { unlink(script) }
        let created = try await provider.create(
            CreateTerminalRequest(command: "exec perl '\(script)' 0", input: "go\n"), for: client)
        let attachment = try await provider.attach(created.id, role: .controller, for: client)
        let echo = TerminalInputTests.Echo()
        try await read(attachment, into: echo) { $0 == "R" }
        clock.advance(by: .seconds(2))
        await attachment.receive(.input(Data("x".utf8)))
        try await read(attachment, into: echo) { $0 == "Rx" }
        clock.advance(by: .seconds(1))
        #expect(await clock.sleepers { $0 == [.seconds(4)] } == [.seconds(4)])
        clock.advance(by: .seconds(1))
        try await read(attachment, into: echo) { $0.hasSuffix("<LF>") }
        #expect(Self.shown(echo) == "Rxgo<LF>")
        try await provider.terminate(created.id, by: client)
    }

    @Test func aHandOffWhilePastingTypesTheRestAtTheNextPrompt() async throws {
        let clock = ManualDataClock()
        let provider = makeProvider(clock)
        let script = try scriptFile()
        defer { unlink(script) }
        let created = try await provider.create(
            CreateTerminalRequest(command: "exec perl '\(script)' 1 1", input: "one\ntwo\n"), for: client)
        let attachment = try await provider.attach(created.id, role: .controller, for: client)
        let echo = TerminalInputTests.Echo()
        try await read(attachment, into: echo) { $0.hasSuffix("<CR>") }
        #expect(Self.shown(echo) == "R<ESC>[200~one<ESC>[201~<CR>")

        var state = await provider.prepareHandoff()
        await attachment.detach()
        #expect(state.terminals.first?.typedInput == Data("two\n".utf8))
        #expect(state.terminals.first?.typedInputPasting == true)
        let fd = try #require(state.terminals[0].masterFD)
        state.terminals[0].masterFD = dup(fd)

        let next = makeProvider(clock)
        #expect(await next.adopt(state).running == [created.id])
        let again = try await next.attach(created.id, role: .controller, for: client)
        await again.receive(.input(Data("g".utf8)))
        let after = TerminalInputTests.Echo()
        try await read(again, into: after) { $0.hasSuffix("two<ESC>[201~<CR>") }
        #expect(Self.shown(after) == "<ESC>[200~two<ESC>[201~<CR>")
        try await next.terminate(created.id, by: client)
        await provider.cancelHandoff()
    }

    /// zsh's line editor turns bracketed paste on by default: a line past the 1 KB a profile-time
    /// queue keeps, and a line with a tab, both run exactly as given. zsh itself, not a script
    /// that runs it: a newly written executable is scanned for seconds before it runs. An empty
    /// `ZDOTDIR` keeps the user's own startup files out.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/bin/zsh")))
    func zshRunsALongLineAndATabAsGiven() async throws {
        let home = NSTemporaryDirectory() + "belfry-zsh-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(atPath: home) }
        let provider = ShellProvider(configuration: .init(shell: "/bin/zsh", loginShell: false,
                                                          environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color",
                                                                        "HOME": home, "ZDOTDIR": home],
                                                          homeDirectory: home, terminateGrace: .milliseconds(200)))
        let long = "s=" + String(repeating: "x", count: 1100) + "; echo len-${#s}-end"
        let tab = "t='a\tb'; echo tab-${#t}-end"
        let created = try await provider.create(CreateTerminalRequest(input: long + "\n" + tab + "\n"), for: client)
        let attachment = try await provider.attach(created.id, role: .controller, for: client)
        let echo = TerminalInputTests.Echo()
        do {
            try await TerminalInputTests().read(attachment, into: echo) { echo in
                let text = String(decoding: echo.bytes, as: UTF8.self)
                return text.contains("len-1100-end") && text.contains("tab-3-end")
            }
        } catch {
            Issue.record("zsh printed \(String(decoding: echo.bytes, as: UTF8.self).debugDescription)")
            throw error
        }
        try await provider.terminate(created.id, by: client)
    }
}
