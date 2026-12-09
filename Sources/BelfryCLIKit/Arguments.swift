// Arguments.swift

import Foundation

/// One flag of a verb. `value` names the flag's argument; nil for a switch.
public struct FlagSpec: Sendable, Equatable, Encodable {
    public var name: String
    public var value: String?
    public var repeats: Bool
    public var help: String

    public init(_ name: String, value: String? = nil, repeats: Bool = false, _ help: String) {
        self.name = name
        self.value = value
        self.repeats = repeats
        self.help = help
    }

    public var usage: String {
        value.map { "--\(name) <\($0)>" } ?? "--\(name)"
    }
}

/// A verb's arguments after parsing: positionals in order, flag values, and everything after `--`.
public struct ParsedArguments: Sendable, Equatable {
    public var positionals: [String] = []
    public var values: [String: [String]] = [:]
    public var switches: Set<String> = []
    /// After `--`: a command's argv, or text that starts with `-`.
    public var rest: [String] = []
    public var sawSeparator = false

    public func value(_ name: String) -> String? { values[name]?.last }
    public func all(_ name: String) -> [String] { values[name] ?? [] }
    public func has(_ name: String) -> Bool { switches.contains(name) || values[name] != nil }
}

public struct UsageError: Error, Sendable, Equatable {
    public var message: String
    public init(_ message: String) { self.message = message }
}

public enum ArgumentParser {
    /// Parses `arguments` against `flags`. `--name value` and `--name=value` both work; `-h` is
    /// `--help`. An unknown flag is a usage error, so a mistyped one never becomes text.
    public static func parse(_ arguments: [String], flags: [FlagSpec]) throws(UsageError) -> ParsedArguments {
        let specs = Dictionary(flags.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        var parsed = ParsedArguments()
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            index += 1
            if argument == "--" {
                parsed.sawSeparator = true
                parsed.rest = Array(arguments[index...])
                break
            }
            if argument == "-h" {
                parsed.switches.insert("help")
                continue
            }
            guard argument.hasPrefix("--"), argument.count > 2 else {
                if argument.hasPrefix("-"), argument.count > 1, Double(argument) == nil {
                    throw UsageError("unknown flag \(argument)")
                }
                parsed.positionals.append(argument)
                continue
            }
            var name = String(argument.dropFirst(2))
            var inline: String?
            if let equals = name.firstIndex(of: "=") {
                inline = String(name[name.index(after: equals)...])
                name = String(name[..<equals])
            }
            guard let spec = specs[name] else { throw UsageError("unknown flag --\(name)") }
            guard spec.value != nil else {
                if inline != nil { throw UsageError("--\(name) takes no value") }
                parsed.switches.insert(name)
                continue
            }
            let value: String
            if let inline {
                value = inline
            } else {
                guard index < arguments.count else { throw UsageError("--\(name) needs <\(spec.value!)>") }
                value = arguments[index]
                index += 1
            }
            if !spec.repeats, parsed.values[name] != nil { throw UsageError("--\(name) given twice") }
            parsed.values[name, default: []].append(value)
        }
        return parsed
    }
}
