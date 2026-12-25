// ProjectFormatTests.swift

@testable import BelfryProtocol
@testable import BelfryServer
import Foundation
import Testing

let projectID = "6F1C1D2A-6E43-4C49-9C1B-8F6A3C2E4B10"
let tabOne = "0B9E3E52-3B9A-4E3B-9C47-0C7B1B6F2A11"
let tabTwo = "4F0B7E8C-2D7A-4E0D-8A39-5E6D9B1C3F22"

/// A Project with every core field, as a client writes it.
let fullProject = """
{"formatVersion":1,"id":"\(projectID)","name":"Belfry","color":"#3478F6",
 "icon":{"symbol":"bell.fill","fallback":"B"},"folder":"~/Developer/Belfry",
 "tabs":[{"id":"\(tabOne)","title":"Shell"},
         {"id":"\(tabTwo)","title":"Tests","folder":"Sources/../Tests","command":"swift test"}],
 "extensions":{"batty":{"layout":{"split":"horizontal","tabs":["\(tabOne)","\(tabTwo)"]},"theme":"Dusk"}}}
"""

/// The smallest valid Project.
let minimalProject = #"{"formatVersion":1,"id":"\#(projectID)","name":"x","folder":"/srv/x","tabs":[]}"#

func projectProblems(_ json: String) -> [String] { BelfryProject.problems(in: json).map(\.description) }

/// `fullProject` with one member of the object at `path` replaced (or removed, with nil).
func editedProject(_ edit: (inout BelfryProject) -> Void) throws -> String {
    var project = try BelfryProject(json: fullProject)
    edit(&project)
    return project.json
}

