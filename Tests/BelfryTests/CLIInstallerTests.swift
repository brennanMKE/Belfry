// CLIInstallerTests.swift

#if os(macOS)
@testable import BelfryAppKit
import BelfryProtocol
import Foundation
import Testing

@Suite final class CLIInstallerTests {
    let root: URL
    let app: URL
    let bin: String

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "cli-installer-\(UUID().uuidString)")
        app = root.appending(path: "Applications/Belfry.app")
        bin = root.appending(path: "bin").path(percentEncoded: false)
        let helpers = app.appending(path: "Contents/Helpers")
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        let cli = helpers.appending(path: "belfry")
        try Data("#!/bin/sh\n".utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path(percentEncoded: false))
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func installer(_ variant: BelfryVariant = .prod, bundle: URL? = nil) -> CLIInstaller {
        CLIInstaller(variant: variant, bundleURL: bundle ?? app, installDirectory: bin)
    }

    @Test func namesTheCommandAfterTheVariant() {
        #expect(CLIInstaller(variant: .prod, bundleURL: app).installPath == "/usr/local/bin/belfry")
        #expect(CLIInstaller(variant: .beta, bundleURL: app).installPath == "/usr/local/bin/belfry-beta")
        #expect(installer().bundledPath.hasSuffix("Belfry.app/Contents/Helpers/belfry"))
    }

    @Test func installsALinkToTheCopyInTheApp() throws {
        let installer = installer()
        #expect(installer.state() == .notInstalled)
        try runShell(try installer.installCommand())
        #expect(installer.state() == .installedHere)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: installer.installPath) == installer.bundledPath)
        try runShell(try #require(try installer.uninstallCommand()))
        #expect(installer.state() == .notInstalled)
        #expect(try installer.uninstallCommand() == nil)
    }

    @Test func replacesALinkToAnotherCopyEvenWhenItDangles() throws {
        let installer = installer()
        try FileManager.default.createSymbolicLink(atPath: installer.installPath, withDestinationPath: "/gone/Belfry.app/Contents/Helpers/belfry")
        #expect(installer.state() == .installedElsewhere("/gone/Belfry.app/Contents/Helpers/belfry"))
        try runShell(try installer.installCommand())
        #expect(installer.state() == .installedHere)
    }

    @Test func neverReplacesAPlainFile() throws {
        let installer = installer()
        try Data("mine".utf8).write(to: URL(fileURLWithPath: installer.installPath))
        #expect(installer.state() == .blockedByFile)
        #expect(throws: CLIInstallerError.blockedByFile(installer.installPath)) { try installer.installCommand() }
        #expect(throws: CLIInstallerError.blockedByFile(installer.installPath)) { try installer.uninstallCommand() }
    }

    @Test func refusesBuildFoldersAndTranslocatedCopies() throws {
        let built = root.appending(path: "DerivedData/Build/Products/Release/Belfry.app")
        let moved = root.appending(path: "private/var/folders/AppTranslocation/X/d/Belfry.app")
        for bundle in [built, moved] {
            let helpers = bundle.appending(path: "Contents/Helpers")
            try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: app.appending(path: "Contents/Helpers/belfry"), to: helpers.appending(path: "belfry"))
        }
        #expect(throws: CLIInstallerError.bundleNotDurable(built.path(percentEncoded: false))) { try installer(bundle: built).installCommand() }
        #expect(throws: CLIInstallerError.bundleTranslocated(moved.path(percentEncoded: false))) { try installer(bundle: moved).installCommand() }
    }

    @Test func refusesWhenTheAppHasNoCommand() {
        #expect(throws: CLIInstallerError.bundledBinaryNotFound) { try installer(.beta).installCommand() }
    }

    @Test func quotesPathsWithSpacesAndQuotes() {
        #expect(CLIInstaller.quoted("/Applications/Belfry Beta.app") == "'/Applications/Belfry Beta.app'")
        #expect(CLIInstaller.quoted("it's") == "'it'\\''s'")
    }

    /// Runs the installer's command the way `do shell script` does, without the privileges.
    private func runShell(_ command: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }
}
#endif
