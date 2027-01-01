// PromptsService.swift

import Foundation

/// `prompts/1`: the permission prompts macOS shows on the server's screen now (issue 0278).
///
/// Open `{service: "prompts", version: 1, topic: "prompts"}`, no params; every snapshot is a
/// `PromptsSnapshot`, sent at the start and whenever it changes. macOS servers only, for devices
/// with `controlOwn`. It only reports: nothing here answers a prompt.
public enum PromptsService {
    public static let version = 1
    public static let topic = "prompts"
    /// Prompts in one snapshot; `PromptsSnapshot.omitted` counts the rest.
    public static let maxPrompts = 32
    /// UTF-8 bytes of a `programName` or `appName`.
    public static let maxNameBytes = 128
    public static let maxIDBytes = 64

    /// Whether `text` can be a `PromptPermission`: as an id, and with dots (`system.privilege.admin`).
    public static func isValidPermission(_ text: String) -> Bool {
        isValidID(text.replacing(".", with: "-"))
    }

    public static func isValidID(_ id: String) -> Bool {
        (1...maxIDBytes).contains(id.utf8.count) && id.utf8.allSatisfy {
            switch $0 {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "_"): true
            default: false
            }
        }
    }
}

public struct PromptsSnapshot: Codable, Sendable, Equatable {
    /// The open prompts, the oldest first, at most `PromptsService.maxPrompts`.
    public var prompts: [PermissionPrompt]
    /// How many more are open; absent for none.
    public var omitted: Int?
    /// The server's clock.
    public var asOf: Date
    public var watcher: PromptWatcherState
    /// Absent means true. False when the detector can't check everything, for example behind a
    /// locked screen.
    public var complete: Bool?
    /// Why the list may be incomplete or the detector can't look, when it says so. Absent means
    /// unknown, not that the screen is unlocked: on macOS 26 a lock alone isn't reported.
    public var reason: PromptWatchReason?

    public init(prompts: [PermissionPrompt], omitted: Int? = nil, asOf: Date, watcher: PromptWatcherState, complete: Bool? = nil,
                reason: PromptWatchReason? = nil) {
        self.prompts = prompts
        self.omitted = omitted
        self.asOf = asOf
        self.watcher = watcher
        self.complete = complete
        self.reason = reason
    }

    /// Whether a prompt that isn't in `prompts` is gone. When false a client keeps the prompts it
    /// had. With `omitted`, a missing one may only have been left out.
    public var missingMeansCleared: Bool { watcher == .running && complete != false && (omitted ?? 0) == 0 }
}

public struct PermissionPrompt: Codable, Sendable, Equatable, Identifiable {
    /// The same for as long as the prompt is open, also when the detector or the server restarts,
    /// and never used again (`PromptsService.isValidID`).
    public var id: String
    public var kind: PromptKind
    /// Whether it is a permission prompt for sure. Absent means unknown.
    public var confidence: PromptConfidence?
    /// macOS's name for it (`kTCCServiceCamera`), when known.
    public var permission: PromptPermission?
    public var firstSeenAt: Date
    public var origin: PromptOrigin
    /// Only with `PromptOrigin.thisServer`, when it is known.
    public var source: PromptSource?
    /// The terminal the asking program runs in: only when proven, and when this device may see it.
    public var terminalID: String?
    /// The asking program. Another program's text: show it as plain text only.
    public var programName: String?
    /// The responsible app, with `PromptOrigin.otherApp`, or with `notKnown` when only its name is
    /// known (local network). Also another program's text.
    public var appName: String?
    /// Absent means not verified.
    public var appNameVerified: Bool?

    public init(id: String, kind: PromptKind, permission: PromptPermission? = nil, firstSeenAt: Date, origin: PromptOrigin,
                source: PromptSource? = nil, terminalID: String? = nil, programName: String? = nil, appName: String? = nil,
                appNameVerified: Bool? = nil, confidence: PromptConfidence? = nil) {
        self.id = id
        self.kind = kind
        self.confidence = confidence
        self.permission = permission
        self.firstSeenAt = firstSeenAt
        self.origin = origin
        self.source = source
        self.terminalID = terminalID
        self.programName = programName
        self.appName = appName
        self.appNameVerified = appNameVerified
    }
}

public enum PromptWatcherState: BelfryOpenEnum {
    case running
    /// Switched off on the server.
    case off
    /// Switched on, but `promptwatch` isn't there.
    case notInstalled
    /// Not started yet, ended, or can't list windows.
    case failed
    case unknown(String)

    public static let allCases: [PromptWatcherState] = [.running, .off, .notInstalled, .failed]

