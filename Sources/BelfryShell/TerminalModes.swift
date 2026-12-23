// TerminalModes.swift

import Foundation

/// The terminal modes that change what a client's keys, pastes and mouse send, followed through
/// output bytes (issue 0192): DEC private modes (cursor keys, mouse tracking and encodings, focus
/// events, bracketed paste), the keypad, the alternate screen, xterm's modifyOtherKeys and the
/// kitty keyboard flags of each screen. A byte scanner, not an emulator; a sequence split across
/// `feed` calls is followed. `ESC c` resets everything, `CSI ! p` the cursor keys and keypad.
public struct TerminalModes: Sendable, Equatable, Codable {
    /// DEC private modes followed. 66 (DECNKM) is the keypad, which `ESC =` and `ESC >` also set.
    public static let decModes: Set<Int> = [1, 9, 66, 1000, 1002, 1003, 1004, 1005, 1006, 1015, 1016, 2004]
    static let alternateScreenModes: Set<Int> = [47, 1047, 1049]
    static let keypadMode = 66
    private static let maxParameters = 64

    /// One screen's kitty keyboard flags: the flags without a push, then each push; the last is
    /// in force.
    public struct KittyFlags: Sendable, Equatable, Codable {
        /// The most entries kept, the first included; a push past it drops the oldest.
        static let limit = 8
        static let allFlags = 0x1F

        public private(set) var entries: [Int] = [0]

        public init() {}

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let stored = try container.decodeIfPresent([Int].self, forKey: .entries) ?? []
            entries = stored.isEmpty ? [0] : stored.suffix(Self.limit).map { $0 & Self.allFlags }
        }

        var isDefault: Bool { entries == [0] }

        mutating func push(_ flags: Int) {
            entries.append(flags & Self.allFlags)
            if entries.count > Self.limit { entries.removeFirst() }
        }

        mutating func pop(_ count: Int) {
            entries = count < entries.count ? Array(entries.dropLast(count)) : [0]
        }

        mutating func set(_ flags: Int, mode: Int) {
            let flags = flags & Self.allFlags
            let last = entries.count - 1
            switch mode {
            case 1: entries[last] = flags
            case 2: entries[last] |= flags
            case 3: entries[last] &= ~flags
            default: break
            }
        }

