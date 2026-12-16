---
title: I/O
parent: Tool Reference
nav_order: 8
---

# I/O

Tools for bringing geometry into the scene from disk, exporting the scene to standard CAD formats, and annotating XCAF assembly documents with structured metadata. Use these when loading existing BREPs or neutral-format files, shipping deliverables, or stamping part numbers and materials onto an assembly.

## Tools

- [`read_brep`](#read_brep) · [`import_file`](#import_file) · [`export_scene`](#export_scene) · [`set_assembly_metadata`](#set_assembly_metadata)

---

## `read_brep`

Add a `.brep` file from disk to the scene as a new body.

**Server:** Swift + Node

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `inputPath` | string | yes | Path to the `.brep` file to load. |
| `bodyId` | string | no | ID to assign in the scene manifest; the file name without its last extension if omitted (`plate.v2.brep` is `plate.v2`), in both servers. Usable as a file name, in both servers: not empty or blank, no leading dot, no `/`, `\` or `:`, no control character, at most 200 bytes. An id the scene has is an error. The [Tool Reference](README.md) says why. |
| `color` | number[] | no | RGB or RGBA colour for the body (values 0–1). |
| `allowInvalid` | boolean | no | Load a topologically invalid / loose-face shape as-is (skip the validity write-gate) so `compute_metrics` / `measure_deviation` / `validate_geometry` can run on an in-progress reconstruction. Default `false`. |

**Returns**: The updated scene manifest entry for the new body, including its assigned `bodyId` and bounding info. Returns an error if the file does not exist or fails to parse (and `allowInvalid` is `false`).

A file that parses but holds nothing with a bounding box (an empty or null shape) is also an error. The bounding box is read before the scene is written, so this case leaves the scene untouched rather than registering a body whose reported extent would have to be invented.

**Example**

```json
// tool call arguments
{ "inputPath": "/Users/me/output/part.brep", "bodyId": "part", "color": [0.7, 0.7, 0.8] }
```
```json
// example result
{ "bodyId": "part", "name": "part", "path": "/Users/me/output/part.brep" }
```

Both servers add the body under `manifest.lock`, to the scene as it is then, so an import does not
write over what another call or server did meanwhile. Both refuse an id the scene already has, with
`Body id "<id>" already exists. Pass a different bodyId.` (`import_file` [numbers it](#import_file)
instead), before the BREP is read in either server. An id made from the file's name is held to the rule
for an id, so a BREP called `.plate.brep` needs a `bodyId`: ``read_brep: `bodyId` was left out, and the id
made for the body instead, the file's name without its extension, cannot be used as an id: it starts
with a dot. ... Give the body an id with `bodyId`. Nothing was written.`` The Node server's reply begins with a line, `Imported 1 bodies via
load-brep: <id>.`, before the report, which the Swift server gives alone; the Node server gives a
body file a new name when the name is taken, and creates the output directory when it is not there.

**Notes**: Set `allowInvalid: true` when loading a mesh-reconstructed solid that has open shells or non-manifold edges; the shape is added as-is so you can immediately call `validate_geometry` to inspect its defects or `measure_deviation` to certify it against a reference mesh. The validity gate is re-applied on the next `export_scene` call. On the Swift server a body whose file name (`<id>.brep`) another body already has, compared without regard to case, is refused instead of overwriting that body's file.

---

## `import_file`

Multi-format CAD import (STEP / IGES / BREP / STL / OBJ). Adds the imported shape as a single body.

**Server:** Swift + Node. The Node server runs `occtkit import`, which checks the shape is valid
unless it is told not to; a mesh shell is not valid, so both servers skip the check for every STL and
OBJ, whatever `allowInvalid` says (the Node server sends the verb `allowInvalid: true` for them).
Before SecondMouseAU/OCCTMCP#387 an OBJ mesh the Swift server took failed in the Node server with
`Shape is invalid or empty` until `allowInvalid` was set.

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `inputPath` | string | yes | Path to the file to import. |
| `format` | `"auto"` \| `"step"` \| `"iges"` \| `"brep"` \| `"stl"` \| `"obj"` | no | File format; defaults to `"auto"`, inferred from extension (`.step`/`.stp`, `.iges`/`.igs`, `.brep`/`.brp`, `.stl`, `.obj`). An explicit `format` **overrides** the extension sniff. |
| `idPrefix` | string | no | Start of the new body's id, `imported` when left out, for every format. Usable as a file name, as a `bodyId` is, in both servers. See **Ids** below. |
| `allowInvalid` | boolean | no | Import a topologically invalid / loose-face shape as-is (skip the validity write-gate) so the analysis tools can measure an in-progress reconstruction. Default `false`. |

**Returns**: The scene manifest entries for all bodies added, each with its `bodyId`. Returns an error if the format is unrecognised or import fails.

**Example**

```json
// tool call arguments
{ "inputPath": "/Users/me/models/bracket.step", "format": "step", "idPrefix": "bracket" }
```
```json
// example result
{ "added": [{ "bodyId": "bracket", "name": "bracket" }] }
```

**Ids.** Importing the same thing twice adds two sets of bodies, named alike in both servers: the
body is `idPrefix` (`imported` when left out, a BREP too: the file's name is not used), then
`idPrefix_1`, `idPrefix_2` for each import after it, the first of those that no body has as its id or
as its file name (compared without regard to case). The Node server's `occtkit import` calls its body
`<idPrefix>_0` and its `load-brep` calls one by the file's name, so the Node server renames them as it
adds them (SecondMouseAU/OCCTMCP#387; before that the first import was `imported_0`, or the file's
name for a BREP, and a second took the next number). The Node server alone reads a STEP assembly with
`preserveAssembly` (and takes `healOnImport`), and names its parts `<idPrefix>_<n>`: they move all
of their numbers up together when the scene has any of them, that of a tree node with no body
included, and the report's `addedBodyIds` and `assembly` tree carry the ids the scene got. Before
SecondMouseAU/OCCTMCP#378 the Node server skipped a second import and added nothing. A BREP whose file
name starts with a dot imports under `idPrefix`, as any other.

The Node server's reply is a line, `Imported <n> bodies via import: <ids>.`, and then the verb's
report, with the colour codes OCCT's own messages carry taken out; the Swift server's reply is the
report alone.

**Notes**: Like `read_brep`, `allowInvalid: true` bypasses the write-gate so you can load a loose-face or open-shell STEP file produced by a reconstruction tool and immediately measure it with `measure_deviation` or `validate_geometry`. A STEP file is one body, however many solids it holds; only the Node server's `preserveAssembly` makes one body per node of the assembly tree, each named `idPrefix_<n>`. On the Swift server a body whose file name (`<id>.brep`) another body already has, compared without regard to case, is refused instead of overwriting that body's file.

**Units.** A STEP file is read with a 1 mm target unit (`Shape.loadSTEP(fromPath:unitInMeters: 0.001)` on the Swift server and in `occtkit import`), so OCCT scales whatever unit the file declares into millimetres and the body is in millimetres. IGES, BREP, STL and OBJ are taken as read: this server applies no unit conversion to them (see [Units](core.md#units)).

BREP (`.brep` / `.brp`) is a single shape, so it imports as one body. On the **Swift** server it loads in-process via `Shape.loadBREP`. On the **Node** server it is routed to the occtkit `load-brep` verb (occtkit's `import` verb itself has no BREP loader), so `import_file` is a single entry point for every format on both servers (you don't need to fall back to `read_brep` for BREP).

**Mesh formats (STL / OBJ)** load in-process on the Swift server as a *raw triangulated shell* (`Shape.loadSTL` / `Shape.loadOBJ`, no sew/heal so an open scan skin isn't distorted). Because a mesh shell isn't a valid solid, the write-gate is skipped automatically for these formats (you don't need `allowInvalid`). This is the front door for a **reference scan / STL skin**, import it, then certify a reconstruction against it with [`measure_deviation`](introspection.md#measure_deviation) or [`cross_section_compare`](introspection.md#cross_section_compare).

---

## `export_scene`

Export the current scene (or a named subset of bodies) to STEP / IGES / BREP / STL / OBJ / glTF / GLB.

**Server:** Swift + Node

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `format` | `"step"` \| `"iges"` \| `"brep"` \| `"stl"` \| `"obj"` \| `"gltf"` \| `"glb"` | yes | Output format. |
| `outputPath` | string | yes | Destination file path (must be writable). Not the file of a scene body. |
| `bodyIds` | string[] | no | Subset of body IDs to export; omit to export the entire scene. |

**Returns**: Confirmation with the written `outputPath` and the list of body IDs exported. Returns an error if no scene bodies exist or the path is not writable.

An `outputPath` that is a file of the scene (a body's file, whether or not that body is exported, a graph's file, `manifest.json` and the other files the scene keeps, anything inside `highlight_requests/`) is refused and nothing is written ([#377](https://github.com/SecondMouseAU/OCCTMCP/issues/377), [#384](https://github.com/SecondMouseAU/OCCTMCP/issues/384)): an export is not an edit, and would write into a file a viewer or a later call is reading. A symlink or hard link to such a file, and another spelling of its name on a volume that ignores case, are that file. The export is written to a file of its own beside `outputPath` and moved into place at the end, so no lock is held while it is written, and a path that becomes a file of the scene meanwhile is refused. Writing to another name in the scene directory (`out.step`) is allowed. The Node server resolves a relative `outputPath` against its own working directory.

**Example**

```json
// tool call arguments
{ "format": "step", "outputPath": "/Users/me/output/assembly.step" }
```
```json
// example result
{ "outputPath": "/Users/me/output/assembly.step", "exported": ["base", "bracket", "lid"] }
```

**Notes**: `glb` produces a single binary glTF bundle suitable for web viewers. Use `bodyIds` to isolate a subassembly without removing bodies from the scene. Internally this runs a one-shot templated script via `occtkit` on both the Swift and Node servers. On the Node server that run takes its turn with every other `occtkit run` (see [`execute_script`](core.md#execute_script)).

---

## `set_assembly_metadata`

Write XCAF document- or component-level metadata onto an OCAF document and save as binary `.xbf`. Mirrors `occtkit set-metadata`.

**Server:** Swift + Node

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `inputPath` | string | yes | STEP or XBF input file. |
| `outputPath` | string | yes | Output `.xbf` path. |
| `metadata` | object | yes | Metadata fields to write (see sub-fields below). |
| `scope` | `"document"` \| `"component"` | no | Whether to target the whole document or a specific component. |
| `componentId` | integer (≥ 0) | no | Component index to target when `scope` is `"component"`. |

`metadata` sub-fields (all optional within the object):

| name | type | description |
|------|------|-------------|
| `title` | string | Assembly or component title. |
| `partNumber` | string | Part number. |
| `revision` | string | Revision string. |
| `material` | string | Material name. |
| `weight` | number | Weight value. |
| `drawnBy` | string | Author or drafter name. |
| `customAttrs` | object (string→string) | Arbitrary key/value pairs. |

**Returns**: Confirmation with the written `outputPath`. Returns an error if the input file cannot be read or the output path is not writable.

**Example**

```json
// tool call arguments
{
  "inputPath": "/Users/me/output/assembly.step",
  "outputPath": "/Users/me/output/assembly_meta.xbf",
  "scope": "document",
  "metadata": {
    "title": "Mounting Bracket",
    "partNumber": "MB-0042",
    "revision": "B",
    "material": "6061-T6 Aluminium",
    "drawnBy": "E. Lynch-Bell",
    "customAttrs": { "project": "OCCTMCP-demo" }
  }
}
```
```json
// example result
{ "outputPath": "/Users/me/output/assembly_meta.xbf" }
```

**Notes**: The output is always `.xbf` (binary OCAF format), regardless of the input format. To target a specific sub-component, set `scope: "component"` and provide `componentId` (zero-based index into the XCAF shape tree). Use `inspect_assembly` (see [Introspection & measurement](introspection.md#inspect_assembly)) to discover component indices first. An `.xbf` input (such as a previous output) is read with the OCAF reader and keeps its earlier metadata. An empty file, a file without the binary OCAF `BINFILE` header, or a body the reader rejects returns an error naming the cause.
