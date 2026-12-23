// BelfryProject.swift

import Foundation

/// A saved Project in Belfry's own format (issue 0184), kept in the `belfry.projects` collection
/// of `documents/1` (0182): what any client, and `belfry project` on a host, needs to open the
/// Project's terminals. docs/project-format.md describes it and docs/project-format.schema.json
/// is its JSON Schema.
///
/// Not `Codable`: a Project is read from and written to JSON text (`init(json:)`, `json`) so that
/// members it doesn't know, at any level, are kept byte for byte and written back. Unknown values
/// and `extensions` values are held as JSON text and never decoded.
public struct BelfryProject: Sendable, Equatable {
    public static let collection = "belfry.projects"
    /// The version this reader takes and writes. Additive changes keep it.
    public static let formatVersion = 1

    public static let maxNameCharacters = 128
    public static let maxTabs = 64
    public static let maxFolderBytes = 4096
    public static let maxCommandBytes = 4096
    public static let maxSymbolBytes = 64
    public static let maxFallbackCharacters = 4
    public static let maxFallbackBytes = 32
    public static let maxExtensionNameBytes = 64
    public static let maxExtensionBytes = 32 * 1024

    /// A UUID string. Also the document's id in `belfry.projects`.
    public var id: String
    public var name: String
    /// `#RRGGBB`.
    public var color: String?
    public var icon: Icon?
    /// On the host: absolute, `~` or `~/...`.
    public var folder: String
    public var tabs: [Tab]
    /// By client name (`batty`): each a JSON value, as text, that Belfry never reads.
    public var extensions: [String: String]
    /// Top-level members this version doesn't know, in their order, as read.
    public internal(set) var unknown: [Member]

    public init(id: String = UUID().uuidString, name: String, folder: String, color: String? = nil, icon: Icon? = nil,
                tabs: [Tab] = [], extensions: [String: String] = [:]) {
        self.id = id
        self.name = name
        self.folder = folder
        self.color = color
        self.icon = icon
        self.tabs = tabs
        self.extensions = extensions
        self.unknown = []
    }

    /// An SF Symbol name, with text for clients that lack SF Symbols.
    public struct Icon: Sendable, Equatable {
        /// `a-z 0-9 . _ -`, 1 to `maxSymbolBytes`.
        public var symbol: String
        /// 1 to `maxFallbackCharacters` characters, such as an emoji or initials.
        public var fallback: String?
        public internal(set) var unknown: [Member]

        public init(symbol: String, fallback: String? = nil) {
            self.symbol = symbol
            self.fallback = fallback
            self.unknown = []
        }
    }

    /// One terminal of the Project, in order.
    public struct Tab: Sendable, Equatable {
        /// A UUID string set when the Tab is made and never changed: a run's slot (0186).
        public var id: String
        public var title: String?
        /// Relative to the Project's folder; absent is the folder itself.
        public var folder: String?
        /// Typed into the Tab's login shell once it starts, never run in its place.
        public var command: String?
        public internal(set) var unknown: [Member]

        public init(id: String = UUID().uuidString, title: String? = nil, folder: String? = nil, command: String? = nil) {
            self.id = id
            self.title = title
            self.folder = folder
            self.command = command
            self.unknown = []
        }
    }

    /// A member kept as read: its key and its value's JSON text.
    public struct Member: Sendable, Equatable {
        public var key: String
        public var json: String
    }

    /// Why a Project was refused: the member's path (`tabs[2].folder`, empty for the whole
    /// document) and what is wrong. Never holds the value.
    public struct Problem: Error, Sendable, Equatable, CustomStringConvertible {
        public var path: String
        public var message: String

        public init(_ path: String, _ message: String) {
            self.path = path
            self.message = message
        }

        public var description: String { path.isEmpty ? message : "\(path): \(message)" }
    }
}

// MARK: - Reading

