// FilesServiceTests.swift

#if os(macOS)
@testable import BelfryClient
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
@testable import BelfrySystem
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation
import Synchronization
import Testing

/// A temporary home folder for `LocalFileReader`, removed (permissions restored first) at the end.
final class TemporaryHome {
    let root: String
    /// `root` resolved (`/private/var/...`), as the reader reports it.
    let real: String

    init() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("belfry-files-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        self.root = root
        real = LocalFileReader(home: root).home
    }

    deinit {
        if let walker = FileManager.default.enumerator(atPath: root) {
            for case let path as String in walker { chmod(root + "/" + path, 0o755) }
        }
        try? FileManager.default.removeItem(atPath: root)
    }

    func folder(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: root + "/" + path, withIntermediateDirectories: true)
    }

    func file(_ path: String) throws {
        #expect(FileManager.default.createFile(atPath: root + "/" + path, contents: Data("secret".utf8)))
    }

    func link(_ path: String, to destination: String) throws {
        try FileManager.default.createSymbolicLink(atPath: root + "/" + path, withDestinationPath: destination)
    }
}

@Suite(.timeLimit(.minutes(1))) struct FilesServiceTests {
    @Test func pathRulesExpandTildeAndRefuseTheRest() {
        let home = "/Users/cam"
        #expect(FilesService.expandedPath("~", home: home) == "/Users/cam")
        #expect(FilesService.expandedPath("~/", home: home) == "/Users/cam/")
        #expect(FilesService.expandedPath("~/Developer/x", home: home) == "/Users/cam/Developer/x")
        #expect(FilesService.expandedPath("~/x", home: "/Users/cam/") == "/Users/cam/x")
        #expect(FilesService.expandedPath("/etc/../tmp", home: home) == "/etc/../tmp")
        #expect(FilesService.expandedPath("", home: home) == nil)
        #expect(FilesService.expandedPath("~root", home: home) == nil)
        #expect(FilesService.expandedPath("~root/x", home: home) == nil)
        #expect(FilesService.expandedPath("Developer", home: home) == nil)
        #expect(FilesService.expandedPath("./x", home: home) == nil)
        #expect(FilesService.expandedPath("/a\u{0}b", home: home) == nil)
        #expect(FilesService.expandedPath("/" + String(repeating: "a", count: FilesService.maxPathBytes), home: home) == nil)
        #expect(FilesService.expandedPath("/" + String(repeating: "a", count: FilesService.maxPathBytes - 1), home: home) != nil)
    }

    @Test func statResolvesSymlinksDotsAndMissingTailsAndFindsTheRepository() throws {
        let home = try TemporaryHome()
        try home.folder("proj/.git")
        try home.folder("proj/sub")
        try home.file("proj/sub/file.txt")
        try home.folder("wt")
        try home.file("wt/.git")
        try home.link("link", to: home.root + "/proj")
        try home.link("dangling", to: "nowhere")
        let reader = LocalFileReader(home: home.root + "/")
        let real = home.real
        #expect(reader.home == real)

        let folder = reader.stat(home.root + "/proj/sub")
        #expect(folder == FileStat(resolved: real + "/proj/sub", exists: true, kind: .directory, readable: true, home: real,
                                   homeRelative: "~/proj/sub", repositoryToplevel: real + "/proj", protected: false))

        let throughLink = reader.stat(home.root + "/link/sub/../sub//./file.txt")
        #expect(throughLink.resolved == real + "/proj/sub/file.txt")
        #expect(throughLink.kind == .file && throughLink.readable && throughLink.repositoryToplevel == real + "/proj")

        #expect(reader.stat(home.root + "/wt").repositoryToplevel == real + "/wt")
        #expect(reader.stat(home.root + "/proj/.git").repositoryToplevel == nil)
        #expect(reader.stat(home.root).homeRelative == "~")

        let missing = reader.stat(home.root + "/link/nope/../gone/deeper")
        #expect(missing == FileStat(resolved: real + "/proj/gone/deeper", exists: false, readable: false, home: real,
                                    homeRelative: "~/proj/gone/deeper", protected: false))

        let dangling = reader.stat(home.root + "/dangling")
        #expect(dangling.exists && dangling.kind == .symlink && !dangling.readable && dangling.resolved == real + "/dangling")

        let outside = LocalFileReader(home: home.root + "/proj").stat(home.root + "/wt")
        #expect(outside.homeRelative == nil && outside.home == real + "/proj")

        #expect(reader.stat("/").resolved == "/")
        #expect(reader.stat("/../..").resolved == "/")
    }

    @Test func protectedFoldersAreFlaggedOnMacOS() throws {
        let home = try TemporaryHome()
        try home.folder("Documents/repo")
        try home.folder("Library/Mobile Documents")
        try home.folder("Developer")
        let reader = LocalFileReader(home: home.root)
        #expect(reader.stat(home.root + "/Documents").protected == true)
        #expect(reader.stat(home.root + "/Documents/repo").protected == true)
        #expect(reader.stat(home.root + "/Documents/missing").protected == true)
        #expect(reader.stat(home.root + "/Library/Mobile Documents").protected == true)
        #expect(reader.stat(home.root + "/Downloads").protected == true)
        #expect(reader.stat(home.root + "/Developer").protected == false)
        #expect(reader.stat(home.root + "/DocumentsOld").protected == false)
        #expect(ProtectedLocations.mayPrompt("/Volumes/Backup/x", homes: [home.real]))
        #expect(!ProtectedLocations.mayPrompt(home.real + "/Developer", homes: [home.real]))
    }

    @Test func protectedPathsAreJudgedFromTheirTextBeforeAnyLookup() throws {
        let homes = ["/Users/cam"]
        func guarded(_ path: String) -> Bool { ProtectedLocations.mayPromptBeforeLookup(path, homes: homes) }
        #expect(guarded("/Users/cam/Desktop"))
        #expect(guarded("/Users/cam/Desktop/x"))
        #expect(guarded("/Users/cam/Documents/../Documents/x"))
        #expect(guarded("/Users/cam/./Downloads//a"))
        #expect(guarded("/Users/cam/x/../../cam/Library/CloudStorage/Box"))
        #expect(guarded("/Users/cam/Library/Mobile Documents"))
        // The lookup searches ~/Desktop on its way, so this is guarded too.
        #expect(guarded("/Users/cam/Desktop/../proj"))
        #expect(guarded("/Volumes/Backup/x"))
        #expect(!guarded("/Users/cam"))
        #expect(!guarded("/Users/cam/Developer/../Desktopish"))
        #expect(!guarded("/Users/cam/Library"))
        #expect(!guarded("/Volumes"))
        #expect(!guarded("/"))
        #expect(ProtectedLocations.mayPromptBeforeLookup("/home/cam/Desktop", homes: ["/Users/cam", "/home/cam"]))
        #expect(FilesService.normalizedPath("/a/./b//../../..") == "/" && FilesService.normalizedPath("/a/b/../c/.") == "/a/c")

        let home = try TemporaryHome()
        try home.folder("Documents/repo")
        let reader = LocalFileReader(home: home.root + "/")
        #expect(reader.homes == [home.real, home.root])
        #expect(ProtectedLocations.mayPromptBeforeLookup(home.root + "/Documents/repo", homes: reader.homes))
        #expect(ProtectedLocations.mayPromptBeforeLookup(home.real + "/Documents/repo", homes: reader.homes))
    }

    @Test func symlinksIntoProtectedFoldersAreFollowedWithoutLookingInside() throws {
        let home = try TemporaryHome()
        try home.folder("Documents/x")
        try home.folder("Developer/sub")
        try home.folder("proj")
        try home.link("proj/docs", to: home.root + "/Documents/x")
        try home.link("proj/a", to: "b")
        try home.link("proj/b", to: home.real + "/Desktop/x")
        try home.link("proj/rel", to: "../Downloads/y")
        try home.link("proj/loop1", to: "loop2")
        try home.link("proj/loop2", to: "loop1")
        try home.link("proj/out", to: "../Developer")
        try home.link("proj/dangling", to: "../gone")
        let homes = LocalFileReader(home: home.root).homes
        let lookup = RecordingLookup(.system)
        func guarded(_ path: String) -> Bool {
            ProtectedLocations.mayPromptOnLookup(home.root + "/" + path, homes: homes, fileSystem: lookup.fileSystem)
        }

        #expect(guarded("proj/docs"))
        #expect(guarded("proj/docs/inner/file"))
        #expect(guarded("proj/a"))
        #expect(guarded("proj/rel"))
        #expect(guarded("proj/out/../Documents"))
        #expect(!guarded("proj/out"))
        #expect(!guarded("proj/out/sub"))
        #expect(!guarded("proj/out/missing/../../Documents"))
        #expect(!guarded("proj/dangling"))
        #expect(!guarded("proj"))
        let before = lookup.paths.count
        #expect(!guarded("proj/loop1"))
        let loopSteps = lookup.paths.count - before
        #expect(loopSteps > ProtectedLocations.maxSymlinkHops && loopSteps < ProtectedLocations.maxSymlinkHops + 32)
        #expect(!lookup.paths.isEmpty && lookup.paths.allSatisfy { !ProtectedLocations.mayPrompt($0, homes: homes) })
        #expect(!lookup.paths.contains { $0.contains("/Documents") || $0.contains("/Desktop") || $0.contains("/Downloads") })
        #expect(!ProtectedLocations.mayPromptOnLookup(home.root + "/proj/docs", homes: ["/Users/nobody"]))

        // Through the data volume's spelling of the home, too.
        #expect(ProtectedLocations.mayPrompt("/System/Volumes/Data/Users/cam/Documents/x", homes: ["/Users/cam"]))
        #expect(!ProtectedLocations.mayPrompt("/System/Volumes/Data/Users/cam/Developer", homes: ["/Users/cam"]))
    }

    @Test func theWalkStopsAtOtherVolumesAndLinksItCannotRead() {
        let homes = ["/Users/cam"]
        let lookup = RecordingLookup.fake(["/Users/cam/net": .symlink(target: "/mnt/share"), "/mnt/share": .otherVolume,
                                           "/Users/cam/odd": .unfollowable, "/Users/cam/gone": .stops,
                                           "/Users/cam/vol": .symlink(target: "/Volumes/Backup/x")])
        func guarded(_ path: String) -> Bool { ProtectedLocations.mayPromptOnLookup(path, homes: homes, fileSystem: lookup.fileSystem) }
        #expect(guarded("/Users/cam/net/repo"))
        #expect(guarded("/Users/cam/odd/x"))
        #expect(guarded("/Users/cam/vol"))
        #expect(!guarded("/Users/cam/gone/x/y"))
        #expect(!guarded("/Users/cam/proj"))
        #expect(!lookup.paths.contains("/mnt/share/repo") && !lookup.paths.contains("/Volumes/Backup/x")
                && !lookup.paths.contains("/Users/cam/gone/x"))
        let before = lookup.paths.count
        #expect(guarded("/Users/cam/Desktop/x") && lookup.paths.count == before)
    }

    @Test func guardedNamesIgnoreCaseAndNormalizationAsAPFSDoes() {
        let homes = ["/Users/cam"]
        func guarded(_ path: String) -> Bool { ProtectedLocations.mayPromptBeforeLookup(path, homes: homes) }
        for path in ["/Users/cam/documents", "/Users/cam/DOCUMENTS/x", "/users/cam/Documents", "/USERS/CAM/dOcUmEnTs/a/b",
                     "/Users/cam/desktop", "/Users/cam/DownLoads/x", "/Users/cam/Library/mobile documents",
                     "/Users/cam/library/MOBILE DOCUMENTS/com~apple~CloudDocs", "/Users/cam/LIBRARY/cloudstorage/Box",
                     "/volumes/Backup", "/VOLUMES/x/y", "/system/volumes/data/users/cam/documents",
                     "/System/VOLUMES/Data/Users/CAM/Desktop/x", "/users/cam/proj/../DESKTOP/../proj",
                     "/Users/cam//documents", "/Users/cam/De\u{17F}ktop", "/Users/cam/DOWNLOAD\u{17F}/x"] {
            #expect(guarded(path), "\(path)")
        }
        // Look-alikes stay unprotected: names are compared whole, component by component.
        for path in ["/Users/cam/Documentsx", "/Users/cam/documents-old/x", "/Users/cam/xDocuments", "/Users/cam/Library/Mobile",
                     "/Users/cam/Library/CloudStorageOld", "/Users/cam/proj/Documents", "/Users/camx/Documents", "/Users/ca/Documents",
                     "/Users/cam", "/USERS/CAM", "/volumes", "/Volumesx/a", "/System/Volumes/Datax/Users/cam/Documents",
                     "/System/Volumes/Data/Users/cam", "/Users/cam/Docu\u{301}ments", "/Users/cam/Docum\u{E9}nts",
                     "/Users/cam/Docume\u{301}nts", "/Users/cam/\u{FF24}ocuments", "/Users/cam/\u{FF24}\u{FF4F}\u{FF43}\u{FF55}\u{FF4D}\u{FF45}\u{FF4E}\u{FF54}\u{FF53}"] {
            #expect(!guarded(path), "\(path)")
        }

        // A non-ASCII home, given and asked in either normalization form and either case.
        let nfc = "/Users/Jos\u{E9}"
        let nfd = "/Users/Jose\u{301}"
        #expect(Array(nfc.unicodeScalars) != Array(nfd.unicodeScalars))
        for (home, path) in [(nfc, nfd + "/Documents"), (nfd, nfc + "/documents/x"), (nfc, "/users/JOS\u{C9}/Desktop"),
                             (nfd, "/USERS/JOSE\u{301}/DOWNLOADS"), (nfc, "/System/Volumes/Data/users/jose\u{301}/Desktop")] {
            #expect(ProtectedLocations.mayPromptBeforeLookup(path, homes: [home]), "\(path)")
        }
        #expect(!ProtectedLocations.mayPromptBeforeLookup("/Users/Jose/Documents", homes: [nfc]))
        #expect(!ProtectedLocations.mayPromptBeforeLookup(nfd + "/Developer", homes: [nfc]))
        // A full case fold, not ASCII lowercase: ß, ẞ and SS are one name.
        #expect(ProtectedLocations.mayPromptBeforeLookup("/Users/STRASSE/Documents", homes: ["/Users/stra\u{DF}e"]))
        #expect(ProtectedLocations.mayPromptBeforeLookup("/Users/stra\u{1E9E}e/desktop", homes: ["/Users/strasse"]))
        #expect(ProtectedLocations.mayPrompt("/users/\u{3A3}\u{3AF}\u{3C3}\u{3C5}\u{3C6}\u{3BF}\u{3C2}/DESKTOP",
                                             homes: ["/Users/\u{3A3}\u{399}\u{301}\u{3A3}\u{3A5}\u{3A6}\u{39F}\u{3A3}"]))
        #expect(ProtectedLocations.folded("Documents") == ProtectedLocations.folded("dOCUMENTS"))
        #expect(ProtectedLocations.isProtected(expanded: "/users/cam/documents/x", resolved: "/elsewhere", homes: homes) == true)
    }

    @Test func theWalkJudgesEachComponentIgnoringCase() {
        let homes = ["/Users/cam"]
        let lookup = RecordingLookup.fake(["/Users/cam/proj/up": .symlink(target: "/users/CAM/documents/x"),
                                           "/Users/cam/proj/rel": .symlink(target: "../DESKTOP"),
                                           "/Users/cam/proj/vol": .symlink(target: "/volumes/Backup"),
                                           "/Users/cam/proj/data": .symlink(target: "/system/volumes/data/USERS/cam/Downloads/y"),
                                           "/Users/cam/proj/icloud": .symlink(target: "../library/MOBILE documents"),
                                           "/Users/cam/proj/near": .symlink(target: "../Documentsx")])
        func guarded(_ path: String) -> Bool { ProtectedLocations.mayPromptOnLookup(path, homes: homes, fileSystem: lookup.fileSystem) }
        #expect(guarded("/Users/cam/proj/up"))
        #expect(guarded("/Users/cam/proj/rel/a"))
        #expect(guarded("/Users/cam/proj/vol"))
        #expect(guarded("/Users/cam/proj/data"))
        #expect(guarded("/Users/cam/proj/icloud"))
        #expect(!guarded("/Users/cam/proj/near/repo"))
        #expect(lookup.paths.contains("/Users/cam/Documentsx/repo"))
        #expect(!lookup.paths.isEmpty && lookup.paths.allSatisfy { !ProtectedLocations.mayPrompt($0, homes: homes) })
        #expect(!lookup.paths.contains { path in
            let folded = ProtectedLocations.folded(path)
            return folded.hasPrefix("/volumes/") || ["/documents/", "/desktop/", "/downloads/"].contains { folded.contains($0) }
                || ["/documents", "/desktop", "/downloads"].contains { folded.hasSuffix($0) }
        })
    }

    @Test func aRealMixedCaseLinkIsJudgedWithoutLookingInside() throws {
        let home = try TemporaryHome()
        try home.folder("Documents/x")
        try home.folder("Desktop")
        try home.folder("Documentsx/y")
        try home.folder("proj")
        try home.link("proj/lower", to: "../documents/x")
        try home.link("proj/upper", to: home.real.uppercased() + "/DESKTOP")
        try home.link("proj/near", to: "../documentsx")
        let reader = LocalFileReader(home: home.root)
        let lookup = RecordingLookup(.system)
        func guarded(_ path: String) -> Bool {
            ProtectedLocations.mayPromptOnLookup(home.root + "/" + path, homes: reader.homes, fileSystem: lookup.fileSystem)
        }
        #expect(guarded("documents/x"))
        #expect(guarded("proj/lower"))
        // Through the home's own spelling in another case, which only resolves on a case-insensitive volume.
        if FileManager.default.fileExists(atPath: home.real.uppercased() + "/DOCUMENTSX") {
            #expect(guarded("proj/upper/a"))
        }
        #expect(!guarded("proj/near/y"))
        #expect(!lookup.paths.isEmpty && lookup.paths.allSatisfy { !ProtectedLocations.mayPrompt($0, homes: reader.homes) })
        #expect(!lookup.paths.contains { ProtectedLocations.folded($0).contains("/documents/") || ProtectedLocations.folded($0).hasSuffix("/documents")
            || ProtectedLocations.folded($0).contains("/desktop") })
        #expect(reader.stat(home.root + "/documents").protected == true)
        #expect(reader.stat(home.root + "/DOCUMENTS/x").protected == true)
        #expect(reader.stat(home.root + "/Documentsx").protected == false)
    }

    @Test func permissionDeniedPathsAreReportedAndNotListed() throws {
        guard getuid() != 0 else { return }
        let home = try TemporaryHome()
        try home.folder("locked/inner")
        try home.folder("unreadable")
        #expect(chmod(home.root + "/locked", 0) == 0)
        #expect(chmod(home.root + "/unreadable", 0o300) == 0)
        let reader = LocalFileReader(home: home.root)

        let child = reader.stat(home.root + "/locked/inner")
        #expect(child.denied == true && !child.exists && child.kind == nil && !child.readable)
        #expect(child.resolved == home.real + "/locked/inner")
        let locked = reader.stat(home.root + "/locked")
        #expect(locked.exists && locked.kind == .directory && !locked.readable && locked.denied == nil)
        #expect(!reader.stat(home.root + "/unreadable").readable)

        #expect(throws: FileReadError.permissionDenied) {
            try reader.list(home.root + "/locked", directoriesOnly: false, includeHidden: false, limit: 10)
        }
        #expect(throws: FileReadError.permissionDenied) {
            try reader.list(home.root + "/unreadable", directoriesOnly: false, includeHidden: false, limit: 10)
        }
    }

    @Test func listSortsFiltersHiddenFollowsLinksAndCaps() throws {
        let home = try TemporaryHome()
        try home.folder("dir/c")
        try home.file("dir/b")
        try home.file("dir/a")
        try home.file("dir/.hidden")
        try home.link("dir/d", to: "c")
        try home.link("dir/e", to: home.root + "/dir/a")
        try home.link("dir/f", to: "missing")
        try home.folder("Documents/inside")
        try home.link("dir/g", to: home.root + "/Documents/inside")
        try home.link("dir/h", to: "../Documents/inside")
        let reader = LocalFileReader(home: home.root)

        let all = try reader.list(home.root + "/dir", directoriesOnly: false, includeHidden: false, limit: 100)
        #expect(all.resolved == home.real + "/dir")
        #expect(all.entries == [
            FileEntry(name: "a", kind: .file),
            FileEntry(name: "b", kind: .file),
            FileEntry(name: "c", kind: .directory),
            FileEntry(name: "d", kind: .symlink, targetKind: .directory),
            FileEntry(name: "e", kind: .symlink, targetKind: .file),
            FileEntry(name: "f", kind: .symlink),
            // Into a protected folder: not looked up, so no privacy prompt.
            FileEntry(name: "g", kind: .symlink),
            FileEntry(name: "h", kind: .symlink),
        ])
        #expect(all.totalCount == 8)

        let hidden = try reader.list(home.root + "/dir", directoriesOnly: false, includeHidden: true, limit: 100)
        #expect(hidden.entries.first?.name == ".hidden" && hidden.totalCount == 9)

        let folders = try reader.list(home.root + "/dir", directoriesOnly: true, includeHidden: true, limit: 100)
        #expect(folders.entries.map(\.name) == ["c", "d"] && folders.totalCount == 2)

        let capped = try reader.list(home.root + "/dir", directoriesOnly: false, includeHidden: false, limit: 3)
        #expect(capped.entries.map(\.name) == ["a", "b", "c"] && capped.totalCount == 8)

        let viaLink = try reader.list(home.root + "/dir/d", directoriesOnly: false, includeHidden: false, limit: 10)
        #expect(viaLink.resolved == home.real + "/dir/c" && viaLink.entries.isEmpty)

        #expect(throws: FileReadError.notFound) {
            try reader.list(home.root + "/nope", directoriesOnly: false, includeHidden: false, limit: 10)
        }
        #expect(throws: FileReadError.notADirectory) {
            try reader.list(home.root + "/dir/a", directoriesOnly: false, includeHidden: false, limit: 10)
        }
        #expect(throws: FileReadError.notFound) {
            try reader.list(home.root + "/dir/f", directoriesOnly: false, includeHidden: false, limit: 10)
        }
    }

    @Test func theWireSchemaIsStable() throws {
        let stat = FileStat(resolved: "/Users/cam/x", exists: true, kind: .directory, readable: true, home: "/Users/cam",
                            homeRelative: "~/x", protected: false)
        let json = try #require(String(data: try BelfryJSON.encoder().encode(stat), encoding: .utf8))
        #expect(json.contains(#""kind":"directory""#) && json.contains(#""protected":false"#) && !json.contains("denied"))
        let listing = try BelfryJSON.decoder().decode(FileListing.self, from: Data(#"""
        {"resolved":"/x","entries":[{"name":"a","kind":"socketish"},{"name":"b","kind":"symlink","targetKind":"directory","new":1}],"totalCount":2}
        """#.utf8))
        #expect(listing.entries[0].kind.rawValue == "socketish" && listing.entries[1].targetKind == .directory)
        #expect(DataErrorCode(rawValue: "timedOut") == .timedOut)

        let untouched = FileStat(resolved: "/Users/cam/Desktop", exists: false, readable: false, home: "/Users/cam",
                                 homeRelative: "~/Desktop", protected: true, accessUnknown: true)
        let untouchedJSON = try BelfryJSON.encoder().encode(untouched)
        #expect(try #require(String(data: untouchedJSON, encoding: .utf8)).contains(#""accessUnknown":true"#))
        let old = try BelfryJSON.decoder().decode(OldFileStat.self, from: untouchedJSON)
        #expect(!old.exists && !old.readable && old.kind == nil && old.protected == true)
        let oldParams = try BelfryJSON.decoder().decode(FileStatParams.self, from: Data(#"{"path":"~/x"}"#.utf8))
        #expect(oldParams.touch == nil)
        #expect(!(try #require(String(data: try BelfryJSON.encoder().encode(FileListParams(path: "/x")), encoding: .utf8))).contains("touch"))
        #expect(DataErrorCode(rawValue: "needsPermissionOnServer") == .needsPermissionOnServer)
        #expect(DataErrorCode.needsPermissionOnServer.rawValue == "needsPermissionOnServer")
    }
}

/// `FileStat` as a client built before `accessUnknown` decodes it.
struct OldFileStat: Decodable {
    var resolved: String
    var exists: Bool
    var kind: FileKind?
    var readable: Bool
    var home: String
    var homeRelative: String?
    var repositoryToplevel: String?
    var protected: Bool?
    var denied: Bool?
}

/// A `FileReader` that touches nothing and records every path it is asked about, so a test can
/// fail when a protected path reaches it.
final class RecordingFileReader: FileReader, Sendable {
    let home: String
    private let calls = Mutex<[String]>([])

    init(home: String = "/Users/cam") {
        self.home = home
    }

    var paths: [String] { calls.withLock { $0 } }
    var protectedPaths: [String] { paths.filter { ProtectedLocations.mayPromptBeforeLookup($0, homes: [home]) } }

    func stat(_ path: String) -> FileStat {
        calls.withLock { $0.append(path) }
        return FileStat(resolved: path, exists: true, kind: .directory, readable: true, home: home, protected: false)
    }

    func list(_ path: String, directoriesOnly: Bool, includeHidden: Bool, limit: Int) throws(FileReadError) -> FileListing {
        calls.withLock { $0.append(path) }
        return FileListing(resolved: path, entries: [FileEntry(name: "a", kind: .file)], totalCount: 1)
    }
}

/// A `LookupFileSystem` that records every path the walk asks about.
final class RecordingLookup: Sendable {
    private let base: LookupFileSystem
    private let calls = Mutex<[String]>([])

    init(_ base: LookupFileSystem) {
        self.base = base
    }

    /// A made-up tree: the paths given answer their step, anything else is present.
    static func fake(_ steps: [String: LookupStep]) -> RecordingLookup {
        RecordingLookup(LookupFileSystem { steps[$0] ?? .present })
    }

    var paths: [String] { calls.withLock { $0 } }

    var fileSystem: LookupFileSystem {
        LookupFileSystem { path in
            self.calls.withLock { $0.append(path) }
            return self.base.step(path)
        }
    }
}

/// A `FileReader` whose reads block until the test lets them go.
final class BlockingFileReader: FileReader, Sendable {
    let home = "/Users/cam"
    private let gate = DispatchSemaphore(value: 0)
    private let started: AsyncStream<String>.Continuation
    let starts: AsyncStream<String>

    init() {
        (starts, started) = AsyncStream.makeStream()
    }

    func release() { gate.signal() }

    func stat(_ path: String) -> FileStat {
        started.yield(path)
        if path.hasSuffix("/slow") { gate.wait() }
        return FileStat(resolved: path, exists: true, kind: .directory, readable: true, home: home)
    }

    func list(_ path: String, directoriesOnly: Bool, includeHidden: Bool, limit: Int) throws(FileReadError) -> FileListing {
        throw .failed(errno: EIO)
    }
}

@Suite(.timeLimit(.minutes(1))) struct FilesServiceEndToEndTests {
    let clock = ManualDataClock()

    func open(_ connection: BelfryDataConnection) async throws -> BelfryDataSubscription<Data> {
        try await connection.subscribe(DataOpen(service: DataServiceName.files, version: FilesService.version,
                                                topic: FilesService.topic, params: nil))
    }

    func failure(_ body: () async throws -> Void) async -> DataErrorCode? {
        do {
            try await body()
        } catch let BelfryDataError.requestFailed(error) {
            return error.code
        } catch let BelfryDataError.refused(error) {
            return error.code
        } catch {
            return .other("\(error)")
        }
        return nil
    }

    @Test func aPairedDeviceStatsAndListsAFolder() async throws {
        let home = try TemporaryHome()
        try home.folder("proj/.git")
        for index in 0...FilesService.maxListEntries { try home.file(String(format: "proj/f%04d", index)) }
        try home.file("proj/.env")
        let hub = DataHub(services: [FilesDataService(reader: LocalFileReader(home: home.root), clock: clock)], clock: clock)
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let client = server.client(book)
            #expect(try await client.info().capabilities == [ServerCapability.streamIfUncontrolled, ServerCapability.streamReplayTruncation, ServerCapability.streamGeometryFirst, ServerCapability.terminalStatus, ServerCapability.terminalTags, ServerCapability.terminalClient, ServerCapability.terminalDescription, ServerCapability.terminalRelease, ServerCapability.openLink, ServerCapability.clientRequests, ServerCapability.terminalsBatch, ServerCapability.terminalsCreateOnce, ServerCapability.terminalsInput, ServerCapability.streamControllerStream, "files/1"])
            let connection = try await client.dataConnection()
            #expect(connection.hello.capabilities == ["files/1"])
            let paths = try await open(connection)
            #expect(paths.opened.service == "files" && (paths.opened.groups ?? []).isEmpty)

            let stat = try await paths.request(FilesService.Request.stat, params: FileStatParams(path: "~/proj"), as: FileStat.self)
            #expect(stat == FileStat(resolved: home.real + "/proj", exists: true, kind: .directory, readable: true, home: home.real,
                                     homeRelative: "~/proj", repositoryToplevel: home.real + "/proj", protected: false))
            let missing = try await paths.request(FilesService.Request.stat, params: FileStatParams(path: "~/gone"), as: FileStat.self)
            #expect(!missing.exists && missing.resolved == home.real + "/gone")

            let listing = try await paths.request(FilesService.Request.list, params: FileListParams(path: "~/proj"), as: FileListing.self)
            #expect(listing.entries.count == FilesService.maxListEntries && listing.totalCount == FilesService.maxListEntries + 1)
            #expect(listing.entries.first?.name == "f0000" && listing.entries.last?.name == "f0999")
            let folders = try await paths.request(FilesService.Request.list,
                                                  params: FileListParams(path: home.root + "/proj", directoriesOnly: true, includeHidden: true),
                                                  as: FileListing.self)
            #expect(folders.entries == [FileEntry(name: ".git", kind: .directory)] && folders.totalCount == 1)

            #expect(await failure { _ = try await paths.request(FilesService.Request.list, params: FileListParams(path: "~/gone"), as: FileListing.self) } == .notFound)
            #expect(await failure { _ = try await paths.request(FilesService.Request.list, params: FileListParams(path: "~/proj/f0001"), as: FileListing.self) } == .notFound)
            for bad in ["proj", "~root", "", "../etc"] {
                #expect(await failure { _ = try await paths.request(FilesService.Request.stat, params: FileStatParams(path: bad), as: FileStat.self) } == .badParams)
            }
            #expect(await failure { _ = try await paths.request(DataRequest(name: FilesService.Request.stat)) } == .badParams)
            #expect(await failure {
                _ = try await paths.request(DataRequest(name: FilesService.Request.list, params: .object(["path": .int(3)])))
            } == .badParams)
            #expect(await failure { _ = try await paths.request(DataRequest(name: "read", params: .object(["path": .string("~/proj/f0001")]))) } == .unknownRequest)

            #expect(await failure {
                _ = try await connection.subscribe(DataOpen(service: DataServiceName.files, version: 1, topic: "watch", params: nil))
            } == .unknownRequest)
            #expect(await failure {
                _ = try await connection.subscribe(DataOpen(service: DataServiceName.files, version: 1, topic: FilesService.topic,
                                                            params: .object(["path": .string("~")])))
            } == .badParams)
            #expect(await hub.producerCount == 0)
            await paths.close()
            connection.close()
        }
    }

    @Test func protectedPathsAreAnsweredWithoutTouchingThemUnlessAsked() async throws {
        let reader = RecordingFileReader()
        let hub = DataHub(services: [FilesDataService(reader: reader, clock: clock)], clock: clock)
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let connection = try await server.client(book).dataConnection()
            let paths = try await open(connection)
            func stat(_ path: String, touch: Bool? = nil) async throws -> FileStat {
                try await paths.request(FilesService.Request.stat, params: FileStatParams(path: path, touch: touch), as: FileStat.self)
            }
            func untouched(_ resolved: String, _ homeRelative: String?) -> FileStat {
                FileStat(resolved: resolved, exists: false, readable: false, home: "/Users/cam", homeRelative: homeRelative,
                         protected: true, accessUnknown: true)
            }

            #expect(try await stat("~/Desktop") == untouched("/Users/cam/Desktop", "~/Desktop"))
            #expect(try await stat("/Users/cam/Desktop") == untouched("/Users/cam/Desktop", "~/Desktop"))
            #expect(try await stat("~/Documents/../Documents/x") == untouched("/Users/cam/Documents/x", "~/Documents/x"))
            #expect(try await stat("~/Desktop/../proj") == untouched("/Users/cam/proj", "~/proj"))
            #expect(try await stat("~/Library/CloudStorage/Box/a", touch: false) == untouched("/Users/cam/Library/CloudStorage/Box/a",
                                                                                              "~/Library/CloudStorage/Box/a"))
            #expect(try await stat("/Volumes/Backup") == untouched("/Volumes/Backup", nil))
            let raw = try await paths.request(DataRequest(name: FilesService.Request.stat, params: .object(["path": .string("~/Downloads")])))
            let old = try raw.decode(OldFileStat.self)
            #expect(!old.exists && old.protected == true && old.resolved == "/Users/cam/Downloads")
            #expect(await failure {
                _ = try await paths.request(FilesService.Request.list, params: FileListParams(path: "~/Downloads"), as: FileListing.self)
            } == .needsPermissionOnServer)
            #expect(await failure {
                _ = try await paths.request(FilesService.Request.list, params: FileListParams(path: "~/Documents/../Documents", directoriesOnly: true),
                                            as: FileListing.self)
            } == .needsPermissionOnServer)
            #expect(reader.paths.isEmpty)

            // Elsewhere the reader answers as before.
            #expect(try await stat("~/Developer/../proj").accessUnknown == nil)
            #expect(reader.paths == ["/Users/cam/Developer/../proj"])

            // A client that opts in has the server look, and the reader is called.
            let touched = try await stat("~/Desktop", touch: true)
            #expect(touched.exists && touched.accessUnknown == nil)
            let listing = try await paths.request(FilesService.Request.list, params: FileListParams(path: "~/Desktop", touch: true),
                                                  as: FileListing.self)
            #expect(listing.entries.map(\.name) == ["a"])
            #expect(reader.protectedPaths == ["/Users/cam/Desktop", "/Users/cam/Desktop"])
            await paths.close()
            connection.close()
        }
    }

    @Test func aRealProtectedFolderIsOnlyLookedUpWhenAsked() async throws {
        let home = try TemporaryHome()
        try home.folder("Documents/repo/.git")
        let hub = DataHub(services: [FilesDataService(reader: LocalFileReader(home: home.root), clock: clock)], clock: clock)
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let connection = try await server.client(book).dataConnection()
            let paths = try await open(connection)
            let untouched = try await paths.request(FilesService.Request.stat, params: FileStatParams(path: "~/Documents/repo"), as: FileStat.self)
            #expect(untouched == FileStat(resolved: home.real + "/Documents/repo", exists: false, readable: false, home: home.real,
                                          homeRelative: "~/Documents/repo", protected: true, accessUnknown: true))
            let touched = try await paths.request(FilesService.Request.stat, params: FileStatParams(path: "~/Documents/repo", touch: true),
                                                  as: FileStat.self)
            #expect(touched == FileStat(resolved: home.real + "/Documents/repo", exists: true, kind: .directory, readable: true, home: home.real,
                                        homeRelative: "~/Documents/repo", repositoryToplevel: home.real + "/Documents/repo", protected: true))
            let listing = try await paths.request(FilesService.Request.list,
                                                  params: FileListParams(path: "~/Documents/repo", includeHidden: true, touch: true),
                                                  as: FileListing.self)
            #expect(listing.entries == [FileEntry(name: ".git", kind: .directory)])
            await paths.close()
            connection.close()
        }
    }

    @Test func aSymlinkIntoAProtectedFolderIsAnsweredWithoutReachingTheReader() async throws {
        let reader = RecordingFileReader()
        let lookup = RecordingLookup.fake(["/Users/cam/proj/link": .symlink(target: "/Users/cam/Documents/x"),
                                           "/Users/cam/proj/a": .symlink(target: "b"),
                                           "/Users/cam/proj/b": .symlink(target: "/Users/cam/Desktop/x"),
                                           "/Users/cam/proj/rel": .symlink(target: "../Downloads/y"),
                                           "/Users/cam/proj/loop": .symlink(target: "loop"),
                                           "/Users/cam/proj/out": .symlink(target: "../Developer")])
        let hub = DataHub(services: [FilesDataService(reader: reader, lookup: lookup.fileSystem, clock: clock, readFinished: nil)], clock: clock)
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let connection = try await server.client(book).dataConnection()
            let paths = try await open(connection)
            func stat(_ path: String, touch: Bool? = nil) async throws -> FileStat {
                try await paths.request(FilesService.Request.stat, params: FileStatParams(path: path, touch: touch), as: FileStat.self)
            }
            func list(_ path: String, touch: Bool? = nil) async -> DataErrorCode? {
                await failure { _ = try await paths.request(FilesService.Request.list, params: FileListParams(path: path, touch: touch), as: FileListing.self) }
            }

            for path in ["link", "link/inner", "a", "rel"] {
                #expect(try await stat("~/proj/" + path) == FileStat(resolved: "/Users/cam/proj/" + path, exists: false, readable: false,
                                                                      home: "/Users/cam", homeRelative: "~/proj/" + path,
                                                                      protected: true, accessUnknown: true))
                #expect(await list("~/proj/" + path) == .needsPermissionOnServer)
            }
            #expect(reader.paths.isEmpty)
            #expect(lookup.paths.allSatisfy { !ProtectedLocations.mayPrompt($0, homes: ["/Users/cam"]) })

            // A loop, and a link that stays outside protected folders, reach the reader as before.
            #expect(try await stat("~/proj/loop").accessUnknown == nil)
            #expect(try await stat("~/proj/out").accessUnknown == nil)
            #expect(await list("~/proj/out") == nil)
            #expect(reader.paths == ["/Users/cam/proj/loop", "/Users/cam/proj/out", "/Users/cam/proj/out"])

            // touch skips the walk.
            let walked = lookup.paths.count
            #expect(try await stat("~/proj/link", touch: true).accessUnknown == nil)
            #expect(await list("~/proj/link", touch: true) == nil)
            #expect(lookup.paths.count == walked)
            #expect(reader.paths.suffix(2) == ["/Users/cam/proj/link", "/Users/cam/proj/link"])
            await paths.close()
            connection.close()
        }
    }

    @Test func anyCaseOrNormalizationOfAProtectedPathIsAnsweredWithoutReachingTheReader() async throws {
        let home = "/Users/Jos\u{E9}"
        let reader = RecordingFileReader(home: home)
        let lookup = RecordingLookup.fake(["/Users/Jos\u{E9}/proj/link": .symlink(target: "/USERS/JOSE\u{301}/documents/x")])
        var limits = DataLimits.standard
        limits.operationsBurst = 64
        let hub = DataHub(services: [FilesDataService(reader: reader, lookup: lookup.fileSystem, clock: clock, readFinished: nil)],
                          limits: limits, clock: clock)
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let connection = try await server.client(book).dataConnection()
            let paths = try await open(connection)
            func stat(_ path: String, touch: Bool? = nil) async throws -> FileStat {
                try await paths.request(FilesService.Request.stat, params: FileStatParams(path: path, touch: touch), as: FileStat.self)
            }
            func list(_ path: String, touch: Bool? = nil) async -> DataErrorCode? {
                await failure { _ = try await paths.request(FilesService.Request.list, params: FileListParams(path: path, touch: touch), as: FileListing.self) }
            }

            for path in ["~/documents", "~/DOCUMENTS/x", "~/desktop/", "~/Library/mobile documents", "~/library/CLOUDSTORAGE/Box",
                         "/users/jos\u{E9}/Documents", "/Users/JOSE\u{301}/Downloads/a", "/Users/Jose\u{301}/Desktop",
                         "/volumes/Backup", "/system/volumes/data/Users/JOS\u{C9}/Documents", "~/De\u{17F}ktop", "~/proj/link",
                         "~/proj/link/inner"] {
                let answer = try await stat(path)
                #expect(answer.protected == true && answer.accessUnknown == true && !answer.exists, "\(path)")
                #expect(await list(path) == .needsPermissionOnServer, "\(path)")
            }
            #expect(reader.paths.isEmpty)
            #expect(lookup.paths.allSatisfy { !ProtectedLocations.mayPrompt($0, homes: [home]) })

            // Look-alikes reach the reader as before.
            for path in ["~/Documentsx", "~/Docum\u{E9}nts", "~/\u{FF24}ocuments"] {
                #expect(try await stat(path).accessUnknown == nil, "\(path)")
                #expect(await list(path) == nil, "\(path)")
            }
            #expect(reader.paths.count == 6)

            // touch still has the server look.
            #expect(try await stat("~/documents", touch: true).accessUnknown == nil)
            #expect(await list("~/DESKTOP", touch: true) == nil)
            #expect(reader.paths.suffix(2) == [home + "/documents", home + "/DESKTOP"])
            await paths.close()
            connection.close()
        }
    }

    @Test func aRealProtectedFolderInAnotherCaseIsOnlyLookedUpWhenAsked() async throws {
        let home = try TemporaryHome()
        try home.folder("Documents/repo/.git")
        let hub = DataHub(services: [FilesDataService(reader: LocalFileReader(home: home.root), clock: clock)], clock: clock)
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let connection = try await server.client(book).dataConnection()
            let paths = try await open(connection)
            let untouched = try await paths.request(FilesService.Request.stat, params: FileStatParams(path: "~/documents/REPO"), as: FileStat.self)
            #expect(untouched == FileStat(resolved: home.real + "/documents/REPO", exists: false, readable: false, home: home.real,
                                          homeRelative: "~/documents/REPO", protected: true, accessUnknown: true))
            #expect(await failure {
                _ = try await paths.request(FilesService.Request.list, params: FileListParams(path: "~/DOCUMENTS/repo"), as: FileListing.self)
            } == .needsPermissionOnServer)
            let touched = try await paths.request(FilesService.Request.stat, params: FileStatParams(path: "~/documents/repo", touch: true),
                                                  as: FileStat.self)
            #expect(touched.exists && touched.protected == true && touched.accessUnknown == nil)
            await paths.close()
            connection.close()
        }
    }

    @Test func aRealSymlinkIntoAProtectedFolderIsOnlyFollowedWhenAsked() async throws {
        let home = try TemporaryHome()
        try home.folder("Documents/repo/.git")
        try home.folder("proj")
        try home.link("proj/link", to: "../Documents/repo")
        try home.link("proj/loop", to: "loop")
        let hub = DataHub(services: [FilesDataService(reader: LocalFileReader(home: home.root), clock: clock)], clock: clock)
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let connection = try await server.client(book).dataConnection()
            let paths = try await open(connection)
            let untouched = try await paths.request(FilesService.Request.stat, params: FileStatParams(path: "~/proj/link"), as: FileStat.self)
            #expect(untouched == FileStat(resolved: home.real + "/proj/link", exists: false, readable: false, home: home.real,
                                          homeRelative: "~/proj/link", protected: true, accessUnknown: true))
            let touched = try await paths.request(FilesService.Request.stat, params: FileStatParams(path: "~/proj/link", touch: true),
                                                  as: FileStat.self)
            #expect(touched == FileStat(resolved: home.real + "/Documents/repo", exists: true, kind: .directory, readable: true, home: home.real,
                                        homeRelative: "~/Documents/repo", repositoryToplevel: home.real + "/Documents/repo", protected: true))
            let loop = try await paths.request(FilesService.Request.stat, params: FileStatParams(path: "~/proj/loop"), as: FileStat.self)
            #expect(loop.accessUnknown == nil && loop.kind == .symlink && !loop.readable)
            #expect(await failure {
                _ = try await paths.request(FilesService.Request.list, params: FileListParams(path: "~/proj/loop"), as: FileListing.self)
            } == .notFound)
            await paths.close()
            connection.close()
        }
    }

    @Test func observersAreNotOfferedFiles() async throws {
        let hub = DataHub(services: [FilesDataService(reader: BlockingFileReader(), clock: clock)], clock: clock)
        let watcher = try DeviceIdentity.ephemeral(name: "watcher")
        try await LoopbackServer.with(pairedClients: [watcher], permissions: [.observeOthers, .observeLocal], dataHub: hub) { server in
            let connection = try await server.client(watcher).dataConnection()
            #expect(connection.hello.capabilities.isEmpty)
            #expect(await failure { _ = try await open(connection) } == .notPermitted)
            connection.close()
        }
    }

    @Test func aBlockedReadTimesOutAndHoldsItsSlotUntilItReturns() async throws {
        let reader = BlockingFileReader()
        let (finished, finish) = AsyncStream<Void>.makeStream()
        let service = FilesDataService(reader: reader, clock: clock, deadline: .seconds(5), maxConcurrentReads: 1,
                                       readFinished: { finish.yield() })
        let hub = DataHub(services: [service], clock: clock)
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let connection = try await server.client(book).dataConnection()
            let paths = try await open(connection)
            var starts = reader.starts.makeAsyncIterator()
            var finishes = finished.makeAsyncIterator()

            async let slow = failure { _ = try await paths.request(FilesService.Request.stat, params: FileStatParams(path: "~/slow"), as: FileStat.self) }
            #expect(await starts.next() == "/Users/cam/slow")
            #expect(await clock.sleepers(where: { $0 == [.seconds(5)] }) == [.seconds(5)])
            clock.advance(by: .seconds(5))
            #expect(await slow == .timedOut)
            #expect(service.readsInFlight == 1)

            #expect(await failure { _ = try await paths.request(FilesService.Request.stat, params: FileStatParams(path: "~/fast"), as: FileStat.self) } == .limit)

            reader.release()
            await finishes.next()
            #expect(service.readsInFlight == 0)
            let fast = try await paths.request(FilesService.Request.stat, params: FileStatParams(path: "~/fast"), as: FileStat.self)
            #expect(fast.resolved == "/Users/cam/fast")
            #expect(await starts.next() == "/Users/cam/fast")
            await finishes.next()
            #expect(await clock.sleepers(where: { $0.isEmpty }).isEmpty)

            #expect(await failure { _ = try await paths.request(FilesService.Request.list, params: FileListParams(path: "~"), as: FileListing.self) } == .failed)
            await paths.close()
            connection.close()
        }
    }
    @Test func aReadPastTheConcurrentReadsIsRefusedReadsBusy() async throws {
        let reader = BlockingFileReader()
        let (finished, finish) = AsyncStream<Void>.makeStream()
        let service = FilesDataService(reader: reader, clock: clock, deadline: .seconds(5), maxConcurrentReads: 1,
                                       readFinished: { finish.yield() })
        let hub = DataHub(services: [service], clock: clock)
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let connection = try await server.client(book).dataConnection()
            let paths = try await open(connection)
            var starts = reader.starts.makeAsyncIterator()
            var finishes = finished.makeAsyncIterator()

            async let slow = paths.request(FilesService.Request.stat, params: FileStatParams(path: "~/slow"), as: FileStat.self)
            #expect(await starts.next() == "/Users/cam/slow")
            do {
                _ = try await paths.request(FilesService.Request.stat, params: FileStatParams(path: "~/fast"), as: FileStat.self)
                Issue.record("the read should be refused")
            } catch BelfryDataError.requestFailed(let error) {
                #expect(error == DataError(code: .limit, message: "the server is still waiting on earlier file reads; try again later",
                                           reason: DataErrorReason.readsBusy))
            }
            reader.release()
            #expect(try await slow.resolved == "/Users/cam/slow")
            await finishes.next()
            #expect(service.readsInFlight == 0)
            await paths.close()
            connection.close()
        }
    }

    @Test func closingTheSubscriptionCancelsABlockedRead() async throws {
        let reader = BlockingFileReader()
        let (finished, finish) = AsyncStream<Void>.makeStream()
        let service = FilesDataService(reader: reader, clock: clock, deadline: .seconds(5), maxConcurrentReads: 4,
                                       readFinished: { finish.yield() })
        let hub = DataHub(services: [service], clock: clock)
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let connection = try await server.client(book).dataConnection()
            let paths = try await open(connection)
            let other = try await open(connection)
            var starts = reader.starts.makeAsyncIterator()
            var finishes = finished.makeAsyncIterator()

            let slow = Task { () -> BelfryDataError? in
                do {
                    _ = try await paths.request(FilesService.Request.stat, params: FileStatParams(path: "~/slow"), as: FileStat.self)
                    return nil
                } catch {
                    return error as? BelfryDataError
                }
            }
            #expect(await starts.next() == "/Users/cam/slow")
            #expect(await clock.sleepers(where: { $0 == [.seconds(5)] }) == [.seconds(5)])
            // Another channel's read goes ahead while this one is blocked.
            let fast = try await other.request(FilesService.Request.stat, params: FileStatParams(path: "~/fast"), as: FileStat.self)
            #expect(fast.resolved == "/Users/cam/fast")
            #expect(await starts.next() == "/Users/cam/fast")
            await finishes.next()

            await paths.close()
            #expect(await slow.value == .closed)
            // The server cancelled the request: its deadline timer is gone, the read keeps its slot.
            #expect(await clock.sleepers(where: { $0.isEmpty }).isEmpty)
            #expect(service.readsInFlight == 1)
            reader.release()
            await finishes.next()
            #expect(service.readsInFlight == 0)
            await other.close()
            connection.close()
        }
    }
}
#endif