    public var rawValue: String {
        switch self {
        case .running: "running"
        case .off: "off"
        case .notInstalled: "notInstalled"
        case .failed: "failed"
        case .unknown(let value): value
        }
    }
}

public enum PromptConfidence: BelfryOpenEnum {
    case certain
    /// It can also be an ordinary alert, which macOS draws alike.
    case possible
    case unknown(String)

    public static let allCases: [PromptConfidence] = [.certain, .possible]

    public var rawValue: String {
        switch self {
        case .certain: "certain"
        case .possible: "possible"
        case .unknown(let value): value
        }
    }
}

/// Why the detector can't see everything, in `promptwatch`'s words.
public enum PromptWatchReason: BelfryOpenEnum {
    case screenLocked, cannotListWindows
    /// The screen shows another user's session or the login window.
    case sessionNotInFront
    case loginWindow
    case unknown(String)

    public static let allCases: [PromptWatchReason] = [.screenLocked, .cannotListWindows, .sessionNotInFront, .loginWindow]

    public var rawValue: String {
        switch self {
        case .screenLocked: "screen-locked"
        case .cannotListWindows: "cannot-list-windows"
        case .sessionNotInFront: "session-not-in-front"
        case .loginWindow: "login-window"
        case .unknown(let value): value
        }
    }
}

public enum PromptOrigin: BelfryOpenEnum {
    /// This server, or a program it started.
    case thisServer
    /// Another Belfry on that Mac.
    case otherBelfry
    /// Batty or Batty Beta on that Mac, or a program in one of its terminals.
    case batty
    case otherApp
    /// Sent when it isn't known.
    case notKnown
    case unknown(String)

    public static let allCases: [PromptOrigin] = [.thisServer, .otherBelfry, .batty, .otherApp, .notKnown]

    public var rawValue: String {
        switch self {
        case .thisServer: "thisServer"
        case .otherBelfry: "otherBelfry"
        case .batty: "batty"
        case .otherApp: "otherApp"
        case .notKnown: "unknown"
        case .unknown(let value): value
        }
    }
}

public enum PromptSource: BelfryOpenEnum {
    /// One of this server's terminals.
    case terminal
    /// The server's own work, such as `git` for a data service.
    case server
    case unknown(String)

    public static let allCases: [PromptSource] = [.terminal, .server]

    public var rawValue: String {
        switch self {
        case .terminal: "terminal"
        case .server: "server"
        case .unknown(let value): value
        }
    }
}

/// What a prompt asks for, in `promptwatch`'s words.
public enum PromptKind: BelfryOpenEnum {
    case folder, removableVolumes, contacts, calendar, camera, microphone, automation, accessibility, localNetwork
    case gatekeeper, keychain, password
    /// One of the two; it can't tell which.
    case keychainOrPassword
    /// A privacy prompt of an unknown kind.
    case privacy
    case unknown(String)

    public static let allCases: [PromptKind] = [
        .folder, .removableVolumes, .contacts, .calendar, .camera, .microphone, .automation, .accessibility, .localNetwork,
        .gatekeeper, .keychain, .password, .keychainOrPassword, .privacy,
    ]

    public var rawValue: String {
        switch self {
        case .folder: "folder"
        case .removableVolumes: "removable-volumes"
        case .contacts: "contacts"
        case .calendar: "calendar"
        case .camera: "camera"
        case .microphone: "microphone"
        case .automation: "automation"
        case .accessibility: "accessibility"
        case .localNetwork: "local-network"
        case .gatekeeper: "gatekeeper"
        case .keychain: "keychain"
        case .password: "password"
        case .keychainOrPassword: "keychain-or-password"
        case .privacy: "privacy"
        case .unknown(let value): value
        }
    }
}

/// macOS's service name for a permission; a new one decodes like the others.
public struct PromptPermission: RawRepresentable, Codable, Hashable, Sendable {
    public var rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }

    public static let desktopFolder = PromptPermission(rawValue: "kTCCServiceSystemPolicyDesktopFolder")
    public static let documentsFolder = PromptPermission(rawValue: "kTCCServiceSystemPolicyDocumentsFolder")
    public static let downloadsFolder = PromptPermission(rawValue: "kTCCServiceSystemPolicyDownloadsFolder")
    public static let removableVolumes = PromptPermission(rawValue: "kTCCServiceSystemPolicyRemovableVolumes")
    public static let networkVolumes = PromptPermission(rawValue: "kTCCServiceSystemPolicyNetworkVolumes")
    public static let camera = PromptPermission(rawValue: "kTCCServiceCamera")
    public static let microphone = PromptPermission(rawValue: "kTCCServiceMicrophone")
}