@Suite struct ProjectFormatTests {
    @Test func aProjectRoundTrips() throws {
        let project = try BelfryProject(json: fullProject)
        #expect(project.id == projectID && project.name == "Belfry" && project.color == "#3478F6")
        #expect(project.icon == BelfryProject.Icon(symbol: "bell.fill", fallback: "B"))
        #expect(project.folder == "~/Developer/Belfry")
        #expect(project.tabs == [BelfryProject.Tab(id: tabOne, title: "Shell"),
                                 BelfryProject.Tab(id: tabTwo, title: "Tests", folder: "Sources/../Tests", command: "swift test")])
        #expect(project.extensions.keys.sorted() == ["batty"])
        #expect(project.problems().isEmpty)
        let again = try BelfryProject(json: project.json)
        #expect(again == project)
        #expect(again.json == project.json)

        let made = BelfryProject(id: projectID, name: "x", folder: "/srv/x")
        #expect(made.json == minimalProject)
        #expect(try BelfryProject(json: minimalProject) == made)
    }

    @Test func unknownMembersSurviveAnEditAtEveryLevel() throws {
        let json = """
        {"formatVersion":1,"later":{"nested":[1,2.50,true,null,"\\u00e9"]},"id":"\(projectID)","name":"Belfry",
         "icon":{"symbol":"bell","variant":"fill"},"folder":"/srv/belfry",
         "tabs":[{"id":"\(tabOne)","shell":"zsh","title":"One"},{"id":"\(tabTwo)","env":{"A":"1"}}],
         "extensions":{"batty":{"background":{"opacity":0.15},"unknownToBelfry":[1e3]},"other":"text"},
         "zLast":-0.0}
        """
        var project = try BelfryProject(json: json)
        project.name = "Renamed"
        project.tabs[0].title = "First"
        project.tabs.append(BelfryProject.Tab(id: "8C1A1E7B-9A0C-4A85-B6E3-2D4F5A6B7C33", title: "New"))
        project.icon?.symbol = "bell.badge"
        let written = project.json
        let reread = try BelfryProject(json: written)

        #expect(reread.unknown == [.init(key: "later", json: #"{"nested":[1,2.50,true,null,"\u00e9"]}"#), .init(key: "zLast", json: "-0.0")])
        #expect(reread.icon?.unknown == [.init(key: "variant", json: #""fill""#)])
        #expect(reread.tabs[0].unknown == [.init(key: "shell", json: #""zsh""#)])
        #expect(reread.tabs[1].unknown == [.init(key: "env", json: #"{"A":"1"}"#)])
        #expect(reread.tabs[2].unknown.isEmpty)
        #expect(reread.extensions == ["batty": #"{"background":{"opacity":0.15},"unknownToBelfry":[1e3]}"#, "other": #""text""#])
        #expect(reread.name == "Renamed" && reread.tabs[0].title == "First" && reread.icon?.symbol == "bell.badge")
        // Numbers are kept as written, not re-encoded.
        #expect(written.contains("2.50") && written.contains("1e3") && written.contains("-0.0"))
        #expect(reread.problems().isEmpty)

        // A second client changing only its own extension leaves the rest alone.
        var other = reread
        other.extensions["other"] = #"{"v":2}"#
        let otherJSON = try BelfryProject(json: other.json)
        #expect(otherJSON.extensions["batty"] == reread.extensions["batty"])
        #expect(otherJSON.unknown == reread.unknown && otherJSON.tabs == reread.tabs)
    }

    @Test func shapeProblemsNameTheirPath() {
        #expect(projectProblems("[]") == ["the Project must be a JSON object"])
        #expect(projectProblems("{") == ["the Project isn't JSON"])
        #expect(projectProblems(String(repeating: "[", count: 40) + String(repeating: "]", count: 40)) == ["the Project nests deeper than 32 levels"])
        #expect(projectProblems(#"{"id":"x"}"#) == ["formatVersion: is required"])
        #expect(projectProblems(#"{"formatVersion":"1"}"#) == ["formatVersion: must be a whole number"])
        #expect(projectProblems(#"{"formatVersion":1.5}"#) == ["formatVersion: must be a whole number"])
        #expect(projectProblems(#"{"formatVersion":2}"#) == ["formatVersion: version 2 isn't supported; this reader takes 1"])
        #expect(projectProblems(#"{"formatVersion":1,"name":"x","folder":"/x","tabs":[]}"#) == ["id: is required"])
        #expect(projectProblems(#"{"formatVersion":1,"id":7,"name":"x","folder":"/x","tabs":[]}"#) == ["id: must be a string"])
        #expect(projectProblems(#"{"formatVersion":1,"id":"\#(projectID)","name":"x","folder":"/x"}"#) == ["tabs: is required"])
        #expect(projectProblems(#"{"formatVersion":1,"id":"\#(projectID)","name":"x","folder":"/x","tabs":{}}"#) == ["tabs: must be an array"])
        #expect(projectProblems(#"{"formatVersion":1,"id":"\#(projectID)","name":"x","folder":"/x","tabs":[3]}"#) == ["tabs[0]: must be an object"])
        #expect(projectProblems(#"{"formatVersion":1,"id":"\#(projectID)","name":"x","folder":"/x","tabs":[{"id":"\#(tabOne)","command":["ls"]}]}"#)
            == ["tabs[0].command: must be a string"])
        #expect(projectProblems(#"{"formatVersion":1,"id":"\#(projectID)","name":"x","folder":"/x","tabs":[],"icon":"bell"}"#) == ["icon: must be an object"])
        #expect(projectProblems(#"{"formatVersion":1,"id":"\#(projectID)","name":"x","folder":"/x","tabs":[],"icon":{}}"#) == ["icon.symbol: is required"])
        #expect(projectProblems(#"{"formatVersion":1,"id":"\#(projectID)","name":"x","folder":"/x","tabs":[],"extensions":[]}"#) == ["extensions: must be an object"])
        #expect(projectProblems(#"{"formatVersion":1,"name":"x","name":"y","id":"\#(projectID)","folder":"/x","tabs":[]}"#) == ["name: appears more than once"])
    }

    @Test func everyValueRuleNamesItsPathAndNeverTheValue() throws {
        func problems(_ edit: (inout BelfryProject) -> Void) throws -> [String] { projectProblems(try editedProject(edit)) }
        let secret = "s3cret"
        #expect(try problems { $0.id = secret } == ["id: must be a UUID"])
        #expect(try problems { $0.id = "6F1C1D2A6E434C499C1B8F6A3C2E4B10" } == ["id: must be a UUID"])
        #expect(try problems { $0.name = "" } == ["name: must not be empty"])
        #expect(try problems { $0.name = "   " } == ["name: must not be empty"])
        #expect(try problems { $0.name = String(repeating: "é", count: 129) } == ["name: must be at most 128 characters"])
        #expect(try problems { $0.name = String(repeating: "👩‍👩‍👧", count: 128) }.isEmpty)
        #expect(try problems { $0.name = "a\u{1B}[31m" } == ["name: must not hold control or bidirectional characters"])
        #expect(try problems { $0.name = "abc\u{202E}def" } == ["name: must not hold control or bidirectional characters"])
        #expect(try problems { $0.name = "a\nb" } == ["name: must not hold control or bidirectional characters"])
        #expect(try problems { $0.color = "blue" } == ["color: must be #RRGGBB"])
        #expect(try problems { $0.color = "#12345G" } == ["color: must be #RRGGBB"])
        #expect(try problems { $0.color = "#abcdef" }.isEmpty)
        #expect(try problems { $0.icon?.symbol = "Bell" } == ["icon.symbol: must be 1 to 64 of a-z, 0-9, '.', '_' and '-'"])
        #expect(try problems { $0.icon?.symbol = String(repeating: "a", count: 65) } == ["icon.symbol: must be 1 to 64 of a-z, 0-9, '.', '_' and '-'"])
        #expect(try problems { $0.icon?.fallback = "ABCDE" } == ["icon.fallback: must be at most 4 characters"])
        #expect(try problems { $0.icon?.fallback = "🔔" }.isEmpty)
        #expect(try problems { $0.folder = "" } == ["folder: must not be empty"])
        #expect(try problems { $0.folder = "Developer/x" } == ["folder: must be absolute or start with ~/"])
        #expect(try problems { $0.folder = "~other/x" } == ["folder: must be absolute or start with ~/"])
        #expect(try problems { $0.folder = "/a\u{0}b" } == ["folder: must not hold NUL"])
        #expect(try problems { $0.folder = "/" + String(repeating: "a", count: 4096) } == ["folder: must be at most 4096 bytes"])
        #expect(try problems { $0.folder = "~" }.isEmpty)
        #expect(try problems {
            $0.tabs = (0..<65).map { BelfryProject.Tab(id: UUID().uuidString, title: "t\($0)") }
        } == ["tabs: has 65 Tabs; a Project has at most 64"])
        #expect(try problems { $0.tabs[1].id = "nope" } == ["tabs[1].id: must be a UUID"])
        #expect(try problems { $0.tabs[1].id = tabOne.lowercased() } == ["tabs[1].id: is the same as tabs[0].id; Tab ids are unique"])
        #expect(try problems { $0.tabs[0].title = "" } == ["tabs[0].title: must not be empty"])
        #expect(try problems { $0.tabs[0].title = "\u{2066}x" } == ["tabs[0].title: must not hold control or bidirectional characters"])
        #expect(try problems { $0.tabs[1].folder = "" } == ["tabs[1].folder: must not be empty; leave it out for the Project's folder"])
        #expect(try problems { $0.tabs[1].folder = "/etc" } == ["tabs[1].folder: must be relative to the Project's folder"])
        #expect(try problems { $0.tabs[1].folder = "~/x" } == ["tabs[1].folder: must be relative to the Project's folder"])
        #expect(try problems { $0.tabs[1].folder = "a/../../b" } == ["tabs[1].folder: must stay inside the Project's folder"])
        #expect(try problems { $0.tabs[1].folder = ".." } == ["tabs[1].folder: must stay inside the Project's folder"])
        #expect(try problems { $0.tabs[1].folder = "a/b/../../c/./d" }.isEmpty)
        #expect(try problems { $0.tabs[1].folder = "x\u{0}" } == ["tabs[1].folder: must not hold NUL"])
        #expect(try problems { $0.tabs[1].command = "" } == ["tabs[1].command: must not be empty; leave it out for no command"])
        #expect(try problems { $0.tabs[1].command = "echo \u{0}" } == ["tabs[1].command: must not hold NUL"])
        #expect(try problems { $0.tabs[1].command = String(repeating: "x", count: 4097) } == ["tabs[1].command: must be at most 4096 bytes"])
        #expect(try problems { $0.tabs[1].command = "make\nmake test\t# two lines" }.isEmpty)
        #expect(try problems { $0.extensions["Bad Name"] = "1" }
            == ["extensions: holds a client name that isn't 1 to 64 of a-z, 0-9, '.' and '-'"])
        #expect(try problems { $0.extensions["big"] = "\"" + String(repeating: "x", count: 32 * 1024) + "\"" }
            == ["extensions.big: is 32770 bytes; an extension is at most 32768"])
        #expect(try problems { $0.extensions["big"] = "\"" + String(repeating: "x", count: 32 * 1024 - 2) + "\"" }.isEmpty)

        // Several at once, in document order, none quoting a value.
        let many = try problems {
            $0.id = secret
            $0.name = secret + "\u{7}"
            $0.tabs[0].folder = "/" + secret
            $0.tabs[1].command = secret + "\u{0}"
        }
        #expect(many == ["id: must be a UUID", "name: must not hold control or bidirectional characters",
                         "tabs[0].folder: must be relative to the Project's folder", "tabs[1].command: must not hold NUL"])
        #expect(!many.contains { $0.contains(secret) })
    }

    @Test func theSummaryIsDerivedAndAlwaysFits() throws {
        let project = try BelfryProject(json: fullProject)
        #expect(project.summary == ##"{"name":"Belfry","color":"#3478F6","icon":{"symbol":"bell.fill","fallback":"B"},"folder":"~/Developer/Belfry","tabs":2}"##)
        #expect(project.matches(summary: project.summary))
        #expect(project.matches(summary: ##"{ "tabs": 2, "folder": "~/Developer/Belfry", "name": "Belfry", "later": true, "color": "#3478F6", "icon": {"fallback": "B", "symbol": "bell.fill"} }"##))
        #expect(!project.matches(summary: ##"{"name":"Other","color":"#3478F6","icon":{"symbol":"bell.fill","fallback":"B"},"folder":"~/Developer/Belfry","tabs":2}"##))
        #expect(!project.matches(summary: ##"{"name":"Belfry","color":"#3478F6","icon":{"symbol":"bell.fill","fallback":"B"},"folder":"~/Developer/Belfry","tabs":3}"##))
        #expect(!project.matches(summary: #"{"name":"Belfry","folder":"~/Developer/Belfry","tabs":2}"#))
        #expect(!project.matches(summary: "not json"))
        #expect(BelfryProject(id: projectID, name: "x", folder: "/srv/x").summary == #"{"name":"x","folder":"/srv/x","tabs":0}"#)

        // The longest name, a long folder and the widest icon: cut to fit, name first, then folder.
        var long = project
        long.name = String(repeating: "\"", count: 64) + String(repeating: "名", count: 64)
        long.folder = "/" + String(repeating: "deep/", count: 800) + "end"
        long.icon = BelfryProject.Icon(symbol: String(repeating: "s", count: 64), fallback: "\"\"\"\"")
        #expect(long.problems().isEmpty)
        let summary = long.summary
        #expect(summary.utf8.count <= 512)
        #expect(long.matches(summary: summary))
        let shape = try #require(try JSONSerialization.jsonObject(with: Data(summary.utf8)) as? [String: Any])
        let name = try #require(shape["name"] as? String), folder = try #require(shape["folder"] as? String)
        #expect(name.hasSuffix("…") && long.name.hasPrefix(String(name.dropLast())))
        #expect(folder.hasPrefix("…") && long.folder.hasSuffix(String(folder.dropFirst())) && folder.hasSuffix("deep/end"))
        #expect((shape["tabs"] as? Int) == 2)

        // A long name with a short folder keeps the folder whole.
        var named = project
        named.name = String(repeating: "👩‍👩‍👧", count: 128)
        #expect(named.summary.utf8.count <= 512)
        let namedShape = try #require(try JSONSerialization.jsonObject(with: Data(named.summary.utf8)) as? [String: Any])
        #expect(namedShape["folder"] as? String == project.folder)
        #expect((namedShape["name"] as? String)?.hasSuffix("…") == true)
    }
}