extension BelfryProject {
    static let topKeys: Set<String> = ["formatVersion", "id", "name", "color", "icon", "folder", "tabs", "extensions"]
    static let tabKeys: Set<String> = ["id", "title", "folder", "command"]
    static let iconKeys: Set<String> = ["symbol", "fallback"]

    /// Reads a Project, checking its shape and types (not its values: see `problems()`).
    public init(json: String) throws(Problem) {
        if let problem = DocumentsService.jsonProblem(json) { throw Problem("", "the Project \(problem)") }
        let bytes = Array(json.utf8)
        let root = try JSONSpan.members(bytes, JSONSpan.trimmed(bytes, 0..<bytes.count), path: "")
        guard let version = root["formatVersion"] else { throw Problem("formatVersion", "is required") }
        guard let number = Int(version) else { throw Problem("formatVersion", "must be a whole number") }
        guard number == Self.formatVersion else {
            throw Problem("formatVersion", "version \(number) isn't supported; this reader takes \(Self.formatVersion)")
        }
        id = try Self.string(root, "id", path: "")
        name = try Self.string(root, "name", path: "")
        color = try Self.optionalString(root, "color", path: "")
        folder = try Self.string(root, "folder", path: "")
        if let raw = root["icon"], raw != "null" {
            let members = try JSONSpan.members(raw, path: "icon")
            var icon = Icon(symbol: try Self.string(members, "symbol", path: "icon"),
                            fallback: try Self.optionalString(members, "fallback", path: "icon"))
            icon.unknown = members.unknown(except: Self.iconKeys)
            self.icon = icon
        }
        guard let rawTabs = root["tabs"] else { throw Problem("tabs", "is required") }
        tabs = try JSONSpan.elements(rawTabs, path: "tabs").enumerated().map { index, raw throws(Problem) in
            let path = "tabs[\(index)]"
            let members = try JSONSpan.members(raw, path: path)
            var tab = Tab(id: try Self.string(members, "id", path: path), title: try Self.optionalString(members, "title", path: path),
                          folder: try Self.optionalString(members, "folder", path: path),
                          command: try Self.optionalString(members, "command", path: path))
            tab.unknown = members.unknown(except: Self.tabKeys)
            return tab
        }
        extensions = [:]
        if let raw = root["extensions"], raw != "null" {
            for member in try JSONSpan.members(raw, path: "extensions").list { extensions[member.key] = member.json }
        }
        unknown = root.unknown(except: Self.topKeys)
    }

    static func string(_ members: JSONSpan.Object, _ key: String, path: String) throws(Problem) -> String {
        guard let value = try optionalString(members, key, path: path) else { throw Problem(join(path, key), "is required") }
        return value
    }

    static func optionalString(_ members: JSONSpan.Object, _ key: String, path: String) throws(Problem) -> String? {
        guard let raw = members[key], raw != "null" else { return nil }
        guard raw.hasPrefix("\""), let value = try? JSONDecoder().decode(String.self, from: Data(raw.utf8)) else {
            throw Problem(join(path, key), "must be a string")
        }
        return value
    }

    static func join(_ path: String, _ key: String) -> String { path.isEmpty ? key : "\(path).\(key)" }
}

// MARK: - Writing