        /// Puts a screen whose flags are in any state into this one.
        var sequence: String {
            "\u{1B}[<\(Self.limit)u" + (entries[0] == 0 ? "" : "\u{1B}[=\(entries[0]);1u")
                + entries.dropFirst().map { "\u{1B}[>\($0)u" }.joined()
        }
    }

    /// Never remove or rename a case: a newer image reads an older one's hand-off.
    private enum Parse: String, Sendable, Codable {
        case ground, escape, csi, string, stringEscape
    }

    private var parse: Parse = .ground
    private var parameters: [UInt8] = []
    private var intermediates: [UInt8] = []
    private var overflow = false
    private var isOSC = false

    /// The followed DEC private modes that are set, oldest set first: of two mouse modes that
    /// exclude each other, the later wins when they are set again in this order.
    public private(set) var setModes: [Int] = []
    public private(set) var alternateScreen = false
    public private(set) var mainKitty = KittyFlags()
    /// Cleared when the program leaves the alternate screen, so a screen it enters again starts
    /// with none, as on an emulator that a replay put there.
    public private(set) var alternateKitty = KittyFlags()
    /// xterm's modifyOtherKeys level (`CSI > 4 ; n m`); 0 when off.
    public private(set) var modifyOtherKeys = 0

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case parse, parameters, intermediates, overflow, isOSC, setModes, alternateScreen, mainKitty, alternateKitty
        case modifyOtherKeys
    }

    /// Every field is optional and checked, so a damaged or older hand-off reads as fresh modes
    /// rather than failing the terminal's adoption.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        parse = (try? container.decodeIfPresent(Parse.self, forKey: .parse)) ?? .ground
        parameters = Array(((try? container.decodeIfPresent([UInt8].self, forKey: .parameters)) ?? []).prefix(Self.maxParameters))
        intermediates = Array(((try? container.decodeIfPresent([UInt8].self, forKey: .intermediates)) ?? []).prefix(Self.maxParameters))
        overflow = (try? container.decodeIfPresent(Bool.self, forKey: .overflow)) ?? false
        isOSC = (try? container.decodeIfPresent(Bool.self, forKey: .isOSC)) ?? false
        var seen = Set<Int>()
        setModes = ((try? container.decodeIfPresent([Int].self, forKey: .setModes)) ?? [])
            .filter { Self.decModes.contains($0) && seen.insert($0).inserted }
        alternateScreen = (try? container.decodeIfPresent(Bool.self, forKey: .alternateScreen)) ?? false
        mainKitty = (try? container.decodeIfPresent(KittyFlags.self, forKey: .mainKitty)) ?? KittyFlags()
        alternateKitty = (try? container.decodeIfPresent(KittyFlags.self, forKey: .alternateKitty)) ?? KittyFlags()
        modifyOtherKeys = max(0, min(4, (try? container.decodeIfPresent(Int.self, forKey: .modifyOtherKeys)) ?? 0))
    }

    /// Whether a fresh emulator is already in these modes.
    public var isDefault: Bool {
        setModes.isEmpty && !alternateScreen && mainKitty.isDefault && alternateKitty.isDefault && modifyOtherKeys == 0
    }

    public func isSet(_ mode: Int) -> Bool { setModes.contains(mode) }

    /// The bytes that put a fresh emulator (just reset) into these modes; empty when it already
    /// is. The main screen's kitty flags come first, then the alternate screen with its own flags,
    /// so output that follows lands on the screen the program is using; then the modes, oldest set
    /// first. Only escape sequences, all ASCII.
    public var restore: Data {
        var text = ""
        if !mainKitty.isDefault { text += mainKitty.sequence }
        if alternateScreen {
            text += "\u{1B}[?1049h"
            if !alternateKitty.isDefault { text += alternateKitty.sequence }
        }
        for mode in setModes {
            text += mode == Self.keypadMode ? "\u{1B}=" : "\u{1B}[?\(mode)h"
        }
        if modifyOtherKeys != 0 { text += "\u{1B}[>4;\(modifyOtherKeys)m" }
        return Data(text.utf8)
    }

    public mutating func feed(_ data: Data) {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            guard let base = bytes.baseAddress else { return }
            var index = 0
            while index < bytes.count {
                if parse == .ground {
                    guard let found = memchr(base + index, 0x1B, bytes.count - index) else { return }
                    index = UnsafeRawPointer(found) - base
                }
                step(bytes[index])
                index += 1
            }
        }
    }

    private mutating func step(_ byte: UInt8) {
        switch parse {
        case .ground:
            if byte == 0x1B { startEscape() }
        case .escape:
            switch byte {
            case 0x1B:
                startEscape()
            case 0x18, 0x1A:
                parse = .ground
            case 0x20...0x2F:
                intermediates.append(byte)
                if intermediates.count > Self.maxParameters { parse = .ground }
            case 0x30...0x7E:
                dispatchEscape(byte)
            default:
                break
            }
        case .csi:
            switch byte {
            case 0x30...0x3F:
                if intermediates.isEmpty, parameters.count < Self.maxParameters {
                    parameters.append(byte)
                } else {
                    overflow = true
                }
            case 0x20...0x2F:
                if intermediates.count < Self.maxParameters { intermediates.append(byte) } else { overflow = true }
            case 0x40...0x7E:
                if !overflow { dispatchCSI(final: byte) }
                parse = .ground
            case 0x1B:
                startEscape()
            case 0x18, 0x1A:
                parse = .ground
            default:
                break
            }
        case .string:
            switch byte {
            case 0x07 where isOSC, 0x18, 0x1A:
                parse = .ground
            case 0x1B:
                parse = .stringEscape
            default:
                break
            }
        case .stringEscape:
            if byte == UInt8(ascii: "\\") {
                parse = .ground
            } else {
                // An escape that isn't the string terminator ends the string and starts a sequence.
                startEscape()
                step(byte)
            }
        }
    }

    private mutating func startEscape() {
        parse = .escape
        intermediates.removeAll(keepingCapacity: true)
    }

    private mutating func dispatchEscape(_ final: UInt8) {
        parse = .ground
        guard intermediates.isEmpty else { return }
        switch final {
        case UInt8(ascii: "["):
            parse = .csi
            parameters.removeAll(keepingCapacity: true)
            overflow = false
        case UInt8(ascii: "]"), UInt8(ascii: "P"), UInt8(ascii: "_"), UInt8(ascii: "^"), UInt8(ascii: "X"):
            parse = .string
            isOSC = final == UInt8(ascii: "]")
        case UInt8(ascii: "c"):
            self = TerminalModes()
        case UInt8(ascii: "="):
            setMode(Self.keypadMode, true)
        case UInt8(ascii: ">"):
            setMode(Self.keypadMode, false)
        default:
            break
        }
    }

    private mutating func dispatchCSI(final: UInt8) {
        let marker = parameters.first.flatMap { (0x3C...0x3F).contains($0) ? $0 : nil }
        let values = (marker == nil ? parameters[...] : parameters.dropFirst())
            .split(separator: UInt8(ascii: ";"), omittingEmptySubsequences: false)
            .map { Int(String(decoding: $0, as: UTF8.self)) }
        if intermediates == [UInt8(ascii: "!")], final == UInt8(ascii: "p"), marker == nil {
            setMode(1, false)
            setMode(Self.keypadMode, false)
            return
        }
        guard intermediates.isEmpty else { return }
        switch (marker, final) {
        case (UInt8(ascii: "?"), UInt8(ascii: "h")), (UInt8(ascii: "?"), UInt8(ascii: "l")):
            let on = final == UInt8(ascii: "h")
            for case let mode? in values {
                if Self.alternateScreenModes.contains(mode) {
                    if alternateScreen, !on { alternateKitty = KittyFlags() }
                    alternateScreen = on
                } else if Self.decModes.contains(mode) {
                    setMode(mode, on)
                }
            }
        case (UInt8(ascii: ">"), UInt8(ascii: "u")), (UInt8(ascii: "<"), UInt8(ascii: "u")), (UInt8(ascii: "="), UInt8(ascii: "u")):
            let first = values.first ?? nil
            var flags = alternateScreen ? alternateKitty : mainKitty
            switch marker {
            case UInt8(ascii: ">"): flags.push(first ?? 0)
            case UInt8(ascii: "<"): flags.pop(max(1, first ?? 1))
            default: flags.set(first ?? 0, mode: (values.count > 1 ? values[1] : nil) ?? 1)
            }
            if alternateScreen { alternateKitty = flags } else { mainKitty = flags }
        case (UInt8(ascii: ">"), UInt8(ascii: "m")):
            guard values.first == 4 else { return }
            modifyOtherKeys = max(0, min(4, (values.count > 1 ? values[1] : nil) ?? 0))
        default:
            break
        }
    }

    private mutating func setMode(_ mode: Int, _ on: Bool) {
        setModes.removeAll { $0 == mode }
        if on { setModes.append(mode) }
    }
}