@Suite(.timeLimit(.minutes(1))) struct ProjectStoreCheckTests {
    func put(_ store: DocumentStore, id: String = projectID, _ body: String, summary: String? = nil) async -> DocumentStoreError? {
        await storeError { _ = try await store.put(documentPut(id, body, summary: summary, ifAbsent: true), by: documentLaptop) }
    }

    @Test func belfryProjectsTakesOnlyValidProjects() async throws {
        let store = try DocumentStore(folder: nil, checks: DocumentStore.standardChecks)
        let project = try BelfryProject(json: fullProject)
        #expect(try await store.put(documentPut(projectID, fullProject, summary: project.summary, ifAbsent: true), by: documentLaptop).revision == 1)
        #expect(try await store.get(projects, projectID).body == fullProject)
        // No summary is fine; a whitespace or order difference is too.
        let other = "8C1A1E7B-9A0C-4A85-B6E3-2D4F5A6B7C33"
        let minimal = minimalProject.replacingOccurrences(of: projectID, with: other)
        #expect(try await store.put(documentPut(other, minimal, ifAbsent: true), by: documentLaptop).revision == 2)

        let badFolder = try editedProject { $0.tabs[1].folder = "../../etc" }
        #expect(await put(store, id: UUID().uuidString, badFolder)
            == .invalid("not a valid Project: tabs[1].folder: must stay inside the Project's folder"))
        #expect(await put(store, id: UUID().uuidString, #"{"name":"x"}"#) == .invalid("not a valid Project: formatVersion: is required"))
        #expect(await put(store, id: UUID().uuidString, "1") == .invalid("not a valid Project: the Project must be a JSON object"))
        #expect(await put(store, id: "elsewhere", minimal.replacingOccurrences(of: other, with: UUID().uuidString))
            == .invalid("not a valid Project: id: must be the document's id"))
        let third = UUID().uuidString
        let thirdJSON = minimalProject.replacingOccurrences(of: projectID, with: third)
        #expect(await put(store, id: third, thirdJSON, summary: #"{"name":"y","folder":"/srv/x","tabs":0}"#)
            == .invalid("summary: doesn't match the Project; send the summary derived from it (docs/project-format.md)"))
        #expect(await put(store, id: third, thirdJSON, summary: #"{"tabs":0,"folder":"/srv/x","name":"x"}"#) == nil)
        #expect(try await store.list(projects).collectionRevision == 3)

        // Other collections are unchecked.
        #expect(try await store.put(documentPut("n1", "1", ifAbsent: true, collection: "com.example.notes"), by: documentLaptop).revision == 1)
    }

    @Test func aRefusalNeverQuotesTheDocument() async throws {
        let store = try DocumentStore(folder: nil, checks: DocumentStore.standardChecks)
        let body = try editedProject {
            $0.name = "s3cret\u{1B}"
            $0.tabs[1].command = "s3cret\u{0}"
        }
        let error = try #require(await put(store, body))
        #expect(error == .invalid("not a valid Project: name: must not hold control or bidirectional characters"))
        #expect(!error.message.contains("s3cret"))
    }
}