extension BelfryProject {
    /// The Project as compact JSON: the known members in a fixed order, then the unknown ones as
    /// read, then `extensions` by name. Check `problems()` first; an `extensions` value that isn't
    /// JSON is written as it is.
    public var json: String {
        var object = JSONSpan.Writer()
        object.raw("formatVersion", String(Self.formatVersion))
        object.string("id", id)
        object.string("name", name)
        if let color { object.string("color", color) }
        if let icon {
            var inner = JSONSpan.Writer()
            inner.string("symbol", icon.symbol)
            if let fallback = icon.fallback { inner.string("fallback", fallback) }
            inner.unknown(icon.unknown)
            object.raw("icon", inner.text)
        }
        object.string("folder", folder)
        let tabs = tabs.map { tab in
            var inner = JSONSpan.Writer()
            inner.string("id", tab.id)
            if let title = tab.title { inner.string("title", title) }
            if let folder = tab.folder { inner.string("folder", folder) }
            if let command = tab.command { inner.string("command", command) }
            inner.unknown(tab.unknown)
            return inner.text
        }
        object.raw("tabs", "[" + tabs.joined(separator: ",") + "]")
        object.unknown(unknown)
        if !extensions.isEmpty {
            var inner = JSONSpan.Writer()
            for key in extensions.keys.sorted() { inner.raw(key, extensions[key] ?? "null") }
            object.raw("extensions", inner.text)
        }
        return object.text
    }
}

// MARK: - Checking

extension BelfryProject {
    /// Every rule the values break, each with its path, in document order. Empty when the
    /// Project may be written. Never quotes a value.
    public func problems() -> [Problem] {
        var problems: [Problem] = []
        func check(_ path: String, _ message: String?) {
            if let message { problems.append(Problem(path, message)) }
        }
        check("id", Self.uuidProblem(id))
        check("name", Self.textProblem(name, maxCharacters: Self.maxNameCharacters))
        if let color { check("color", Self.colorProblem(color)) }
        if let icon {
            check("icon.symbol", Self.symbolProblem(icon.symbol))
            if let fallback = icon.fallback {
                check("icon.fallback", Self.textProblem(fallback, maxCharacters: Self.maxFallbackCharacters)
                    ?? (fallback.utf8.count > Self.maxFallbackBytes ? "must be at most \(Self.maxFallbackBytes) bytes" : nil))
            }
        }
        check("folder", Self.folderProblem(folder))
        if tabs.count > Self.maxTabs { check("tabs", "has \(tabs.count) Tabs; a Project has at most \(Self.maxTabs)") }
        var seen: [UUID: Int] = [:]
        for (index, tab) in tabs.enumerated() {
            let path = "tabs[\(index)]"
            if let problem = Self.uuidProblem(tab.id) {
                check("\(path).id", problem)
            } else if let uuid = UUID(uuidString: tab.id) {
                if let first = seen[uuid] { check("\(path).id", "is the same as tabs[\(first)].id; Tab ids are unique") }
                seen[uuid] = seen[uuid] ?? index
            }
            if let title = tab.title { check("\(path).title", Self.textProblem(title, maxCharacters: Self.maxNameCharacters)) }
            if let folder = tab.folder { check("\(path).folder", Self.tabFolderProblem(folder)) }
            if let command = tab.command { check("\(path).command", Self.commandProblem(command)) }
        }
        for key in extensions.keys.sorted() {
            if let problem = Self.extensionNameProblem(key) {
                check("extensions", problem)
                continue
            }
            let path = "extensions.\(key)"
            let value = extensions[key] ?? ""
            if value.utf8.count > Self.maxExtensionBytes {
                check(path, "is \(value.utf8.count) bytes; an extension is at most \(Self.maxExtensionBytes)")
            } else if let problem = DocumentsService.jsonProblem(value) {
                check(path, problem)
            }
        }
        return problems
    }

    /// Reads and checks `json`: the first problem with its shape, or every problem with its values.
    public static func problems(in json: String) -> [Problem] {
        do {
            return try BelfryProject(json: json).problems()
        } catch {
            return [error]
        }
    }

    /// The `DocumentCheck` for `belfry.projects`: the body must be a valid Project whose `id` is
    /// the document's, and a summary, when given, must hold what `summary` derives.
    public static func check(_ params: DocumentPutParams) -> String? {
        let project: BelfryProject
        do {
            project = try BelfryProject(json: params.body)
        } catch {
            return "not a valid Project: \(error)"
        }
        if let problem = project.problems().first { return "not a valid Project: \(problem)" }
        guard project.id.lowercased() == params.id.lowercased() else { return "not a valid Project: id: must be the document's id" }
        if let summary = params.summary, !project.matches(summary: summary) {
            return "summary: doesn't match the Project; send the summary derived from it (docs/project-format.md)"
        }
        return nil
    }

