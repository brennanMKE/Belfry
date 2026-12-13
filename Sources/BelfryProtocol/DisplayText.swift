// DisplayText.swift

/// Text from a peer or a program, made safe to print on one line of a terminal or a log
/// (issue 0120): nothing in it can move the cursor, rewrite the screen or reorder what follows.
public enum DisplayText {
    /// Control characters (C0, DEL and C1), line and paragraph separators, and format characters
    /// such as bidi overrides. ZWNJ and ZWJ are allowed: emoji sequences and some scripts need them.
    public static func isUnsafe(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator: true
        case .format: scalar.value != 0x200C && scalar.value != 0x200D
        default: false
        }
    }

    public static func isSafe(_ text: String) -> Bool {
        !text.unicodeScalars.contains(where: isUnsafe)
    }

    /// `text` with every run of unsafe characters replaced by one space.
    public static func oneLine(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        var replacing = false
        for scalar in text.unicodeScalars {
            if isUnsafe(scalar) {
                if !replacing { result.append(" ") }
                replacing = true
            } else {
                result.append(scalar)
                replacing = false
            }
        }
        return String(result)
    }
}

/// The name a device gives itself when it pairs: 1 to 64 characters after trimming, on one line,
/// without control or format characters. It comes from a peer that hasn't proved anything yet.
public enum DeviceName {
    public static let maxCharacters = 64

    /// Why `name` (already trimmed) is invalid, or nil when it is valid.
    public static func problem(with name: String) -> String? {
        guard !name.isEmpty, name.count <= maxCharacters else {
            return "device name must be 1 to \(maxCharacters) characters"
        }
        return DisplayText.isSafe(name) ? nil : "device name must be one line without control or format characters"
    }
}
