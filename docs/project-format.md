# Project format (issue 0184)

A saved Project, as kept in the `belfry.projects` collection of the document store
(docs/batty-integration.md, "Documents"). Belfry owns the format so that every writer (Batty,
`belfry project` on a host, a later client) writes the same thing and none can break another.
JSON Schema: [`project-format.schema.json`](project-format.schema.json). Swift:
`BelfryProject` in BelfryProtocol.

The core holds what any client needs to open the Project's terminals: its name and look, its
folder on the host, and its Tabs in order, each with a folder and a startup command. Everything a
single client needs beyond that (Pane splits, backgrounds, themes) goes under `extensions`.

```json
{
  "formatVersion": 1,
  "id": "6F1C1D2A-6E43-4C49-9C1B-8F6A3C2E4B10",
  "name": "Belfry",
  "color": "#3478F6",
  "icon": {"symbol": "bell.fill", "fallback": "B"},
  "folder": "~/Developer/Belfry",
  "tabs": [
    {"id": "0B9E3E52-3B9A-4E3B-9C47-0C7B1B6F2A11", "title": "Shell"},
    {"id": "4F0B7E8C-2D7A-4E0D-8A39-5E6D9B1C3F22", "title": "Tests", "folder": "Tests",
     "command": "swift test"}
  ],
  "extensions": {
    "batty": {"layout": {"split": "horizontal", "tabs": ["0B9E3E52-3B9A-4E3B-9C47-0C7B1B6F2A11",
                                                         "4F0B7E8C-2D7A-4E0D-8A39-5E6D9B1C3F22"]}}
  }
}
```

## Fields

| Field | Required | Value |
|---|---|---|
| `formatVersion` | yes | `1` |
| `id` | yes | A UUID (`8-4-4-4-12` hex, either case). The document's id in `belfry.projects` must be the same, ignoring letter case (one Project id has one document; issue 0232). |
| `name` | yes | 1 to 128 characters (grapheme clusters), not only spaces. |
| `color` | no | `#RRGGBB`, either case. |
| `icon` | no | `{"symbol", "fallback"?}`. `symbol` is an SF Symbol name, 1 to 64 of `a-z 0-9 . _ -`. `fallback` is 1 to 4 characters, at most 32 bytes, shown by clients without SF Symbols (an emoji or initials). |
| `folder` | yes | The Project's folder **on the host**: absolute, `~` or `~/...`; at most 4096 bytes. |
| `tabs` | yes | The Project's terminals in order, at most 64; may be empty. |
| `tabs[].id` | yes | A UUID, made with the Tab and never changed, unique in the Project (compared as UUIDs). It is the Tab's slot in a running Project (issue 0186). |
| `tabs[].title` | no | As `name`. Absent: the client picks one. |
| `tabs[].folder` | no | Relative to `folder`, at most 4096 bytes; `.` and `a/../b` are fine, a `..` that leaves the Project's folder isn't. Absent: the Project's folder. |
| `tabs[].command` | no | 1 to 4096 bytes. **Typed into the Tab's login shell once it starts, never run in its place**, so the Tab outlives its program. May hold several lines. |
| `extensions` | no | By client name (1 to 64 of `a-z 0-9 . -`, such as `batty`): any JSON value, at most 32 KiB each, that Belfry never reads. |

A `null` optional member is read as absent and isn't written back.

## Validation

`BelfryProject.problems()` (and `BelfryProject.problems(in:)` for text) is used by the server and
the CLI alike. Each problem names the member's path (`tabs[2].folder`, `icon.symbol`,
`extensions.batty`) and what is wrong, and **never quotes the value**. Besides the table:

- names, titles and the fallback hold no control characters (`Cc`), line or paragraph separators,
  or bidirectional formatting characters (U+061C, U+200E, U+200F, U+202A-U+202E, U+2066-U+2069);
- no folder or command holds NUL; commands may hold newlines and tabs;
- a member that appears twice in one object is refused;
- the document as a whole nests at most 32 levels, as for every document.

**On the server**, a put to `belfry.projects` is refused `badParams` (local tier: 400
`invalid_request`) with the first problem, as `not a valid Project: <path>: <what>`, when the
body isn't a valid Project, when its `id` isn't the document's id (ignoring letter case), or when a supplied `summary`
doesn't match the one derived (below). This runs after the store's JSON and size checks. Other
collections are unchecked.

## Unknown members

A writer keeps what it doesn't know. `BelfryProject` reads a Project into its known fields and
keeps every other member, at the top level, in `icon` and in each Tab, as the exact JSON text it
read (numbers, escapes and all); `extensions` values are kept as text too. Writing puts the known
members first in a fixed order, then the unknown ones in the order read, then `extensions` by
client name. So Batty can add a top-level member, a Linux CLI can rename a Tab, and Batty's member
survives. Clients not written in Swift must do the same: change what you know, copy the rest.

## Extensions

Each client keeps its own settings under its name. Belfry checks only the name and the size.
Batty is expected to keep there what only Batty uses: its Pane layout (splits, presets, which Tabs are in which
Pane, by Tab id), backgrounds, themes, its palette color, notification mute and Sidebar state. A
client must keep other clients' extensions as they are, and should refer to Tabs by `id`, not by
position, since another client may add, remove or reorder them; a Tab id an extension names that is
no longer in `tabs` is to be ignored.

## Versions

`formatVersion` is 1. Adding members, optional or with a meaning when absent, keeps it at 1:
older readers keep them as unknown members. A change older readers would misread (a member's
meaning, a required member, a rule that refuses what was valid) bumps it, and readers and servers
keep reading 1. A server refuses a `formatVersion` it doesn't know, so a client writing a newer
version to an older server gets `badParams` naming `formatVersion` and must write 1 there.

## Summary

`BelfryProject.summary` is the document's summary (what `list` shows), derived from the core:

```json
{"name":"Belfry","color":"#3478F6","icon":{"symbol":"bell.fill","fallback":"B"},"folder":"~/Developer/Belfry","tabs":2}
```

`tabs` is the number of Tabs; `color` and `icon` are left out when absent. It is always at most
512 bytes for a valid Project: when longer, the name is cut first, keeping its start and ending in
`…`, to no less than 96 bytes when the folder needs room; then the folder, keeping its end and
starting with `…`. Write it with every put. A put whose summary differs is refused; the server
compares the members it knows, not the text, so order and spacing don't matter and a later
version may add members.

**API** (BelfryProtocol): `BelfryProject` (`init(json:)`, `json`, `problems()`,
`problems(in:)`, `check(_:)`, `summary`, `matches(summary:)`, `collection`, `formatVersion` and
the limits), `BelfryProject.Tab`, `BelfryProject.Icon`, `BelfryProject.Member`,
`BelfryProject.Problem`. BelfryServer: `DocumentStore.standardChecks`, which belfry-host passes as
`DocumentStore(checks:)`. Named `BelfryProject`, not `Project`, so that a module importing both
BelfryProtocol and Batty's model doesn't see two `Project` types.