    static let bidiControls: Set<UInt32> = [0x061C, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E,
                                            0x2066, 0x2067, 0x2068, 0x2069]

    static func uuidProblem(_ id: String) -> String? {
        id.utf8.count == 36 && UUID(uuidString: id) != nil ? nil : "must be a UUID"
    }

    /// A name, title or fallback: 1 to `maxCharacters`, not only spaces, no control or bidi characters.
    static func textProblem(_ text: String, maxCharacters: Int) -> String? {
        if text.trimmingCharacters(in: .whitespaces).isEmpty { return "must not be empty" }
        if text.count > maxCharacters { return "must be at most \(maxCharacters) characters" }
        let banned = text.unicodeScalars.contains { scalar in
            scalar.properties.generalCategory == .control || scalar.properties.generalCategory == .lineSeparator
                || scalar.properties.generalCategory == .paragraphSeparator || bidiControls.contains(scalar.value)
        }
        return banned ? "must not hold control or bidirectional characters" : nil
    }

    static func colorProblem(_ color: String) -> String? {
        let digits = color.utf8.dropFirst()
        let hex = digits.allSatisfy { ("0"..."9").contains(UnicodeScalar($0)) || ("a"..."f").contains(UnicodeScalar($0))
            || ("A"..."F").contains(UnicodeScalar($0)) }
        return color.hasPrefix("#") && digits.count == 6 && hex ? nil : "must be #RRGGBB"
    }

    static func symbolProblem(_ symbol: String) -> String? {
        let allowed = symbol.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "." || $0 == "_" || $0 == "-"
        }
        return (1...maxSymbolBytes).contains(symbol.utf8.count) && allowed
            ? nil : "must be 1 to \(maxSymbolBytes) of a-z, 0-9, '.', '_' and '-'"
    }

    static func folderProblem(_ folder: String) -> String? {
        if folder.isEmpty { return "must not be empty" }
        if folder.utf8.count > maxFolderBytes { return "must be at most \(maxFolderBytes) bytes" }
        if folder.utf8.contains(0) { return "must not hold NUL" }
        guard folder.hasPrefix("/") || folder == "~" || folder.hasPrefix("~/") else { return "must be absolute or start with ~/" }
        return nil
    }

    static func tabFolderProblem(_ folder: String) -> String? {
        if folder.isEmpty { return "must not be empty; leave it out for the Project's folder" }
        if folder.utf8.count > maxFolderBytes { return "must be at most \(maxFolderBytes) bytes" }
        if folder.utf8.contains(0) { return "must not hold NUL" }
        if folder.hasPrefix("/") || folder.hasPrefix("~") { return "must be relative to the Project's folder" }
        var depth = 0
        for part in folder.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..":
                depth -= 1
                if depth < 0 { return "must stay inside the Project's folder" }
            default: depth += 1
            }
        }
        return nil
    }

    static func commandProblem(_ command: String) -> String? {
        if command.isEmpty { return "must not be empty; leave it out for no command" }
        if command.utf8.count > maxCommandBytes { return "must be at most \(maxCommandBytes) bytes" }
        return command.utf8.contains(0) ? "must not hold NUL" : nil
    }

    /// A key short and plain enough to name in a problem's path.
    static func isShowable(_ key: String) -> Bool {
        (1...64).contains(key.utf8.count) && key.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "." || $0 == "_" || $0 == "-"
        }
    }

    static func extensionNameProblem(_ name: String) -> String? {
        let allowed = name.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "." || $0 == "-" }
        return (1...maxExtensionNameBytes).contains(name.utf8.count) && allowed
            ? nil : "holds a client name that isn't 1 to \(maxExtensionNameBytes) of a-z, 0-9, '.' and '-'"
    }
}

