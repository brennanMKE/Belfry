// ProgramSigner.swift

#if canImport(Darwin)
import Darwin
#endif

/// Who signed a running program, as far as `prompts/1` tells them apart (issue 0278).
public enum ProgramSigner: Sendable, Equatable {
    case belfry
    case batty
    case other

    static let team = "XV8BAAVZ6V"
    static let belfryIdentifiers: Set<String> = [
        "co.sstools.Belfry", "co.sstools.Belfry.beta", "belfry-host", "belfry-host-beta", "belfry", "belfry-beta",
    ]
    static let battyIdentifiers: Set<String> = [
        "co.sstools.Batty", "co.sstools.Batty.beta", "BattyHost", "BattyGateway", "BattyBroker", "batty",
    ]

    /// What the kernel holds about a running program's signature.
    struct Signature: Sendable, Equatable {
        var flags: UInt32
        var category: UInt32?
        var identifier: String?
        var team: String?
    }

    /// Ours only with a signature that is still valid, isn't being debugged, and was made with a
    /// Developer ID certificate of our team: an ad hoc signature can carry any identifier.
    init(_ signature: Signature) {
        let valid: UInt32 = 0x1, debugged: UInt32 = 0x1000_0000
        let developerID: UInt32 = 6
        guard signature.flags & valid != 0, signature.flags & debugged == 0, signature.category == developerID,
              signature.team == Self.team, let identifier = signature.identifier else {
            self = .other
            return
        }
        self = Self.belfryIdentifiers.contains(identifier) ? .belfry : Self.battyIdentifiers.contains(identifier) ? .batty : .other
    }

    #if canImport(Darwin)
    /// Nil when there is no such process or the kernel won't say. Asks only the kernel: the
    /// Security framework reads the program's file, which for one on a guarded folder or a network
    /// volume needs a permission itself (checked in a VM, issue 0278).
    public static func of(_ pid: Int32) -> ProgramSigner? {
        signature(of: pid).map(ProgramSigner.init)
    }

    /// Whether `pid` has a controlling terminal; nil when there is no such process.
    public static func hasTerminal(_ pid: Int32) -> Bool? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.e_tdev != UInt32.max
    }

    private typealias CSOps = @convention(c) (pid_t, UInt32, UnsafeMutableRawPointer?, Int) -> Int32
    private static let csops: CSOps? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "csops").map { unsafeBitCast($0, to: CSOps.self) }

    static func signature(of pid: Int32) -> Signature? {
        let status: UInt32 = 0, identity: UInt32 = 11, teamID: UInt32 = 14, validationCategory: UInt32 = 17
        var flags: UInt32 = 0
        guard pid > 0, let csops, csops(pid, status, &flags, MemoryLayout<UInt32>.size) == 0 else { return nil }
        var category: UInt32 = 0
        let hasCategory = csops(pid, validationCategory, &category, MemoryLayout<UInt32>.size) == 0
        // Both answers are an 8-byte header and a C string.
        func text(_ operation: UInt32) -> String? {
            var buffer = [UInt8](repeating: 0, count: 1_024)
            guard csops(pid, operation, &buffer, buffer.count) == 0 else { return nil }
            return String(decoding: buffer.dropFirst(8).prefix { $0 != 0 }, as: UTF8.self)
        }
        return Signature(flags: flags, category: hasCategory ? category : nil, identifier: text(identity), team: text(teamID))
    }
    #else
    public static func of(_ pid: Int32) -> ProgramSigner? { nil }
    public static func hasTerminal(_ pid: Int32) -> Bool? { nil }
    #endif
}
