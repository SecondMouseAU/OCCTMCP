---
title: Core & scripting
parent: Tool Reference
nav_order: 1
---

# Core & scripting

The core family is the entry point for every OCCTMCP session: `execute_script` builds or rebuilds
the 3D scene by running Swift CAD code; the remaining tools read state back out (scene manifest,
last script, exported files, server liveness) or surface the live tool catalog for LLM
auto-discovery.

## Tools

[`execute_script`](#execute_script) · [`get_script`](#get_script) · [`get_scene`](#get_scene) · [`export_model`](#export_model) · [`get_api_reference`](#get_api_reference) · [`ping`](#ping)

---

## `execute_script`

Compile and run an arbitrary Swift CAD script via a cached SPM workspace. The script writes into a
private stage directory, never the scene; when it succeeds, its manifest and BREP files replace the
scene.

**Server:** Swift + Node. The stage directory, the failure checks and the promotion described here
are the Swift server's; the Node server runs `occtkit` against the scene directory as before, and
then cleans the sidecars by the promotion's rule (below). With
`OCCTMCP_OUTPUT_DIR` set, the Node server hands it to the script as `OCCTSWIFT_OUTPUT_DIR`, the
variable `ScriptContext` reads, so the script writes the directory the server reads
(SecondMouseAU/OCCTMCP#344).

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `code` | string | yes | Complete Swift source for main.swift. |
| `description` | string | no | Short description of what this script creates. |

**Returns**: The updated scene manifest (body list, colors, materials) plus any build/compiler
output. On compilation failure, returns the compiler diagnostics under a `Script failed.` prefix.
A script that exits non-zero, calls `ctx.fail(_:)` (its message follows `Reason:`), writes a manifest
that cannot be read, or lists a file it did not write, fails the call and leaves the scene as it was.
A script that never calls `ctx.emit()` succeeds, says it wrote no manifest and changes nothing.

Overlapping calls, from one server or several, each build and run their own script: on the Swift
server a build waits for any other build in the shared workspace, and each call runs a copy of its
own program (SecondMouseAU/OCCTMCP#347). Running scripts do not wait for each other, and one that
never ends holds up no other call. Each clean run still replaces the whole scene, so of two that
overlap, the scene is what the one that finished last built.

**Example**

```json
// tool call arguments
{
  "description": "10 mm steel cube",
  "code": "import OCCTSwift\nimport ScriptHarness\n\nlet ctx = ScriptContext()\nlet C = ScriptContext.Colors.self\n\nguard let box = Shape.box(width: 10, height: 10, depth: 10) else {\n    throw ScriptError.message(\"box failed\")\n}\n\ntry ctx.add(box, id: \"cube\", color: C.steel, name: \"Cube\")\ntry ctx.emit(description: \"10 mm steel cube\")\n"
}
```

```swift
// canonical script template
import OCCTSwift
import ScriptHarness

let ctx = ScriptContext()
let C = ScriptContext.Colors.self

// ... build geometry with the OCCTSwift API (Shape.box, .cylinder, booleans, etc.) ...

try ctx.add(shape, id: "part", color: C.steel, name: "My Part")
try ctx.emit(description: "what this model is")
```

```json
// example result
{
  "bodies": [
    { "id": "cube", "name": "Cube", "color": "steel", "brepFile": "cube.brep" }
  ],
  "description": "10 mm steel cube"
}
```

**Notes**: The script's `ScriptContext` writes to the directory named by `OCCTSWIFT_OUTPUT_DIR`,
which OCCTMCP sets to a new directory under the system temp directory, outside the scene. A clean
run is promoted by replacing the scene with what the script emitted (a script's manifest has always
meant "the scene as this script built it"): the new bodies' files are copied in under names that no
earlier file has, `manifest.json` is swapped under the manifest lock, and the files the previous
manifest listed are then removed, still under that lock, so a failure before the swap leaves the old
scene whole and no other tool can take a freed name before the cleanup. A previous file that a body
of the new manifest reads, through a symlink or a chain of them, stays. A file of the run that no body
lists replaces the file of its name in the same lock hold. Other
files in the scene directory are not touched, but for what the sidecars hold of the bodies there were,
which goes once the swap has been made ([#399](https://github.com/SecondMouseAU/OCCTMCP/issues/399)):
`provenance.json` is deleted, as `clear_scene` deletes it, since a script made every body of the new
scene and no record of how a tool made one holds; and `zones.json` and `annotations.json` lose the zones
and dimensions of a body of the previous scene that the new scene does not have, by the rule of
[`remove_body`](scene-mutation.md#remove_body). The zones and dimensions of a body the new scene has
again (the same id) stay, as they do after an edit in place. That can leave a record that no longer fits:
a zone carries a fingerprint of its mesh, which a sweep checks, but a dimension keeps the value and
anchor points it was measured with, so one on a body a script has rebuilt is as stale as after
`transform_body`, and a script can change a body more than a transform does. It is also the opposite of
`provenance.json`, which goes whole, a body the new scene has again included. Remove such a dimension
with [`remove_scene_annotation`](annotations.md#remove_scene_annotation), or `clear_scene` first.
Primitives stay. Each file is changed under its own lock, a file that is not there is not made, and one
that cannot be read is left as it is and the run warns, under `Warnings:` (`Failed to update
zones.json: ...`, `Failed to update annotations.json: ...`, `Failed to clear provenance.json: ...`). A failed run, and a run that wrote no manifest, change none of them. The zones and dimensions
of a body that another call has added again under its id before the cleanup runs stay too, as after
`remove_body` ([#404](https://github.com/SecondMouseAU/OCCTMCP/issues/404)), and so does the
`provenance.json` record of a body another call has added since the swap under an id the script did
not make: the file then stays, with those records.
A host that supplies its own `ScriptStagePromoter` promotes the run itself and owns its sidecars.

The Node server runs the script in place (`occtkit run` writes the scene directory itself) and has no
promotion, and it keeps the same rule for the sidecars
([#403](https://github.com/SecondMouseAU/OCCTMCP/issues/403)). It marks the manifest before the run
(which file it is, and what it holds) and looks again when the run has ended. A manifest that is not
the one it marked is the run's, since a script writes its manifest whole: `provenance.json` is then
deleted, and the zones and dimensions of each body the marked scene had and the new one lacks go, each
file under its own lock and never with `manifest.lock`, which is not held across the run. A run that
wrote no manifest changes nothing. Two things differ from the Swift server. A run that replaced the
scene and then failed is cleaned up after too, since the scene is already the one it wrote. And the
run holds no lock of the scene, so another call can write the manifest during it. A manifest that is
the one a tool of this server last wrote is that tool's, and nothing is changed for it; one that
another program wrote (a Swift server on the same directory, `occtkit import`) during a run that wrote
none is taken for the run's, and `provenance.json` goes. A file that could not be cleaned is listed under
`Warnings:`, before the manifest, in the Swift server's words. The stage is removed
afterwards. The SPM workspace is
`~/.occtmcp-cache/workspace`, or the directory in `OCCTMCP_SCRIPT_WORKSPACE` when that is set. Cold
start is ~60 s on the first call (full SPM build of OCCTSwift); subsequent calls
are ~1–2 s incremental. On a clean machine the first build takes minutes. The Node server does it first, under a 10 minute limit of its own, and then gives each script run 2 minutes; a failed build is reported as the workspace's and the next call tries again. The Swift server sets no limit. Fallible OCCTSwift factories return optionals: unwrap with `guard let`,
never force-unwrap. Boolean operators on `Shape`: `a - b` subtract, `a + b` union, `a & b`
intersect. The manifest write triggers the OCCTSwiftViewport live 3D reload.

`occtkit run` builds every script in one workspace per user account, so the Node server starts one
run at a time, across all Node servers of the account (SecondMouseAU/OCCTMCP#343). It holds a lock
on `~/.occtswift-scripts/runner-cache/occtmcp-run.lock` for each run, `export_scene`'s included.
Calls to one server take their turns in the order made; between servers there is no order. The wait
is not counted in a call's own time limit, and after 15 minutes behind another server the call fails
with an error naming the lock. The operating system drops the lock when the processes holding it end,
so there is no stale lock to delete. The lock does not cover an `occtkit run` started by anything other
than the Node server.

In the Node server a limit ends everything the call started (SecondMouseAU/OCCTMCP#350): `occtkit`,
`swift build`, `swift run`, the script and what the script started are killed, and the call answers
once they are gone, so the lock is held until then. This goes for the verbs too. A process that cannot
be killed, such as one of another user, is named in the error after 30 seconds, and the lock is kept
until it has gone. If the server itself is killed during a run, a guard process kills the run and holds
the lock until it has.

Some processes may not be found: one whose parent had already ended, such as one a script leaves behind
a shell that has exited, and what an `occtkit` that crashed, or was killed by something else, had
started. Where processes cannot be listed at all, with neither `ps` nor `pgrep`, only `occtkit` and its
own process group are ended, and the server's stderr says so. The guard covers runs only. A verb whose
server alone is killed runs to its end and may leave behind the file it was writing, but it changes
neither the scene nor a body in it: only the server does that (SecondMouseAU/OCCTMCP#355). On Windows
there is no guard: a killed server leaves what its run started.

**Drives**: `occtkit run <tempfile>` (Node); the cached SPM workspace and `ScriptHarness` (Swift).

---

## `get_script`

Return the source of the most recent Swift CAD script executed in this session.

**Server:** Swift + Node

No parameters.

**Returns**: The Swift source string of the last `execute_script` call in this session, or an
error if no script has been run yet.

**Example**

```json
// tool call arguments
{}
```

```json
// example result
{
  "source": "import OCCTSwift\nimport ScriptHarness\n\nlet ctx = ScriptContext()\n..."
}
```

---

## `get_scene`

Read the current scene manifest (bodies, colors, materials).

**Server:** Swift + Node

No parameters.

**Returns**: The contents of `manifest.json`: the list of bodies currently in the scene, each
with its `id`, `name`, `color`, material, and BREP file reference. The text then lists the output
directory's contents, labelled as such, and a second line, `Not named by the manifest`, names the
listed files that no body or graph in the manifest refers to (it is left out when there are none).
The manifest is the scene and the directory listing is not. The default replace removes the files
the previous manifest listed, but a host that promotes a script's output itself can leave an earlier
scene's body files and a `manifest.json.prev` behind (the case in SecondMouseAU/OCCTMCP#299), and a
file the scene never listed stays whatever the promotion: a sidecar such as `annotations.json`, and
the run's own companion files, `output.step` and a graph's `.sqlite`, which the default replace
copies in but the manifest does not name. So the second line is non-empty after most runs. It is by
name only: it cannot tell a leftover from a companion file, so read it as "not named by the
manifest, so not a body of this scene", not as "stale" and not as "safe to delete".

**Units**: the scene has no unit of its own. See [Units](#units).

**Example**

```json
// tool call arguments
{}
```

```json
// example result
{
  "bodies": [
    { "id": "part", "name": "My Part", "color": "steel", "brepFile": "part.brep" }
  ],
  "description": "A simple test part"
}
```

---

## `export_model`

List exported model files (BREP, STEP, STL, OBJ, IGES, glTF, JSON) from the current output
directory.

**Server:** Swift + Node

No parameters.

**Returns**: A list of file paths for every recognised CAD export format found in the output
directory. Does not trigger an export; use `export_scene` (scene-mutation family) to write new
files.

**Example**

```json
// tool call arguments
{}
```

```json
// example result
{
  "files": [
    "/Users/me/Library/Mobile Documents/com~apple~CloudDocs/OCCTSwiftScripts/output/part.brep",
    "/Users/me/Library/Mobile Documents/com~apple~CloudDocs/OCCTSwiftScripts/output/part.step"
  ]
}
```

---

## `get_api_reference`

Returns a catalog of every MCP tool this server exposes (`category=mcp_tools`), or the script API
an `execute_script` author writes against (`category=script`, Swift server), or a pointer to
OCCTSwift docs for the OCCT API categories.

**Server:** Swift + Node (the Node server's categories are the generated OCCTSwift signature lists
and `mcp_tools`; `script` is Swift only, and the Node tool's description says so)

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `category` | string | no | `'mcp_tools'` for the live tool catalog (the default); `'script'` for the `execute_script` script API (`ScriptContext` and what the harness provides); any other value returns a pointer to the OCCTSwift sources / docs. |
| `tool` | string, or string[] | no | Swift only. With `category: 'mcp_tools'` (the default): a tool name, or an array of names, to answer only those tools. An unknown name is an error that names it and lists every valid name. An empty array is an error. Not combined with `family`. |
| `family` | string | no | Swift only. With `category: 'mcp_tools'` (the default): a tool family, one of the `docs/reference/` page names (`annotations`, `construction`, `core`, `drawing-read`, `engineering`, `introspection`, `io`, `mesh-analysis`, `mesh-visualization`, `reconstruction`, `scene-mutation`, `selection`, `topology-graph`), to answer only that family's tools. An unknown family is an error that lists the families. Not combined with `tool`. |

**Returns**: When `category` is `"mcp_tools"`: the full JSON Schema of every registered tool,
suitable for LLM auto-discovery, as compact JSON (`{"count": N, "tools": [...]}`, tools in the
server's catalog order). With `tool` or `family` the same shape holds only the tools asked for, in
catalog order and each once, with `count` the number of them: `tool: "query_topology"` is one
entry of about 4 KB where the whole catalog is about 100 KB. `tool` and `family` apply to
`mcp_tools` only, so either with another category is an error, and a JSON null counts as not
given. A tool an embedding host registered (see Embedding below) is answered by `tool`; it belongs to
no family unless it replaces a built-in, which it then replaces in that built-in's family. When `category` is `"script"`: plain text, a few KB, naming the template,
every `ScriptContext` call with its signature, `ScriptContext.Colors`, `ScriptError`, what the
server does with a run (a clean run replaces the scene; a failing, non-zero or `ctx.fail` run leaves
it as it was) and the OCCTSwift habits a script needs (optionals unwrapped with `guard let`, the
`-`, `+` and `&` boolean operators). It lists ScriptHarness only and does not copy OCCTSwift's own
API, which moves with every kernel release; look that up in the OCCTSwift repository. Otherwise: a
pointer to OCCTSwift source documentation.

**Example**

```json
// tool call arguments (request the live tool catalog)
{ "category": "mcp_tools" }
```

```json
// tool call arguments (Swift: one tool's description and schema, a few KB)
{ "tool": "query_topology" }
```

```json
// tool call arguments (Swift: a family, the tools of docs/reference/selection.md)
{ "family": "selection" }
```

```json
// example result (truncated)
{
  "tools": [
    {
      "name": "execute_script",
      "description": "Compile and run an arbitrary Swift CAD script …",
      "inputSchema": { "type": "object", "properties": { "code": { "type": "string" } } }
    }
  ]
}
```

**Notes**: Call this at session start with `category: "mcp_tools"` to let the LLM discover the
full tool surface without relying on static documentation. The `mcp_tools` answer is large (it is
every tool's description and JSON Schema in one text, about 97 KB for the 83 tools, compact JSON
since SecondMouseAU/OCCTMCP#317 and 130 KB when it was indented), which some clients refuse to show
inline: ask for the tool or family you need with `tool` or `family` (one tool is a few KB at most, and
the largest family, `mesh-analysis`, is about a quarter of the catalog), read the tool descriptions
from the client's own tool list when it has one, and call `get_api_reference` with
`category: "script"` before writing `execute_script` code. The `script` text is written from the
pinned OCCTSwiftScripts `ScriptContext` (`ScriptReference.checkedAgainst`), and a test fails when
the pin moves until it is re-read.

---

## `ping`

Sanity-check tool: returns `"pong"` so callers can verify the OCCTMCP Swift server is alive.

**Server:** Swift only

No parameters.

**Returns**: The string `"pong"`.

**Example**

```json
// tool call arguments
{}
```

```json
// example result
"pong"
```

## Embedding: extra tools

A Swift host that links `OCCTMCPCore` can serve tools of its own beside OCCTMCP's. Registering a
handler on the returned `Server` replaces OCCTMCP's `ListTools` and `CallTool` handlers, so pass the
extra tools to the factory instead:

```swift
let server = await makeOCCTMCPServer(extraTools: [
    ExtraTool(
        tool: Tool(name: "get_scene_hierarchy", description: "...", inputSchema: .object([:])),
        handler: { arguments in
            .init(content: [.text(text: "...", annotations: nil, _meta: nil)], isError: false)
        })
])
```

- Extra tools are listed after the built-ins and are dispatched before them.
- A name that matches a built-in replaces it: the built-in is dropped from `ListTools` and is never
  called, so the name appears exactly once.
- If several extras share a name, the last one in the array wins.
- A handler that throws produces an error result (`isError: true`); the server keeps running.
- `get_api_reference` with `category: "mcp_tools"` lists the live catalog, so it includes the extra
  tools and omits any built-in they replaced. Its `tool` argument answers an extra by name; its
  `family` argument names the built-in families only, so an extra is in none of them unless it
  replaces a built-in, and then it stands in that built-in's family.
- With no extras (the default) the catalog and behaviour are unchanged.

### What an extra tool can hold, add and report

A handler is a closure, so it can carry whatever the tool needs between calls. A pair of tools
that share a ledger, a solve or a recipe the human is editing hold it the same way:

```swift
actor Ledger {
    private var entries: [String] = []
    func append(_ entry: String) { entries.append(entry) }
    var all: [String] { entries }
}

let ledger = Ledger()
let extras = [
    ExtraTool(tool: ledgerAddTool, handler: { args in
        await ledger.append(args["entry"]?.stringValue ?? "")
        return .init(content: [.text(text: "recorded", annotations: nil, _meta: nil)])
    }),
    ExtraTool(tool: ledgerListTool, handler: { _ in
        .init(content: [.text(text: await ledger.all.joined(separator: ","), annotations: nil, _meta: nil)])
    }),
]
```

- The state lives as long as the closure that holds it, so one `Ledger` per server is one session.
  Handlers run concurrently (the SDK handles each request on its own task), so guard shared
  state with an actor or a lock, as above.
- A tool call is not retried and has no identity beyond its arguments: a handler that needs to
  tie one call to another does it through its own state or through the scene.

**Adding a body to the scene.** `SceneBodies.add(shape:)` writes a BREP body into the scene and
returns the id it was given. It is the code `read_brep` and `import_file` use, so a body a handler
adds is staged beside the manifest, moved into place under the manifest lock, pushed onto
`SceneHistory` (so `compare_versions` can diff against it), and reported to the host's
`manifestWriteObserver` under the handler's own tool name.

```swift
let id = try await SceneBodies.add(shape: solid, idPrefix: "profile", color: [0.8, 0.2, 0.2, 1])
// "profile", or "profile_1" if that id was taken. Built-in tools take it as `bodyId`.
```

- Pass `bodyId` to choose the id. A taken id throws `ManifestError.bodyIdTaken` and leaves the
  existing body alone. Without it the first free `idPrefix`, `idPrefix_1`, `idPrefix_2` is used,
  chosen under the manifest lock, so concurrent adds with one prefix each get their own id.
- A body's file is `<id>.brep`. An add whose file name another body already has, compared without
  regard to case because the scene may sit on a case-insensitive volume, throws
  `SceneBodiesError.fileInUse` and overwrites nothing; a generated id skips such names. `read_brep`
  and `import_file` apply the same rule.
- An id names the body's file, so it must not be empty, start with a dot or contain `/`; anything
  else throws `SceneBodiesError.invalidBodyId` before anything is written. `read_brep` and
  `import_file` now apply the same rule.
- `allowInvalid: true` writes a shape that fails validation, as `import_file` does for a mesh shell.
- It does not check that the shape has an extent. `read_brep` does, and a handler that reports a
  bounding box should check `shape.bounds` first.
- The body is always written as BREP. A handler that wants a `step` body writes the file and the
  manifest entry itself, through `ManifestStore.update`.

**Finding a body again.** `SceneBodies.body(withId:)` returns the manifest entry and
`SceneBodies.shape(ofBody:)` returns its shape, read the way a built-in reading tool reads it: the
host's own shape from `bodyShapeProvider` when it supplies one, else the body's file read by its
`format`, parsed afresh on each call. That is right for geometry: measure it, take a volume, tessellate
it. It is not a way to resolve a `selectionId` or a `GraphUID`. Those resolve through the body's
retained lineage graph, a node index there is not a position in `Shape.faces()`, and a freshly parsed
shape is not a node of that graph. A host that holds the shape its picks index into returns it from
`bodyShapeProvider`, and the shape a handler reads here is then that same one. Errors are
`IntrospectionTools.ToolError` (no scene, no such body, file missing) or `BodyLoadError` (unreadable
file); a handler that lets one escape produces an `isError` result that names it.

Both resolve the scene directory from the calling task, so they must run on the tool call's own
task or a child of it. `Task.detached` drops the directory passed to `outputDirectory:` and falls
back to the process default.

**Progress.** `OCCTMCPContext.reportProgress(_:total:message:)` sends `notifications/progress`
for the running call when the client put a `progressToken` in the request's `_meta`, and does
nothing otherwise, so a handler calls it unconditionally:

```swift
for (i, step) in steps.enumerated() {
    try Task.checkCancellation()
    try await step.run()
    await OCCTMCPContext.reportProgress(Double(i + 1), total: Double(steps.count), message: step.name)
}
```

Send values that rise with each call, and only while the handler is running: the spec ends a
request's progress when it completes. A notification that cannot be sent is dropped and never fails
the call. The built-in tools do not report progress today; this is for handlers that run for
seconds, such as a constraint solve.

**Cancellation.** When a client sends `notifications/cancelled`, the SDK cancels the Swift task
running the handler. A handler awaiting a cancellable call (`Task.sleep`, a `URLSession` request) is
interrupted at that await. Awaiting an actor's method is not a cancellation point, and neither is a
synchronous loop: check `try Task.checkCancellation()` between steps. Rethrow `CancellationError`
rather than turning it into a result. A handler that ignores the cancellation runs to its end,
because the server waits for it, but the server then sends no response for a request that was
cancelled, as the MCP spec asks, whatever the handler returned. The host's `toolCallObserver` still
sees the call finish.

## Embedding: promoting a script's output

`execute_script` runs the script against a stage directory (see above) and promotes a clean run
itself, by replacing the scene. A host that owns its scene store takes the last step instead:

```swift
let server = await makeOCCTMCPServer(
    outputDirectory: sceneDirectory,
    scriptStagePromoter: { stage, sceneDirectory in
        // `stage` holds what the script wrote: manifest.json, the body files it lists, and any
        // artefacts such as output.step. Put it into the scene the way the host does.
        try await sceneStore.promote(stage: stage, into: sceneDirectory)
    })
```

- The promoter is called only for a run that exited zero, left no `run-failed.json` and wrote a
  manifest that parses and lists only plain file names the stage holds. A failed run, a run that
  wrote no manifest, and a bad manifest are reported to the agent without calling it, and the
  scene is left as it was.
- With a promoter nothing is copied into the scene for it: the scene is the host's to change. The
  prior scene is still pushed onto `SceneHistory`, once the promoter has returned without throwing.
- The stage is outside the scene directory by construction, so a host can refuse a stage inside its
  own scene. OCCTMCP removes the stage when the promoter returns, whether it returned or threw; a
  host that wants to keep any of it (a quarantined stage to retry, say) moves it first.
- A promoter that throws fails the call: `Script ran, but promoting its output into the scene
  failed: <reason>`. What state it left the scene in is the host's to know.
- `ExecuteScriptTool.execute(code:...promoter:)` takes the same closure for a host that wraps the
  tool; it defaults to the one given to `makeOCCTMCPServer`, scoped to the tool call like the
  observers above.
- The child is told `OCCTSWIFT_OUTPUT_DIR`. OCCTMCP never exports `OCCTMCP_OUTPUT_DIR`, which names
  the scene and which the harness does not read.

## Embedding: observing tool calls and manifest writes

Two optional arguments to `makeOCCTMCPServer` let a host see what the built-in tools do:

```swift
let server = await makeOCCTMCPServer(
    outputDirectory: sceneDirectory,
    manifestWriteObserver: { bytes, tool in
        // Under the manifest lock, before the atomic rename. `tool` is the running tool's name.
        record(bytes, attributedTo: tool)
    },
    toolCallObserver: { event in
        // `.started`, then `.finished(isError:)`, for each `tools/call`.
        show(event.name, event.arguments, event.phase)
    })
```

- `manifestWriteObserver` runs inside `ManifestStore` for every write a tool makes, so a new
  mutating tool is covered without changes. Throwing aborts the write. `OCCTMCPContext.currentTool`
  holds the name; it is nil for a write made outside a tool call.
- `toolCallObserver` receives events one at a time, in order, on its own task: a slow observer never
  delays a tool result. Events carry a `callID` that ties a start to its finish.
- With neither set (the default) behaviour is unchanged.

## Units

The scene has no unit of its own, and no tool converts or labels one. A scene body is a BREP or a
mesh, and neither stores a unit, so every length a tool reports (a distance, a radius, a bounding
box, a coordinate), every area and every volume is in the unit the body was made or read in: its model
units. An area is in the square of the length unit and a volume in its cube.

- **STEP is millimetres.** It is the one place this server sets a unit: `import_file` and a body
  whose format is `step` read the file with a 1 mm target unit, so OCCT scales whatever unit the
  file declares into millimetres (`IOTools.loadShape`; the `unitInMeters: 0.001` argument).
- **A script body is in whatever its script drew in.** `ScriptContext` has no unit either. The
  examples in these docs draw in millimetres.
- **IGES, STL, OBJ and BREP are taken as the reader returns them.** This server applies no
  conversion to them.
- **Tools that name a unit state it.** The mesh tools put `mm` in field and parameter names
  (`lengthMm`, `areaMm2`, `toleranceMm`); those are the mesh's own coordinate units too, with no
  conversion (see [Mesh analysis](mesh-analysis.md)). The drawing read tools read the drawing's
  declared units and report millimetres per unit ([Drawing read](drawing-read.md)).

The descriptions of `get_scene`, `compute_metrics`, `measure_distance`, `measure_deviation`,
`deviation_histogram`, `signed_deviation_heatmap`, `measure_vertex_fit`,
`symmetric_difference_volume`, `show_bounding_box`, `check_thickness`, `analyze_clearance`,
`query_topology`, `select_topology`, `get_selection` and `select_by_feature` carry one shared
sentence saying this (`ModelUnits` in the Swift server; the Node server carries it on the tools it
has, which of the last four is `query_topology` alone), and `import_file`'s description says what a
STEP read does. The last four report lengths and areas (`length`, `radius`, `endpoints`, `center`,
`area`), so they carry the sentence that names an area as well; none of them reports a volume.

## Body formats, and supplying a body's shape

A manifest body carries a `format`, and every tool that reads a body's shape reads its file by
that format: `brep` through `Shape.loadBREP`, `step` through the STEP reader, and `iges`, `stl`
and `obj` as `import_file` does (one shared reader, so a body and an import of the same file
agree). The value is matched case-insensitively and `stp`, `igs` and `brp` are accepted. STEP is
read with a 1 mm target unit, as `import_file` reads it. A format outside that list is an error
that names it, as is a file that does not parse:

```text
Failed to read step body "valve" from /scene/valve.step: Failed to read /scene/valve.step: <status>
Body "valve" has format "glb", which this server cannot read. Supported formats: step, iges, obj, brep, stl.
```

Tools that write a body back write BREP and copy the input body's `format` onto the result:
`transform_body`, `apply_feature`, `heal_shape` and `align_bodies` overwrite the body's own file,
and `boolean_op` and `mirror_or_pattern` write a new file. A `step` body would be overwritten
with BREP bytes or a BREP file would be labelled `step`, so these accept `brep` bodies only and
refuse any other with `This tool edits brep bodies only`, leaving the file and the manifest as
they were. The raw-path tools (`graph_validate`, `graph_compact` and the other `brep_path`
tools) read BREP by construction.

A host that already holds a body's shape can hand it to the tools, so a pick the host made and
the entity a tool reads are the same one. A STEP assembly read twice can come back with a
different face order or different `GraphUID`s, and the host's own copy is the one its picks index
into:

```swift
let server = await makeOCCTMCPServer(
    outputDirectory: sceneDirectory,
    bodyShapeProvider: { body, outputDir in
        // The shape the host loaded for this body, or nil to let the tool read the file.
        hostScene.shape(forBodyId: body.id)
    })
```

- The provider is consulted first, by every read of a body's shape, including the history-aware
  reads behind `select_topology`, `get_selection`, `auto_dimension`, `select_by_feature` and
  `measure_distance`. Returning nil falls through to the format dispatch above. Throwing fails
  the tool call, except in the few lookups that already treat an unreadable body as absent
  (`remap_selection`, the `diff_overlay` markers and the source side of `find_correspondences`),
  where it counts as unreadable.
- The body's file stays the manifest's record of it, and most tools check it exists before asking
  the provider, so a host should still write the file. The provider replaces reading it.
- The retained lineage graph for a body is built from the provided shape and cached by that
  shape's identity as well as by the body file's fingerprint. A host that swaps the shape it holds
  without touching the file gets a rebuilt lineage, so a `selectionId`'s index and uid stay those
  of the shape the host holds. A lookup the host declines reads the file, never the host's old
  shape.
- Editing tools never ask the provider: they start from the body's file, and `align_bodies` with
  `apply: true` reads the file it is about to overwrite (a dry run reads like any other tool). A
  lineage built from the host's shape is not continued into an edit, so an edit runs on the same
  input whichever tool ran before it, and a `GraphUID` minted from a host pick does not survive
  the edit; `remap_selection` then resolves it by a lower rung. For the same reason a host-backed
  read of a body after an edit rebuilds its lineage from the host's shape (a refreshed copy is a
  different shape from the edit's output), which drops the history the edit recorded, so call
  `remap_selection` before reading the body again. A host that supplies shapes for bodies those
  tools edit should refresh its copy when the manifest changes, as it would for any edit.
- The registry keeps the host's shape alive in the body's lineage entry until that body is looked
  up again, renamed or cleared, so a host that drops a large body can find it retained.
- The provider is called synchronously, on whichever executor the tool is already running on:
  the main actor for `render_preview`, `pick_surface_point`, `align_bodies` and the mesh, heatmap,
  zone, fit and symmetry tools, and inside the history registry's actor for the lineage reads
  (`select_topology`, `get_selection`, `auto_dimension`, `select_by_feature`, `measure_distance`).
  It must return without waiting on either: a hop to the main actor with `DispatchQueue.main.sync`
  deadlocks in the main-actor tools, and `MainActor.assumeIsolated` traps in the rest. Keep the
  shapes in a lock-protected map and read that. The tool is handed the shape itself, uncopied, so
  the host also owns synchronisation of anything else that reads it while a tool runs.
- A tool that tessellates a body (`generate_mesh`, `render_preview`, `pick_surface_point` and the
  mesh and deviation tools) meshes the provided shape itself, and OCCT keeps a triangulation on
  the shape it meshes. A host that keeps its own display triangulation on that shape can return a
  copy for those tools, at the cost of the shared identity above, or accept that they share it.
- The provider is a task-local scoped to each tool call, like the observers above, so two servers
  in one process never see each other's. It is not seen from a `Task.detached`.
- With no provider (the default) behaviour is unchanged for `brep` bodies.

## Embedding: committing the manifest

Every built-in tool that changes the scene commits `manifest.json` through
`ManifestStore.update`, so a host that writes the manifest itself can take part in the same lock:

```swift
let store = ManifestStore(path: "\(sceneDirectory)/manifest.json")
let written = try store.update(willWrite: { bytes in
    // The exact bytes about to land, under the lock, before the atomic rename.
    digestOfOwnWrite = sha256(bytes)
}) { current in
    // `current` is nil when the file is absent.
    let current = try current.requiringScene()
    return current.replacing(bodies: current.bodies.filter { $0.id != "old" })
}
```

- `update` takes an advisory `flock` on `manifest.lock` in the scene directory (a separate file,
  because the atomic write replaces the manifest's inode), reads, runs the transform, calls
  `willWrite`, writes atomically, and releases. `ManifestStore.write` takes the same lock.
- Throwing from the transform or from `willWrite` aborts the write and leaves the file untouched.
- A malformed `manifest.json` throws `ManifestError.malformed`, from `update` and from every
  built-in tool, and is never overwritten. Tools no longer report it as "No scene loaded".
- The lock is not re-entrant: calling `update` or `write` on the same path from inside a closure
  waits `lockTimeout` (30 s by default) and throws `ManifestError.lockTimeout`.
- The guarantee holds between processes that know the lock. An OCCTMCP or `occtkit` that does not
  can still lose updates.

### Changes made while a tool runs

A tool can take minutes, and the scene can change meanwhile. `transform_body`, `boolean_op`,
`mirror_or_pattern`, `heal_shape` and `apply_feature` make their change to the manifest as it is
when they write it, under `manifest.lock`, in both servers. When what the change depends on has
gone, the call answers so and leaves the manifest alone: `Body not found: <id>` for a source or
input, `A body with id "<id>" already exists.` for the new body's id.

Both servers replace a body's file only if the file is as it was when the tool read it
([#355](https://github.com/SecondMouseAU/OCCTMCP/issues/355),
[#362](https://github.com/SecondMouseAU/OCCTMCP/issues/362)). An in-place `transform_body`,
`heal_shape` or `apply_feature`, or an `align_bodies` with `apply` (Swift only), on a body that
changed during the run answers `Body "<id>" changed while the tool ran. Nothing was written: run it
again.` The result is written beside the file and renamed over it under `manifest.lock`, so a reader
never sees part of a body. The manifest is written after the file: if that write then fails, the
Swift server's error says the body file was already rewritten, so the call is not one to run again.

`graph_compact` and `graph_dedup` follow the same rules when `output_path` names a body's file, in
both servers ([#377](https://github.com/SecondMouseAU/OCCTMCP/issues/377)): the file is replaced
only while the body still has it and it holds what it held when the call began, the manifest is
written so that the viewport reloads, and a body that is not BREP is refused. A symlink to the file,
and another spelling of its name on a volume that ignores case, are that file. An `output_path` that
a body takes while the tool runs is refused with `<path> became the file of body "<id>" while the
tool ran. Nothing was written: run it again.`

### A path the caller names

A tool that writes to a path its caller names never writes over a file of the scene
([#377](https://github.com/SecondMouseAU/OCCTMCP/issues/377),
[#384](https://github.com/SecondMouseAU/OCCTMCP/issues/384)). The files are a body's file, a graph's
file and the `.sqlite` beside it, `manifest.json`, `annotations.json`, `zones.json`,
`provenance.json`, `selection.json` and the lock and host files beside them, and anything inside
`highlight_requests/`. The path is compared by where it really is: through symlinks, in whatever
case the volume stores the name, and, for every tool but the two that edit a body's file, by any
hard link to one of them. The tool answers, before it does any work,
`<tool>: <argument> is the file of body "<id>". A tool never writes over a file of the scene: give
another <argument>. Nothing was written.` (the file of graph `<id>`, `<name>, a file the scene
keeps`, or `inside highlight_requests/, which the viewport host reads`, for the others). Writing a
new file into the scene directory is allowed (`out.step`, a render, a chart): only a name the scene
uses is not.

The tools are `export_scene`, `generate_drawing`, `generate_mesh` (with `outputPath`),
`simplify_mesh`, `render_preview`, `set_assembly_metadata`, `graph_compact` and `graph_dedup` in both
servers, and, in the Swift server, `signed_deviation_heatmap`, `overlay_render`,
`deviation_histogram`, `cross_section_compare` (`outputDir` and `imagePrefix`),
`segment_mesh_zones`, `zone_continuity_sweep`, `mesh_thickness`, `mesh_curvature`,
`fit_primitives`, `detect_mesh_features` (`renderPath`, `chartPath`) and
`reconstruct_export_session` (`path`). A picture a tool makes up a path for is claimed too.

The tool writes to a hidden directory beside the path, `.<uuid>.partial/`, under the name the caller
gave, and the result is moved into place at the end: `manifest.lock` is taken for that look and
move only, and only for a path in the scene directory, never for the write. So a long export does not
make other writers wait, a reader never sees half of a file, and a path that becomes a file of the scene
while the tool runs is caught: `<path> became the file of body "<id>" while the tool ran. Nothing was
written: run it again.` The directory is removed whatever comes of the call. A relative path is
resolved against the server's working directory, in the Node server too (the verbs it starts run in
their own). An output of several files (a text glTF and its buffer) is moved in one file after
another, each whole, once every path was looked at. A directory that is not there is made only by
the tools that always made one (`export_scene`, `generate_mesh`, `simplify_mesh`, `render_preview`,
`set_assembly_metadata` in the Node server; those that take a picture or chart path in the Swift
server, and `reconstruct_export_session`); the others refuse it, and a call that fails removes the
directories it made if they are empty.

`graph_compact` and `graph_dedup` are the two that may name a body's file, as an in-place edit,
described above; they rename over the name given, so a hard link to a body's file is left as it was.

The Swift server also runs the calls that edit one file one at a time, so overlapping calls in one
server each take effect: two `transform_body` calls on one body move it
twice. This covers `transform_body`, `heal_shape` and `apply_feature` on a source body (to a new
body too), `align_bodies` with `apply`, and `graph_compact` and `graph_dedup` on their
`output_path`. It does not reach another process: a second Swift server or a Node server editing the
same body at the same moment gets one of the two calls refused, as above. A call that is queued
still runs if the client cancels it, as a running one does.

Both servers refuse a `boolean_op` with `removeInputs`, in the same words, when an input's file
changed during the run, since removing the input would drop the change
([#371](https://github.com/SecondMouseAU/OCCTMCP/issues/371)). The Swift server also has that call
take its turn at both inputs' files, so an in-place edit of an input in the same server either runs
first and is in the result, or runs afterwards. Afterwards its body is gone and it is refused,
unless the result took that input's id, in which case it edits the result. The result of a
`boolean_op` takes the first input's colour and name as they are when it is written.

A call that fails or is refused leaves no body file and no `compare_versions` snapshot behind. The
one file that stays changed is a body file rewritten in place before a manifest write that then
failed, as above. `remove_body`, `clear_scene` and `boolean_op` with `removeInputs` delete a body's
file only when no body or graph of the manifest they write reads it, and before they let go of
`manifest.lock` ([#375](https://github.com/SecondMouseAU/OCCTMCP/issues/375),
[#385](https://github.com/SecondMouseAU/OCCTMCP/issues/385)). A body reads a file through its own
name, through each symlink on the way and through the file the links end at, whatever the length of the
chain, in whatever case the volume stores the names: all of those are kept, by where they really are,
and a link that no body reads through is removed and leaves what it points at. `execute_script`'s
cleanup of the previous scene follows the same rule, under the same lock hold as the manifest swap.

Neither server deletes a file that is not inside the scene directory, or one of the files the scene
keeps (`manifest.json`, `annotations.json` and the other sidecars, any file inside `highlight_requests/`,
and a graph's SQLite export), however a manifest names it
([#391](https://github.com/SecondMouseAU/OCCTMCP/issues/391)): a manifest that another program, or
an older server, wrote can say `"file": "../x.brep"`. Where a file is is the directory its entry is in,
with links followed and a name looked up as the kernel does, so `sub/../a.brep` is inside, `link/../x.brep`
is in the parent of what `link` points at, a name through a directory that is not there is nothing, a
file behind a link to a directory outside is not inside, and a link inside the scene that points outside
is an entry of the scene, which goes and leaves what it points at. A sidecar is known by its name, in
any case, or by being the same entry on the volume (a name the volume folds to it, a hard link). The
body is removed from the manifest all the same, and the answer says which file stayed
and why, in the same words in both servers, one sentence per file: `Could not remove ../x.brep, a file
of a removed body: it is not inside the scene directory, so it was left alone.` A file the scene keeps
reads `it is a file the scene keeps, so it was left alone`, and a delete that the system refuses gives
its reason (`Permission denied`) in the same sentence. `remove_body`, `clear_scene` and `boolean_op`
with `removeInputs` (`a removed input`) say it after their own answer, and `execute_script` among the
run's warnings (`a file of the previous scene`). A file that is already gone is not named, and a file
that two bodies name is named once. The system's reason is its `strerror` text, which the Node server
words as the Swift server does for the errors a delete meets (`File name too long`). The Node
server used to ignore a failed delete without a word.

Both servers give every new body the colour, name, roughness and metallic its source has when the
body is written, so a `set_appearance` made while the call ran is in it
([#386](https://github.com/SecondMouseAU/OCCTMCP/issues/386),
[#395](https://github.com/SecondMouseAU/OCCTMCP/issues/395): the Node server copied the colour and
name only until then). That is `transform_body`, `heal_shape` and `apply_feature` to a new body,
`mirror_or_pattern` and `boolean_op` (from its first input) in both servers, and in the Swift server
the zone bodies `segment_mesh_zones` registers (named `<source name> zone <n>`). A source with no
roughness or metallic gives the new body none. A source that has gone,
or has another id because of a `rename_body`, leaves nothing written, as above: the call answers
`Body not found: <id>` (`segment_mesh_zones` adds `No zone bodies were registered.`, and drops the
body's zones from `zones.json` again; when it cannot, for a lock it waited for in vain or a
`zones.json` it cannot read, the reply ends `Warning: the zones of "<id>" were not removed from
zones.json: ...` ([#393](https://github.com/SecondMouseAU/OCCTMCP/issues/393))).

The Node server also adds all of a pattern's bodies or none of them.

Apart from `execute_script`, whose script writes the manifest itself, every tool of either server
that writes `manifest.json` takes `manifest.lock`. Where there is no `flock(1)` (off macOS), none of
the Node server's tools take it.