// MARK: - Summary

extension BelfryProject {
    /// What `list` shows: `{"name", "color"?, "icon"?: {"symbol", "fallback"?}, "folder", "tabs"}`, with
    /// `tabs` the number of Tabs. Always at most `DocumentLimits.standard.summaryBytes`: when it
    /// would be longer the name is cut (keeping its start, ending in "…"), then the folder (keeping
    /// its end, starting with "…").
    public var summary: String {
        let limit = DocumentLimits.standard.summaryBytes
        let full = summaryText(name: name, folder: folder)
        if full.utf8.count <= limit { return full }
        var budget = limit - summaryText(name: "", folder: "").utf8.count
        let folderCost = JSONSpan.escaped(folder).utf8.count - 2
        let nameBudget = min(JSONSpan.escaped(name).utf8.count - 2, max(budget - folderCost, 96))
        let shortName = Self.cut(name, toBytes: nameBudget, keepingEnd: false)
        budget -= JSONSpan.escaped(shortName).utf8.count - 2
        return summaryText(name: shortName, folder: Self.cut(folder, toBytes: budget, keepingEnd: true))
    }

    func summaryText(name: String, folder: String) -> String {
        var object = JSONSpan.Writer()
        object.string("name", name)
        if let color { object.string("color", color) }
        if let icon {
            var inner = JSONSpan.Writer()
            inner.string("symbol", icon.symbol)
            if let fallback = icon.fallback { inner.string("fallback", fallback) }
            object.raw("icon", inner.text)
        }
        object.string("folder", folder)
        object.raw("tabs", String(tabs.count))
        return object.text
    }

    /// `text` whole if its escaped form fits `bytes`, else as many whole characters as fit with "…".
    static func cut(_ text: String, toBytes bytes: Int, keepingEnd: Bool) -> String {
        if JSONSpan.escaped(text).utf8.count - 2 <= bytes { return text }
        var kept: [Character] = []
        var used = 3
        for character in keepingEnd ? Array(text.reversed()) : Array(text) {
            let cost = JSONSpan.escaped(String(character)).utf8.count - 2
            if used + cost > bytes { break }
            used += cost
            kept.append(character)
        }
        return keepingEnd ? "…" + String(kept.reversed()) : String(kept) + "…"
    }

    /// Whether `summary` holds what `summary` derives (member order and spacing aside; members
    /// it doesn't know are ignored, so a later version may add some).
    public func matches(summary: String) -> Bool {
        struct Shape: Decodable, Equatable {
            struct IconShape: Decodable, Equatable {
                var symbol: String
                var fallback: String?
            }
            var name: String
            var color: String?
            var icon: IconShape?
            var folder: String
            var tabs: Int
        }
        guard !JSONNesting.exceeds(Array(summary.utf8), depth: 3),
              let given = try? JSONDecoder().decode(Shape.self, from: Data(summary.utf8)),
              let derived = try? JSONDecoder().decode(Shape.self, from: Data(self.summary.utf8)) else { return false }
        return given == derived
    }
}

// MARK: - JSON text

/// Finds the members of a JSON object and the elements of an array in its text, without decoding
/// them, so unknown values can be kept exactly. Only for text `DocumentsService.jsonProblem` took.
enum JSONSpan {
    struct Object {
        var list: [BelfryProject.Member]

        subscript(key: String) -> String? { list.first { $0.key == key }?.json }

        func unknown(except known: Set<String>) -> [BelfryProject.Member] { list.filter { !known.contains($0.key) } }
    }

    static func members(_ json: String, path: String) throws(BelfryProject.Problem) -> Object {
        let bytes = Array(json.utf8)
        return try members(bytes, 0..<bytes.count, path: path)
    }

