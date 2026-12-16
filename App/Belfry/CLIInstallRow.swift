// CLIInstallRow.swift

import AppKit
import BelfryAppKit
import Observation
import SwiftUI

/// The Settings row that installs `belfry` in /usr/local/bin, as Batty's Settings does for
/// `batty`. Asks for an administrator's password through the standard macOS prompt.
@MainActor @Observable
final class CLIInstallModel {
    enum Phase: Equatable {
        case idle
        case working
        case failed(String)
    }

    private(set) var state: CLIInstaller.State = .notInstalled
    private(set) var phase: Phase = .idle
    let installer = CLIInstaller(variant: AppVariant.current, bundleURL: Bundle.main.bundleURL)

    func refresh() { state = installer.state() }

    func install() {
        run(prompt: "\(AppVariant.current.displayName) needs administrator access to install \(installer.commandName) in /usr/local/bin.") { () throws(CLIInstallerError) -> String? in
            try installer.installCommand()
        }
    }

    func uninstall() {
        run(prompt: "\(AppVariant.current.displayName) needs administrator access to remove \(installer.commandName) from /usr/local/bin.") { () throws(CLIInstallerError) -> String? in
            try installer.uninstallCommand()
        }
    }

    private func run(prompt: String, command: () throws(CLIInstallerError) -> String?) {
        phase = .working
        defer { refresh() }
        do {
            guard let command = try command() else { phase = .idle; return }
            try Self.runPrivileged(command, prompt: prompt)
            phase = .idle
        } catch .cancelled {
            phase = .idle
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    private static func runPrivileged(_ command: String, prompt: String) throws(CLIInstallerError) {
        func escaped(_ text: String) -> String {
            text.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"")
        }
        let source = "do shell script \"\(escaped(command))\" with prompt \"\(escaped(prompt))\" with administrator privileges"
        guard let script = NSAppleScript(source: source) else { throw .failed("Couldn't prepare the authorization prompt.") }
        var errorInfo: NSDictionary?
        script.executeAndReturnError(&errorInfo)
        guard let errorInfo else { return }
        if errorInfo[NSAppleScript.errorNumber] as? Int == -128 { throw .cancelled }
        throw .failed(errorInfo[NSAppleScript.errorMessage] as? String ?? "")
    }
}

struct CLIInstallRow: View {
    @Bindable var model: CLIInstallModel

    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: model.installer.commandName)
                Text("Links \(model.installer.installPath) to the command in this app, so you, your scripts and agents can run it in any terminal. It follows the app's updates.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                switch (model.phase, model.state) {
                case (.failed(let reason), _):
                    Text(reason).font(.caption).foregroundStyle(.red)
                case (_, .blockedByFile):
                    Text("\(model.installer.installPath) already exists and isn't a link Belfry made. Remove it, then install again.")
                        .font(.caption).foregroundStyle(.red)
                case (_, .installedElsewhere(let target)):
                    Text("It links to another copy (\(target)). Installing points it at this one.")
                        .font(.caption).foregroundStyle(.orange)
                default:
                    EmptyView()
                }
            }
            Spacer()
            if model.phase == .working {
                ProgressView().controlSize(.small)
            } else if model.state == .installedHere {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Button("Uninstall", role: .destructive) { model.uninstall() }
            } else {
                Button("Install") { model.install() }
            }
        }
        .onAppear { model.refresh() }
    }
}
