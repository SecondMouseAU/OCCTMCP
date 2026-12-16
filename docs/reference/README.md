---
title: Tool Reference
nav_order: 3
has_children: true
---

# OCCTMCP Tool Reference

A **detailed, per-tool reference** for the OCCTMCP MCP surface: one page per *tool family*, every
tool documented: what it does, its JSON-Schema parameters, what it returns, a runnable example call
with an example response, the underlying OCCTSwift / occtkit it drives, and gotchas.

OCCTMCP is an **MCP server**, not a library: clients call these tools over stdio MCP, each with a
single JSON-object argument, and get JSON text back. The **Swift** server (`occtmcp-server`) is the
canonical 83-tool surface documented here; the **Node** server exposes a 37-tool subset, and each tool
notes its Node availability.

**Numbers.** Wherever a tool takes a number, a whole number (`50000`) and a decimal (`50000.5`) read
the same way: a JSON integer is not a different type to the server (SecondMouseAU/OCCTMCP#296).
`select_topology` and `query_topology` refuse a `filter` that is not an object and a `limit` that is
not a whole number of at least 1, naming the argument (SecondMouseAU/OCCTMCP#313), and a `filter`
key that does not apply to the entity being asked about, naming both (SecondMouseAU/OCCTMCP#326).

**Wrong types.** On the Swift server every argument of every tool is read as one type, and a value of
another type is an error that names the argument and says what was sent, for example
`` `since` must be an integer, got a string. `` (SecondMouseAU/OCCTMCP#322,
SecondMouseAU/OCCTMCP#346). Nothing is converted or read as absent: `"false"` is not a boolean and
`"5"` is not a number. The same holds for the members of an object argument that a tool reads
(`options`, `params`, `metadata`, `anchors`, `transform`) and for the items of an array (`bodyIds`,
`color`, `points`), which an error names as `params.origin` or `points[1]`. A vector must have the
length its tool takes, and an `options.camera` or `options.displayMode` that is not one of the names
is an error that lists them. Absent and JSON `null` keep the default.

A whole number may be written `5.0` or `1e3`; one below the argument's minimum, or above its maximum
where it has one, is an error too (`` `since` must be at least 1. ``). The maximums are 10000 for
`bins`, `sections`, `stations`, `bands`, `params.count` and `params.totalCount`, 16384 for
`options.width` and `options.height`, and 1000000 for `symmetric_difference_volume`'s `maxSamples`.

Two things are outside this. The members of `generate_drawing`'s `spec` are decoded by
DrawingComposer, so a wrong type there fails the call with its message, which may not name the
member (`apply_feature`'s `feature`, which OCCTSwift decodes, does
[name it](construction.md#apply_feature)). And some strings of the right type that match no name still
take the default: `signMode`, `samplingDensity`, `set_assembly_metadata`'s `scope`, `import_file`'s
`format` and `options.background`.

**Ids.** An empty string is not a way to leave out the id of a body a tool is to make: both
servers refuse it, naming the argument, and write nothing (SecondMouseAU/OCCTMCP#373). This is
`outputBodyId` on `apply_feature`, `transform_body`, `boolean_op`, `mirror_or_pattern` and
`heal_shape`, `newBodyId` on `rename_body`, `bodyId` on `read_brep` and `idPrefix` on `import_file`.
Before this a server replaced the source body, or gave a body the id `""`.

An id names the body's file (`<id>.brep`) and is the stem of the files and ids a tool makes from it, so
**both servers refuse an id that is not usable as a file name, before anything is written**
(SecondMouseAU/OCCTMCP#382): `cannot be used as an id: <reason>`. The Node server took `../x` and moved
the verb's file to `<scene>/../x.brep`, which a later `remove_body` deleted; both servers built the
name of a new file from the id of `transform_body`, `heal_shape`, `apply_feature`, `boolean_op` and
`mirror_or_pattern`, so in the Node server `/../../x` wrote outside the scene directory, and in the
Swift server it failed after the work was done. An id is refused when it:

| reason | why |
|--------|-----|
| is empty (the argument's own message) or blank, which is white space only | an id nobody can read back |
| starts with a dot | `.` and `..` are directories, and a file named for the id is hidden |
| contains `/` or `\` | a path separator, on any platform the Node server runs on |
| contains `:` | a drive on Windows (`C:x`), and a separator in some file managers |
| contains a control character, NUL included | it ends a path early or is not shown |
| is longer than 200 bytes of UTF-8 | a file name holds 255, and the tools add up to 24 around the id |

The first reason in that order is the one given, and each is a rule for the id as a whole: `a..b` and
`a b` are fine. The Swift server used to refuse only an empty id, a leading dot and `/` (and only
`read_brep`, `import_file` and an `ExtraTool` handler's `SceneBodies.add` did); the Node server refused
none. The rule is the same code in two languages, `IDArguments.swift` and `src/id-arguments.ts`, and it does
not depend on the volume the scene is on (a leading space or a case-only difference is not a reason,
since whether they clash is the volume's business, and an import checks the file names itself).
The rule keeps an id from being a path or hidden; it is not the intersection of every file system's
rules, so `a?b`, `CON` and a name with a trailing dot are accepted, as the volumes the Swift server
runs on take them, and a Windows volume gives its own error for a name it cannot hold.
`tests/fixtures/body-ids.json` lists ids both servers accept and refuse, and both are tested against
it. A body already in a scene, such as one a script named, is not checked: only an id a tool is given.

**The id a tool makes when it is given none is held to the same rule** (SecondMouseAU/OCCTMCP#392). The
default id of a result is made from ids the scene already has, `<op>-<aBodyId>-<bBodyId>` for
`boolean_op`, `<kind>-<bodyId>` for `mirror_or_pattern`, and the file's name without its extension for
`read_brep`, and with `registerZones` `segment_mesh_zones` (Swift server) makes `<bodyId>_zone<n>`.
Each of those ids can be as long as the rule allows, so two joined can be more than a file name holds,
and the call used to fail after its work with an error about the file. Both servers now check the
default before reading the scene or running anything, with the reasons above and in the same order, and
answer with a message of this shape: ``<tool>: `outputBodyId` was left out, and the id made for the
result instead, <what it is made of>, cannot be used as an id: <reason>. <the rule> Give the result an
id with `outputBodyId`. Nothing was written.`` (`bodyId` for `read_brep`; for the zones, to rename the
body with `rename_body`, lower `registerCap` or leave `registerZones` out). An id is never
cut short or hashed to fit: the caller gives one. The number a pattern's instances are numbered with
(`<outputBodyId>-<n>` in the Node server) is not counted, so a given id of 200 bytes still makes them.
`apply_feature`, `heal_shape` and `transform_body` make no default id: a call that leaves
`outputBodyId` out edits the source body in place.

**An id the scene already has is found before the work, too.** `boolean_op`, `transform_body`,
`heal_shape`, `apply_feature` and `mirror_or_pattern` refuse it before they run anything, in both
servers; the Node `read_brep` did so only after the verb had run, and now does it first, as the Swift
one does, and the Node `mirror_or_pattern` looks at every instance id its arguments say it will make
(`<id>-0` to `<id>-<count - 1>`) and not only at `<id>-0`. The manifest lock still decides when the
bodies are added. `segment_mesh_zones` with `registerZones` is the exception: a zone id the scene has
is a warning and that zone is skipped, so that a second run still reports its zones.

**Ids that are canonically equal are one id** (SecondMouseAU/OCCTMCP#392). `café` spelled with one code
point and with `e` plus a combining accent are one id in the Swift server, whose string comparison is
canonical, and are one file on a volume such as APFS. The Node server compared ids with `===` and file
names with `toLowerCase()` only, so it made two bodies of them, or took one for the other's file. It now
compares ids by canonical equivalence (NFC), and file names by canonical equivalence and without case
(`src/names.ts`), wherever it looks a body up, asks whether an id or a file name is taken, decides
which files a write may land on or a delete may remove, lists the files the manifest names, or compares
two versions of the scene. Only the comparison is canonical: the manifest keeps the spelling the caller
gave, and `café` is not `cafe` or `CAFÉ`, nor is `ﬁ` (a ligature) `fi`, since that is a compatibility
equivalence and not a canonical one. The pairs both servers are tested with are in
`tests/fixtures/body-ids.json` (`canonical`).

`mirror_or_pattern` takes `outputBodyId` in both servers; the Node server's older name,
`outputBodyIdPrefix`, is accepted by both as the same argument, and two that differ are refused
(SecondMouseAU/OCCTMCP#387).

This complements the other docs:
- [Cookbook](../guides/cookbook/): *task-oriented* recipes that chain these tools.
- [README tool table](https://github.com/SecondMouseAU/OCCTMCP#mcp-tools): the one-line catalog.

## Page layout

One file `docs/reference/<family>.md` per tool family. Each page:

```markdown
---
title: <Family>
parent: Tool Reference
nav_order: <n>
---

# <Family>

<1–3 sentences: what this family is for and when an LLM reaches for it.>

## Tools

- [`tool_a`](#tool_a) · [`tool_b`](#tool_b) · …

---

## `tool_name`     ← one `##` per tool, in the page's tool order

<one-line summary: what it does.>

**Server:** Swift + Node   *(or)*   Swift only

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `bodyId` | string | yes | … |
| `metrics` | string[] | no | … |

<omit the row's table entirely if the tool takes no arguments; say "No parameters.">

**Returns**: <what the JSON result contains; note error conditions.>

**Example**

​```json
// tool call arguments
{ "bodyId": "part", "metrics": ["volume", "boundingBoxOptimal"] }
​```
​```json
// example result
{ "volume": 1000.0, "boundingBoxOptimal": { "min": [0,0,0], "max": [10,10,10] } }
​```

**Notes**: gotchas / cross-references. *(omit if none)*
**Drives**: the OCCTSwift call / occtkit verb behind it. *(omit if unknown)*
```

## Entry rules (the contract)

1. **Parameters come verbatim from the JSON Schema** provided to you (`docs-build/schemas/<family>.json`):
   names, types, `required`, and the schema `description`. Do not invent or rename parameters.
2. **Every tool in the family file gets one `##` section**, in the order listed in that file.
3. **`Server:` line is required**: use the `nodeAvailable` flag in the schema: `Swift + Node` when
   true, `Swift only` when false.
4. **Examples must be schema-faithful**: only real parameters, correct types. Keep them minimal and
   realistic (a `bodyId` like `"part"`, a path under the output dir). Mark illustrative result JSON as
   an example; don't over-specify exact numbers you can't know.
5. **No invention.** Behaviour comes from the schema `description`, the [README](https://github.com/SecondMouseAU/OCCTMCP#mcp-tools),
   and the architecture notes in your prompt. If a detail is unclear, state it briefly: don't fabricate.
6. **Concise.** Reference, not prose: one summary line, a parameter table, returns, one example.

## Families

| Page | Tools |
|------|-------|
| [Core & scripting](core.md) | execute_script, get_script, get_scene, export_model, get_api_reference, ping |
| [Scene mutation](scene-mutation.md) | remove_body, clear_scene, rename_body, set_appearance, compare_versions |
| [Introspection & measurement](introspection.md) | validate_geometry, compute_metrics, query_topology, measure_distance, measure_deviation, recognize_features, inspect_assembly |
| [Construction](construction.md) | apply_feature, transform_body, boolean_op, mirror_or_pattern |
| [Engineering analysis](engineering.md) | check_thickness, analyze_clearance, heal_shape |
| [Selection & remap](selection.md) | select_topology, remap_selection, find_correspondences, select_by_feature, list_selections, clear_selections, get_selection, highlight_selection |
| [Annotations & overlays](annotations.md) | add_dimension, add_scene_primitive, auto_dimension, show_bounding_box, diff_overlay, remove_scene_annotation, list_annotations |
| [I/O](io.md) | read_brep, import_file, export_scene, set_assembly_metadata |
| [Mesh & visualization](mesh-visualization.md) | generate_mesh, simplify_mesh, render_preview, pick_surface_point, generate_drawing |
| [Drawing read](drawing-read.md) | read_drawing, list_drawing_entities, list_drawing_dimensions, measure_drawing |
| [Mesh analysis (zones)](mesh-analysis.md) | segment_mesh_zones, zone_continuity_sweep, list_zones, clear_zones, mesh_diagnose, mesh_thickness, detect_symmetry, align_bodies, mesh_curvature, fit_primitives, detect_mesh_features |
| [Topology graph](topology-graph.md) | graph_validate, graph_compact, graph_dedup, graph_ml, graph_select, feature_recognize |
| [Reconstruction graph](reconstruction.md) | reconstruct_get_graph, reconstruct_set_decision, reconstruct_force_fit, reconstruct_confirm_instances, reconstruct_export_session, reconstruct_import_session |