private let projectSchemaDocs = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("docs")

/// Reads the schema from the checkout, so it is skipped where there is none (a cross-compiled
/// runner on a Linux host).
@Suite(.enabled(if: FileManager.default.fileExists(atPath: projectSchemaDocs.path)))
struct ProjectSchemaTests {
    static let docs = projectSchemaDocs

    func schema() throws -> [String: Any] {
        let data = try Data(contentsOf: Self.docs.appendingPathComponent("project-format.schema.json"))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func theSchemaHasEveryCoreField() throws {
        let schema = try schema()
        let properties = try #require(schema["properties"] as? [String: Any])
        #expect(Set(properties.keys) == ["formatVersion", "id", "name", "color", "icon", "folder", "tabs", "extensions"])
        #expect(Set(try #require(schema["required"] as? [String])) == ["formatVersion", "id", "name", "folder", "tabs"])
        let tabs = try #require(properties["tabs"] as? [String: Any])
        #expect(tabs["maxItems"] as? Int == BelfryProject.maxTabs)
        let tab = try #require(tabs["items"] as? [String: Any])
        #expect(Set(try #require(tab["properties"] as? [String: Any]).keys) == ["id", "title", "folder", "command"])
        #expect(tab["required"] as? [String] == ["id"])
        let icon = try #require(properties["icon"] as? [String: Any])
        #expect(Set(try #require(icon["properties"] as? [String: Any]).keys) == ["symbol", "fallback"])
        // Unknown members are allowed everywhere: the format is additive.
        #expect(schema["additionalProperties"] as? Bool != false && tab["additionalProperties"] as? Bool != false
            && icon["additionalProperties"] as? Bool != false)
    }