    static func members(_ bytes: [UInt8], _ range: Range<Int>, path: String) throws(BelfryProject.Problem) -> Object {
        guard range.first.map({ bytes[$0] }) == UInt8(ascii: "{") else {
            throw BelfryProject.Problem(path, path.isEmpty ? "the Project must be a JSON object" : "must be an object")
        }
        var list: [BelfryProject.Member] = []
        var index = skipSpace(bytes, range.lowerBound + 1)
        while index < range.upperBound, bytes[index] != UInt8(ascii: "}") {
            let keyEnd = valueEnd(bytes, index)
            let key = (try? JSONDecoder().decode(String.self, from: Data(bytes[index..<keyEnd]))) ?? ""
            index = skipSpace(bytes, skipSpace(bytes, keyEnd) + 1)
            let end = valueEnd(bytes, index)
            if list.contains(where: { $0.key == key }) {
                throw BelfryProject.Problem(BelfryProject.isShowable(key) ? BelfryProject.join(path, key) : path,
                                            BelfryProject.isShowable(key) ? "appears more than once" : "holds a member more than once")
            }
            list.append(BelfryProject.Member(key: key, json: String(decoding: bytes[index..<end], as: UTF8.self)))
            index = skipSpace(bytes, end)
            if index < range.upperBound, bytes[index] == UInt8(ascii: ",") { index = skipSpace(bytes, index + 1) }
        }
        return Object(list: list)
    }

    static func elements(_ json: String, path: String) throws(BelfryProject.Problem) -> [String] {
        let bytes = Array(json.utf8)
        guard bytes.first == UInt8(ascii: "[") else { throw BelfryProject.Problem(path, "must be an array") }
        var list: [String] = []
        var index = skipSpace(bytes, 1)
        while index < bytes.count, bytes[index] != UInt8(ascii: "]") {
            let end = valueEnd(bytes, index)
            list.append(String(decoding: bytes[index..<end], as: UTF8.self))
            index = skipSpace(bytes, end)
            if index < bytes.count, bytes[index] == UInt8(ascii: ",") { index = skipSpace(bytes, index + 1) }
        }
        return list
    }

    static func trimmed(_ bytes: [UInt8], _ range: Range<Int>) -> Range<Int> {
        var lower = range.lowerBound, upper = range.upperBound
        while lower < upper, isSpace(bytes[lower]) { lower += 1 }
        while upper > lower, isSpace(bytes[upper - 1]) { upper -= 1 }
        return lower..<upper
    }

    static func isSpace(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") || byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r")
    }

    static func skipSpace(_ bytes: [UInt8], _ start: Int) -> Int {
        var index = start
        while index < bytes.count, isSpace(bytes[index]) { index += 1 }
        return index
    }

    /// Where the value starting at `start` ends.
    static func valueEnd(_ bytes: [UInt8], _ start: Int) -> Int {
        guard start < bytes.count else { return start }
        var index = start
        var depth = 0
        var inString = false
        var escaped = false
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                    if depth == 0 { return index }
                }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""): inString = true
            case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                if depth == 0 { return index - 1 }
                depth -= 1
                if depth == 0 { return index }
            case UInt8(ascii: ","):
                if depth == 0 { return index - 1 }
            default:
                if depth == 0, isSpace(byte) { return index - 1 }
            }
        }
        return index
    }

    /// `text` as a JSON string, quotes included.
    static func escaped(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where scalar.value < 0x20:
                let hex = String(scalar.value, radix: 16)
                out += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    struct Writer {
        private var parts: [String] = []

        mutating func raw(_ key: String, _ json: String) { parts.append(JSONSpan.escaped(key) + ":" + json) }

        mutating func string(_ key: String, _ value: String) { raw(key, JSONSpan.escaped(value)) }

        mutating func unknown(_ members: [BelfryProject.Member]) {
            for member in members { raw(member.key, member.json) }
        }

        var text: String { "{" + parts.joined(separator: ",") + "}" }
    }
}
