// KnownAccessTests.swift

#if os(macOS)
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
@testable import BelfryShell
@testable import BelfrySystem
import Foundation
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(1))) struct KnownAccessTests {
    static let homes = ["/Users/cam"]
    static let backup = KnownAccess.Mount(path: "/Volumes/Backup", source: "/dev/disk5s1", id: 5, isSystem: false)
    static let table = [
        KnownAccess.Mount(path: "/", source: "/dev/disk3s1", id: 1, isSystem: true),
        KnownAccess.Mount(path: "/System/Volumes/Data", source: "/dev/disk3s5", id: 2, isSystem: true),
        backup,
        KnownAccess.Mount(path: "/Volumes/Backup/inner", source: "//cam@nas/x", id: 6, isSystem: false),
        KnownAccess.Mount(path: "/Volumes/Backup2", source: "/dev/disk6s1", id: 7, isSystem: false),
        KnownAccess.Mount(path: "/mnt/share", source: "nas:/x", id: 8, isSystem: false),
    ]

    let mounts = LockedValue(Self.table)
    let full = LockedValue(false)
    var known: KnownAccess { KnownAccess(mounts: { [mounts] in mounts.withLock { $0 } }, fullDiskAccess: { [full] in full.withLock { $0 } }) }

    static func guarded(_ path: String, _ known: KnownAccess, _ steps: [String: LookupStep] = [:]) -> Bool {
        ProtectedLocations.mayPromptOnLookup(path, homes: homes, fileSystem: RecordingLookup.fake(steps).fileSystem, known: known)
    }

    @Test func aDriveReadOnceIsKnownAndNothingElseIs() {
        let known = self.known
        #expect(Self.guarded("/Volumes/Backup/a", known))
        known.didRead("/Volumes/Backup/a/repo", homes: Self.homes)
        let onDrive: [String: LookupStep] = ["/Volumes/Backup": .otherVolume, "/Volumes/Backup/b": .otherVolume]
        #expect(!Self.guarded("/Volumes/Backup/b", known, onDrive) && !Self.guarded("/volumes/BACKUP", known))
        for path in ["/Volumes/Backup/inner/x", "/Volumes/Backup2/a", "/Volumes/Other", "/mnt/share", "/Users/cam/Documents"] {
            #expect(Self.guarded(path, known, ["/mnt/share": .otherVolume]), "\(path)")
        }
        #expect(ProtectedLocations.mayPromptBeforeLookup("/Volumes/Backup/b", homes: Self.homes), "unchanged without a memory")
    }

    @Test func linksAndDotDotOutOfAKnownDriveAreJudgedForThemselves() {
        let known = self.known
        known.didRead("/Volumes/Backup", homes: Self.homes)
        let steps: [String: LookupStep] = [
            "/Users/cam/Developer": .symlink(target: "/Volumes/Backup/dev"), "/Volumes/Backup": .otherVolume,
            "/Volumes/Backup/dev": .otherVolume, "/Volumes/Backup/dev/docs": .symlink(target: "/Users/cam/Documents/x"),
            "/Volumes/Backup/dev/net": .symlink(target: "/mnt/share"), "/mnt/share": .otherVolume,
        ]
        #expect(!Self.guarded("/Users/cam/Developer/repo", known, steps))
        for path in ["/Users/cam/Developer/docs", "/Users/cam/Developer/net/a", "/Volumes/Backup/../Backup2/x",
                     "/Volumes/Backup/../../Users/cam/Desktop"] {
            #expect(Self.guarded(path, known, steps), "\(path)")
        }
    }

    @Test func aDriveIsForgottenWhenUnmountedReplacedOrRefused() {
        let known = self.known
        known.didRead("/Volumes/Backup/a", homes: Self.homes)
        mounts.withLock { $0.removeAll { $0.id == 5 } }
        #expect(Self.guarded("/Volumes/Backup/a", known))
        mounts.withLock { $0.append(.init(path: "/Volumes/Backup", source: "/dev/disk9s1", id: 9, isSystem: false)) }
        #expect(Self.guarded("/Volumes/Backup/a", known))
        known.didRead("/Volumes/Backup/a", homes: Self.homes)
        #expect(!Self.guarded("/Volumes/Backup/a", known))
        known.wasRefused("/Volumes/Backup/b", homes: Self.homes)
        #expect(Self.guarded("/Volumes/Backup/a", known))
    }

    @Test func homeFoldersAreKnownOneByOneAndCloudFoldersNever() {
        let known = self.known
        known.didRead("/Users/cam/Documents/x", homes: Self.homes)
        #expect(!Self.guarded("/Users/cam/documents/y", known) && !Self.guarded("/System/Volumes/Data/Users/cam/Documents", known))
        #expect(Self.guarded("/Users/cam/Desktop", known) && Self.guarded("/Users/cam/Downloads/x", known))
        for cloud in ["/Users/cam/Library/Mobile Documents/x", "/Users/cam/Library/CloudStorage/Box"] {
            known.didRead(cloud, homes: Self.homes)
            #expect(Self.guarded(cloud, known))
        }
        full.withLock { $0 = true }
        #expect(!Self.guarded("/Users/cam/Desktop", known) && !Self.guarded("/Volumes/Backup2/x", known))
        #expect(Self.guarded("/Users/cam/Library/CloudStorage/Box", known) && Self.guarded("/Volumes/NotMounted/x", known))
    }

    @Test func aHandOffKeepsWhatIsKnown() throws {
        let known = self.known
        known.didRead("/Volumes/Backup/a", homes: Self.homes)
        known.didRead("/Users/cam/Desktop", homes: Self.homes)
        let data = try PropertyListEncoder().encode(known.export())
        let next = self.known
        next.restore(try PropertyListDecoder().decode([KnownAccess.Place].self, from: data))
        #expect(!Self.guarded("/Volumes/Backup/b", next) && !Self.guarded("/Users/cam/Desktop/x", next))
    }

    @Test func theFullDiskAccessCheckOpensNothingOnAnUncheckedSystem() throws {
        let home = try TemporaryHome()
        try home.folder("Library/Application Support/com.apple.TCC")
        #expect(!KnownAccess.hasFullDiskAccess(home: home.root, major: 26))
        try Data("x".utf8).write(to: URL(fileURLWithPath: home.root + "/Library/Application Support/com.apple.TCC/TCC.db"))
        #expect(KnownAccess.hasFullDiskAccess(home: home.root, major: 26))
        #expect(!KnownAccess.hasFullDiskAccess(home: home.root, major: 27) && !KnownAccess.hasFullDiskAccess(home: home.root, major: 15))
        #expect(KnownAccess.systemMounts().contains { $0.path == "/" && $0.isSystem })
    }

    // MARK: Services

    @Test func aListWithTouchMakesTheNextOnesNeedNone() async throws {
        let home = try TemporaryHome()
        try home.folder("Documents/a")
        try home.folder("Desktop")
        try home.folder("proj")
        try home.link("proj/docs", to: "../Documents")
        let known = KnownAccess()
        let files = FilesDataService(reader: LocalFileReader(home: home.root), known: known)
        #expect(files.features == [ServerCapability.pathsJudgesAccess])
        #expect(FilesDataService(reader: LocalFileReader(home: home.root)).features.isEmpty)
        let open = DataOpen(service: DataServiceName.files, version: FilesService.version, topic: FilesService.topic)
        let caller = Caller(device: PairedDevice(pin: try DeviceIdentity.ephemeral(name: "book").pin, name: "book", pairedAt: Date()))
        func list(_ path: String, touch: Bool? = nil) async throws -> FileListing {
            try await files.request(DataRequest(name: FilesService.Request.list, params: JSONValue(encoding: FileListParams(path: path, touch: touch))),
                                    on: open, for: caller).decode(FileListing.self)
        }
        func stat(_ path: String) async throws -> FileStat {
            try await files.request(DataRequest(name: FilesService.Request.stat, params: JSONValue(encoding: FileStatParams(path: path))),
                                    on: open, for: caller).decode(FileStat.self)
        }
        await #expect(throws: DataError.self) { try await list("~/Documents") }
        #expect(try await stat("~/Documents/a").accessUnknown == true)
        #expect(try await list("~/Documents", touch: true).entries.map(\.name) == ["a"])
        #expect(try await list("~/Documents").totalCount == 1)
        #expect(try await list("~/proj/docs/a").totalCount == 0)
        let known2 = try await stat("~/Documents/a")
        #expect(known2.accessUnknown == nil && known2.exists && known2.protected == true)
        await #expect(throws: DataError.self) { try await list("~/Desktop") }
    }

    @Test func aGitScanWithTouchMakesTheNextProjectNeedNone() async throws {
        let home = try TemporaryHome()
        try home.folder("Documents/one")
        try home.folder("Documents/two")
        let git = try #require(GitExecutable.locate())
        let runner = ProcessCommandRunner()
        let made = try await runner.run(CommandSpec(executable: git, arguments: ["init", "-q"], environment: ["HOME": home.root, "PATH": "/usr/bin:/bin"],
                                                    workingDirectory: home.root + "/Documents/one"))
        #expect(made.outcome.succeeded)
        let known = KnownAccess()
        let service = GitDataService(runner: runner, home: home.root, known: known)
        let two = home.root + "/Documents/two"
        #expect(await service.leftUntouched(two, GitStatusParams(path: two)))
        let scanner = GitScanner(runner: runner, home: home.root, git: { git }, now: { Date() }, timeout: .seconds(30), known: known)
        #expect(await scanner.scan(home.real + "/Documents/one")?.update.state == .snapshot)
        #expect(await !service.leftUntouched(two, GitStatusParams(path: two)))
        #expect(await service.leftUntouched(home.root + "/Desktop", GitStatusParams(path: home.root + "/Desktop")))
        let refused = CommandResult(outcome: .exited(128), stderr: Data("fatal: Operation not permitted".utf8))
        _ = scanner.failure(refused, protectedPath: two)
        #expect(await service.leftUntouched(two, GitStatusParams(path: two)))
    }
}
#endif