    @Test func theSchemaAcceptsTheValidProjects() throws {
        let schema = try schema()
        for fixture in [fullProject, minimalProject] {
            let value = try JSONSerialization.jsonObject(with: Data(fixture.utf8))
            #expect(SchemaSubset.problems(value, schema, path: "").isEmpty, "\(SchemaSubset.problems(value, schema, path: ""))")
        }
        let bad = try JSONSerialization.jsonObject(with: Data(try editedProject { $0.color = "blue"; $0.tabs[0].id = "x" }.utf8))
        #expect(SchemaSubset.problems(bad, schema, path: "") == ["color", "tabs[0].id"])
    }
}

/// The few JSON Schema keywords the Project schema uses: type, const, required, properties,
/// items, maxItems, pattern, minLength and maxLength.
enum SchemaSubset {
    static func problems(_ value: Any, _ schema: [String: Any], path: String) -> [String] {
        var found: [String] = []
        if let type = schema["type"] as? String, !matches(value, type: type) { return [path] }
        if let constant = schema["const"] as? Int, (value as? Int) != constant { return [path] }
        if let string = value as? String {
            if let pattern = schema["pattern"] as? String,
               string.range(of: pattern, options: .regularExpression) == nil { return [path] }
            if let minimum = schema["minLength"] as? Int, string.unicodeScalars.count < minimum { return [path] }
            if let maximum = schema["maxLength"] as? Int, string.unicodeScalars.count > maximum { return [path] }
        }
        if let object = value as? [String: Any] {
            for key in schema["required"] as? [String] ?? [] where object[key] == nil { found.append(join(path, key)) }
            for (key, child) in (schema["properties"] as? [String: Any] ?? [:]).sorted(by: { $0.key < $1.key }) {
                if let member = object[key], let child = child as? [String: Any] {
                    found += problems(member, child, path: join(path, key))
                }
            }
        }
        if let array = value as? [Any] {
            if let maximum = schema["maxItems"] as? Int, array.count > maximum { found.append(path) }
            if let items = schema["items"] as? [String: Any] {
                for (index, element) in array.enumerated() { found += problems(element, items, path: "\(path)[\(index)]") }
            }
        }
        return found
    }

    static func join(_ path: String, _ key: String) -> String { path.isEmpty ? key : "\(path).\(key)" }

    static func matches(_ value: Any, type: String) -> Bool {
        switch type {
        case "object": value is [String: Any]
        case "array": value is [Any]
        case "string": value is String
        case "integer": value is Int
        default: true
        }
    }
}
