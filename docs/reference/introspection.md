---
title: Introspection & measurement
parent: Tool Reference
nav_order: 3
---

# Introspection & measurement

These tools read the current scene without modifying it: validating geometry, querying topology, computing physical properties, measuring distances and surface deviations, and inspecting assembly hierarchies. Reach for them after `execute_script` builds a body, or any time you need ground-truth numbers before making a design decision.

## Tools

[`validate_geometry`](#validate_geometry) · [`compute_metrics`](#compute_metrics) · [`query_topology`](#query_topology) · [`measure_distance`](#measure_distance) · [`measure_deviation`](#measure_deviation) · [`measure_vertex_fit`](#measure_vertex_fit) · [`deviation_histogram`](#deviation_histogram) · [`cross_section_compare`](#cross_section_compare) · [`symmetric_difference_volume`](#symmetric_difference_volume) · [`recognize_features`](#recognize_features) · [`inspect_assembly`](#inspect_assembly)

Signed / spatially-resolved surface comparison (the certify-a-reconstruction toolset, #61–#63, #66, #70) also renders to PNG via [`signed_deviation_heatmap`](mesh-visualization.md#signed_deviation_heatmap) and [`overlay_render`](mesh-visualization.md#overlay_render).

---

## `validate_geometry`

Per-body topology validation against OCCTSwift's `TopologyGraph.validate()`.

**Server:** Swift + Node

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `bodyId` | string | no | Specific body to validate. If omitted, validates every body in the scene except raw `stl` / `obj` mesh shells (name one to validate it), each read by its manifest `format`; a body that cannot be read gets an `error` entry rather than being skipped (Swift server). |

**Returns**: JSON object with a per-body validity report: `valid` boolean and a list of any violations found (open shells, bad orientation, degenerate edges, etc.). Returns an error string if the body is not found.

**Example**

```json
// tool call arguments
{ "bodyId": "housing" }
```
```json
// example result
{ "bodyId": "housing", "valid": true, "issues": [] }
```

**Drives**: `GraphIO` + `TopologyGraph.validate()` in-process (no subprocess).

---

## `compute_metrics`

Compute volume, surface area, center of mass, bounding box, and/or principal axes for a scene body.

**Server:** Swift + Node

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `bodyId` | string | yes | Body to measure. |
| `metrics` | string[] | no | Subset to compute. Default: all except `boundingBoxOptimal`. Items: `volume`, `surfaceArea`, `centerOfMass`, `boundingBox`, `boundingBoxOptimal`, `principalAxes`. `boundingBoxOptimal` (tight AddOptimal extent) is opt-in, so list it explicitly. |

**Returns**: JSON object keyed by requested metric name. `boundingBox` and `boundingBoxOptimal` each return `{ min: [x,y,z], max: [x,y,z] }`. `centerOfMass` returns `[x,y,z]`. `principalAxes` returns three orthogonal unit vectors. Returns an error string if the body is not found.

**Units**: lengths and coordinates are in model units, `surfaceArea` in the square of that unit and `volume` in its cube; the unit is millimetres for a body that came from STEP and otherwise the unit the body was made or read in (see [Units](core.md#units)).

**Example**

```json
// tool call arguments
{ "bodyId": "part", "metrics": ["volume", "surfaceArea", "boundingBoxOptimal"] }
```
```json
// example result
{
  "volume": 5890.3,
  "surfaceArea": 2104.7,
  "boundingBoxOptimal": { "min": [0.0, 0.0, 0.0], "max": [25.0, 20.0, 15.0] }
}
```

**Notes**: `boundingBox` uses `Bnd_Box` and over-reports extents for curved B-spline faces (it encloses the control-point hull, not the actual surface). Use `boundingBoxOptimal` (`BRepBndLib::AddOptimal`) when you need the tight envelope, at a small extra compute cost. `boundingBoxOptimal` is intentionally excluded from the default-all set.

Both bounding-box keys are **omitted entirely** for a body that has no bounding box at all (an empty or null shape). They are never reported as a zero-sized box at the origin, which would be indistinguishable from a real zero-sized body sitting at the origin. Treat an absent key as "not measurable", not as zero.

**Drives**: direct OCCTSwift property calls (no `occtkit` subprocess).

---

## `query_topology`

Find faces, edges, or vertices on a body matching optional criteria. Returns stable index-based IDs (`face[N]`, `edge[N]`, `vertex[N]`) that can be passed to selection tools.

**Server:** Swift + Node. `index` and `indices` (SecondMouseAU/OCCTMCP#298) are Swift only: the Node tool passes `filter` and `limit` through to `occtkit query-topology`, which has no way to select an entity by position.

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `bodyId` | string | yes | Body to query. |
| `entity` | string (enum) | yes | Entity kind: `face`, `edge`, or `vertex`. |
| `filter` | object | no | Optional filter, AND-combined. face: `surfaceType`, `minArea`, `maxArea`, `normalDirection` (three numbers, not all zero), `normalTolerance` (a tolerance on `|cos θ - 1|` between the face normal and `normalDirection`, default 0.01, not degrees). edge: `curveType`, `minLength`, `maxLength`. A vertex takes no key. On the Swift server a key for another kind of entity is an error naming the key and the entity (`` `filter.minLength` does not apply to a face. A face takes ... ``), and any key is one on a vertex, unless the value is `null` (SecondMouseAU/OCCTMCP#326); before that it was ignored, so `minLength` on `entity: "face"` kept every face. On the Swift server these are the same eight keys, read and applied by the same code, as `select_topology` (SecondMouseAU/OCCTMCP#312); before that `query_topology` read only `surfaceType`, `curveType`, `minArea` and `maxArea` and answered every entity for a filter that used the others. The Swift server takes `minArea`, `maxArea`, `minLength`, `maxLength` and `normalTolerance` as a whole number (`50000`) or a decimal (`50000.5`); a value of any other type (a string, a boolean, an array, an object) is an error naming the field (`` `filter.minArea` must be a number ``), never a bound that is dropped (SecondMouseAU/OCCTMCP#296), and so is a `normalDirection` that is not an array of three finite numbers or is all zero, and a `surfaceType` or `curveType` that is not a string. `null` reads as no bound. A key that is none of the eight is an error naming it and listing them, so a misspelt `minlength` is not read as no bound. A negative `normalTolerance`, and a `normalTolerance` with no `normalDirection` to apply to, are errors too. A face whose normal cannot be evaluated does not match a `normalDirection`. A range with its minimum above its maximum keeps nothing, and `matched` says `0`. A `filter` that is not an object (a string, a number, a boolean, an array) is an error naming `filter` (SecondMouseAU/OCCTMCP#313), never read as no filter. |
| `limit` | integer (≥1) | no | Maximum number of results to return. A `limit` that is not a whole number of at least 1 (`"1"`, `1.5`, `0`, `-1`) is an error naming `limit`, never read as no limit (SecondMouseAU/OCCTMCP#313); before that a string or a fraction was ignored and a negative number stopped the server with a Swift runtime trap. |
| `index` | integer (≥0) | no | Read the one entity at this position (SecondMouseAU/OCCTMCP#298), any `entity`. See [Reading by index](#reading-by-index). |
| `indices` | array of integers (each ≥0) | no | Read the entities at these positions, in this order (SecondMouseAU/OCCTMCP#298), any `entity`. Not combined with `index`. |
| `includeNeighbors` | boolean | no | Face only (#199). Add `neighbors`, `neighborCount` and `neighborsTruncated` to each face. Default false. |
| `neighborLimit` | integer (≥1) | no | Face only. Per-face cap on `neighbors`. Default 16. `neighborCount` always reports the true number. |
| `oppositeFaces` | boolean | no | Face only (#199). Add `oppositeFace` to each planar face. Default false. |
| `oppositeMethod` | string (enum) | no | `exact` (default, face-outline overlap) or `bbox` (projected bounding boxes; cheaper, can report a false opposite for an L-shaped face). |
| `maxUnlimitedFaces` | integer (≥0) | no | Face-count guard, default 200. With no `limit`, `includeNeighbors` or `oppositeFaces` on more matching faces than this is an error asking for a `limit` or a narrower `filter`. |

`includeNeighbors` and `oppositeFaces` with any `entity` other than `face` are errors. So is a value of the wrong type for any of these five (`"yes"` for a flag, `"3"` or `1.5` for a number, `5` for `oppositeMethod`): the error names the argument and says what was sent, for example `` `includeNeighbors` must be true or false, got a string. `` Before SecondMouseAU/OCCTMCP#322 each was read as absent.

### Reading by index

`index` (one integer) and `indices` (an array) read entities whose position you already hold, instead of listing the body and searching the list. The position is the `N` in `face[N]` and the `index` every row carries, in `Shape.faces()` / `.edges()` / `.vertices()` order: the same value `get_selection` reports as `index`, so a `get_selection` follow-up that wants the full row (`center`, `area`, `normal`) is one call. It is not the index embedded in a `selectionId`; see the Returns paragraph below.

- **The row is the full query's row.** Each entry returns the row the unqualified query returns for that entity, built by the same code, with the same fields for the kind. `includeNeighbors`, `neighborLimit`, `oppositeFaces` and `oppositeMethod` apply to it. The `maxUnlimitedFaces` guard counts the listed rows, repeats included, so a long or repeated list with either flag is bounded like a long scan: more than the guard allows is an error asking for fewer `indices` (or a higher `maxUnlimitedFaces`).
- **One row per entry, in the order given.** A repeated position gives a repeated row, not a collapsed one, so the answer lines up with the request. An empty `indices` is a list of nothing: it returns `results: []`, never the whole body.
- **`total` and `truncated`.** `total` is still the number of entities of that kind on the body (so it shows the valid range, `0` to `total - 1`) and `truncated` is `false`.
- **Not combined with `filter` or `limit`.** They select entities directly, so `index` or `indices` together with a non-empty `filter`, or with `limit`, is an error rather than one of them being ignored. The check reads the arguments as sent, so a filter whose values the filter parser would not use still counts. `index` and `indices` together is an error too. An empty `filter` object is no filter. A JSON `null` for `index` or `indices` is the same as leaving it out.
- **A bad position is an error, never skipped.** A position that is negative, or at or past the number of entities of that kind (including any value above `Int32.max`), fails the whole call, naming the first one and the valid range: `face index 6 is out of range: this body has 6 faces, so valid indices are 0 to 5.` A value that is not an integer (`1.5`, `"3"`, `true`, `null` inside `indices`) fails the same way, naming the argument: `` `indices[1]` must be an integer, got 1.5. ``

An agent that holds `face[303]` of a 1,761-face body reads it back with `{"bodyId": "valve", "entity": "face", "index": 303}`: a few hundred bytes, against 410 KB for the filtered listing with neighbours that the same check needed before.

**Returns**: On the Swift server, an object `{ entity, results, total, matched, truncated, warnings }`. `results` is the array of matching topology entries and `total` is the number of entities of that kind the body has (every face, edge or vertex), counted before `filter` and `limit` apply: it does not shrink when the filter matches fewer, so it is not a match count (SecondMouseAU/OCCTMCP#296). `matched` (SecondMouseAU/OCCTMCP#315) is the match count: how many entities passed the filter, counted before `limit` applies, so with no filter it equals `total`, and when `truncated` is true it is the size of the whole match and `limit` is what cut `results` short of it. For an `index` / `indices` read it is the number of rows listed, repeats included. `results` holds the matches, up to `limit`, and `truncated` is true when `matched` is more than the rows it holds. `warnings` is omitted when empty. Each entry in `results` has its stable ID, an `index` (the `N` in `face[N]`, in `Shape.faces()/.edges()/.vertices()` enumeration order: the same `index` `get_selection` reports for the same entity, but NOT the index embedded in a `selectionId`, which is a BRepGraph node index that only coincides for faces; call `select_topology` to mint a `selectionId` rather than composing one by hand), and geometric properties (type, area/length as applicable). Face entries (#197) also carry `center` (a point at the surface's UV midpoint, which can lie off a heavily trimmed face) and `normal` at that point, so faces can be compared without selecting each one first. With `includeNeighbors` (#199), a face also carries `neighbors` (`[{index, convexity, sharedEdgeCount}]`, ascending `index`, all in `Shape.faces()` order so they match `face[N]` and `get_selection`'s `index`), `neighborCount` (the true count) and `neighborsTruncated` (true when `neighborLimit` cut the list). On a compound where two solids share a face, the shared face's occurrences merge into one entry and their shared-edge counts add. With `oppositeFaces`, a planar face also carries `oppositeFace` (`{index, distance, method}`), the nearest planar face that is anti-parallel, lies behind this face along its outward normal, and overlaps it when both are projected into this face's plane (ties go to the lower index). It is advisory: absent for non-planar faces and when nothing qualifies. `exact` traces each face's outer wire and tests the two outlines for positive-area overlap, so a candidate that only touches the face's range, or sits in the missing corner of an L-shaped face, is rejected; holes are ignored. If an outline cannot be traced as one closed loop, that pair falls back to the bounding-box test, `oppositeFace.method` reads `bbox`, and the report gains a top-level `warnings` array (omitted when empty) naming how many reported hits the bbox test decided. Edge entries (#119) also carry `endpoints` (`[start, end]`, every edge kind) plus a unit `direction` for LINE edges, and `circleCenter`/`radius`/`axis`/`startAngle`/`endAngle` (radians, measured from the circle's own xAxis) for CIRCULAR edges. Vertex entries (SecondMouseAU/OCCTMCP#316) carry `position`, `[x, y, z]`: the vertex's point, in model units and the same coordinates as a face's `center` and an edge's `endpoints` (a negative zero is written as `0`, as `center` does). Before that a vertex row was `{id, index}` and nothing else. A read by `index` or `indices` returns the same row, `position` included. Face entries whose `surfaceType` is `cylinder` or `sphere` (#249) also carry `radius`; a cylinder adds a unit `axis` direction and `axisPoint`, a point on that axis, and a sphere adds `sphereCenter` (a sphere has no `axis`). Both are absent on every other surface type, and the same fields appear on the `select_topology` and `get_selection` anchors. Returns an empty array when no entities match the filter.

**Units**: every coordinate and length in a result (`center`, `circleCenter`, `endpoints`, `axisPoint`, `sphereCenter`, `radius`, `oppositeFace.distance`) is in the model unit, and `area` in its square; `startAngle` and `endAngle` are radians. The unit is millimetres for a body that came from STEP and otherwise the unit the body was made or read in; nothing is converted or labelled (see [Units](core.md#units)). The `minArea` and `maxArea` bounds are compared with `area` as it is, so they are in the same squared unit.

**Example**

```json
// tool call arguments: faces of at least 300 square units, the bound written as an integer
{ "bodyId": "bracket", "entity": "face", "filter": { "minArea": 300 }, "limit": 10 }
```
```json
// example result: 2 faces matched, on a body that has 6 (total counts the body, matched the filter)
{
  "entity": "face",
  "results": [
    { "id": "face[0]", "index": 0, "surfaceType": "plane", "area": 400.0, "center": [0.0, 0.0, 10.0], "normal": [0.0, 0.0, 1.0] },
    { "id": "face[2]", "index": 2, "surfaceType": "plane", "area": 400.0, "center": [0.0, 0.0, -10.0], "normal": [0.0, 0.0, -1.0] }
  ],
  "total": 6,
  "matched": 2,
  "truncated": false
}
```

```json
// tool call arguments: two faces by index, in this order
{ "bodyId": "bracket", "entity": "face", "indices": [2, 0] }
```

```json
// tool call arguments: one vertex by index, with its position
{ "bodyId": "cylinder", "entity": "vertex", "index": 1 }
```
```json
// example result: a cylinder of radius 10 and height 20 has two vertices, the seam's end points
{
  "entity": "vertex",
  "results": [
    { "id": "vertex[1]", "index": 1, "position": [10.0, 0.0, 20.0] }
  ],
  "total": 2,
  "matched": 1,
  "truncated": false
}
```

**Notes**: The returned IDs can be passed directly to [`select_topology`](selection.md#select_topology) to mint a `selectionId` for use in remap and annotation workflows.

---

## `measure_distance`

Minimum distance between two scene bodies, or between two sub-shapes of them. Returns ≈0 if the shapes overlap or touch.

**Server:** Swift + Node. The sub-shape parameters `from` and `to` (#249) are Swift only.

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `fromBodyId` | string | with no `from` | First body. With a `face[N]` / `edge[N]` `from`, the body those labels refer to. |
| `toBodyId` | string | with no `to` | Second body. With a `face[N]` / `edge[N]` `to`, the body those labels refer to; defaults to `from`'s body. |
| `from` | string | no | Sub-shape to measure from (#249): a `selectionId` (`sel:<bodyId>#face[N]`, from `select_topology` or `get_selection`) or a `face[N]` / `edge[N]` reference. |
| `to` | string | no | Sub-shape to measure to, same forms as `from`. |
| `computeContacts` | boolean | no | Also return up to 32 contact pairs (closest point pairs). |

**Returns**: JSON object with `minDistance` (minimum gap in model units), `contacts` and, for a pair of planar faces, `isParallel`. `contacts` is empty unless `computeContacts` is true, in which case it holds up to 32 pairs, each with `fromPoint`, `toPoint` and `distance`. A sub-shape measurement returns the same shape.

`isParallel` is present only when both ends are single planar faces; a body that is itself one planar face (a sheet body) counts. It is `true` when their normals are parallel or antiparallel within 1e-4 radians (0.0057 degrees, OCCTSwift's own default for `Face.isParallel`), so two faces on the same plane count as parallel, and `false` otherwise. For anything else (any other whole body, an edge, a vertex, or a face whose surface is not classed as a plane, such as a cylinder side or a flat face stored as a B-spline surface) the key is absent: parallelism is not defined there, so `false` would say something the tool cannot know. The same rule holds with `computeContacts` on or off, since it depends on the two shapes and not on the contact pairs. Before SecondMouseAU/OCCTMCP#297 the field was the literal `false` for every pair.

The Node server's `measure_distance` passes `occtkit`'s `measure-distance` result through unchanged, so it follows the `occtkit` installed. From OCCTSwiftScripts 1.7.4 it takes `fromRef` and `toRef` as `face[N]`, `edge[N]`, `vertex[N]` or `point:x,y,z`, refuses any other, and reports `isParallel` as above. An older `occtkit` measures the whole body for any ref but `point:`, and before 1.7.3 writes `isParallel: false` without computing it.

**Units**: `minDistance`, the contact points and each contact `distance` are in model units: millimetres for a body that came from STEP, otherwise the unit the body was made or read in. Nothing is converted or labelled (see [Units](core.md#units)).

A `face[N]` / `edge[N]` reference uses the `query_topology` labels, which are `Shape.faces()` / `Shape.edges()` order. A `selectionId` instead embeds a BRepGraph node index, and resolves through the body's retained graph; never hand-build one from a `face[N]` label. Vertices are measured through `selectionId` only. A `from` or `to` left out measures that side's whole body, and a reference that does not resolve is an error, never a silent whole-body measurement.

**Example**

```json
// tool call arguments
{ "fromBodyId": "shaft", "toBodyId": "bearing", "computeContacts": true }
```
```json
// example result: two whole bodies, so no isParallel
{
  "minDistance": 0.05,
  "contacts": [
    { "fromPoint": [12.5, 0.0, 30.0], "toPoint": [12.55, 0.0, 30.0], "distance": 0.05 }
  ]
}
```

Two faces of one body (#249):

```json
{ "fromBodyId": "bracket", "from": "face[0]", "to": "face[2]" }
```
```json
// example result: opposite faces of a slab, normals (0, 0, -1) and (0, 0, 1)
{ "minDistance": 67.5, "isParallel": true, "contacts": [] }
```

**Notes**: This is the **minimum gap** metric, not surface deviation. For comparing a reconstruction against a reference mesh use [`measure_deviation`](#measure_deviation) instead. A result of ≈0 means bodies are touching or penetrating; it does not indicate the amount of overlap.

---

## `measure_deviation`

Signed, spatially-resolved surface deviation between two scene bodies, the primary metric for certifying a reconstruction against its source mesh. As of #62 the report is a full vector (not just a min gap), with an optional per-station sweep along an axis.

**Server:** Swift + Node

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `fromBodyId` | string | yes | Source body (e.g. the reconstruction). |
| `toBodyId` | string | yes | Reference body (e.g. the input mesh). |
| `deflection` | number | no | Mesh linear deflection in model units. Smaller = finer tessellation = tighter bound. Default: 0.5% of the from-body bbox diagonal. |
| `maxSamples` | integer (≥1) | no | Max source surface samples per direction (stride-subsampled). Default 20000. |
| `sectionAxis` | number[3] | no | `[x,y,z]` axis to bin the forward samples along. With `sections`, adds a per-station `signedMean` sweep. |
| `sections` | integer (2 to 10000) | no | Number of along-axis bins for the per-section sweep. Requires `sectionAxis`. Omit for no sweep. |
| `signMode` | string | no | `robust` (default) or `nearest`; see [Which way is out?](#which-way-is-out-signmode). |

**Returns**: JSON object:
- `fromToTo` / `toToFrom`: directed deviation each way: `{ max, rms, mean, p95, signedMean, signedMin, signedMax, worstPoint, samples, signedSamples, ambiguousSamples, ambiguousFraction }`. `signedMean ≠ 0` reveals a systematic proud(+) / shy(−) bias a Hausdorff hides; `fromToTo` catches over-extension, `toToFrom` under-coverage. The signed trio is **`null`** when no sample had a trustworthy sign (`signedSamples: 0`): read that as *unavailable*, never as *no bias*.
- `symmetricHausdorff`: the single worst-case **nearest-surface** distance in either direction. Unaffected by `signMode`.
- `signMode`: which correspondence rule ran.
- `sections` (optional): when `sectionAxis`+`sections` given, an array of `{ offset, signedMean, rms, samples }` per station; a near-constant non-zero `signedMean` across stations is the systematic section-error fingerprint. Sign-ambiguous samples are excluded from a station's figures but still define the axis span, so `offset` always measures from the body's minimum projection.

All distances are in model units. Sign convention: **+ proud** (from outside the reference), **− shy**.

**Example**

```json
// tool call arguments
{ "fromBodyId": "recon", "toBodyId": "source_mesh", "deflection": 0.1, "sectionAxis": [0,0,1], "sections": 6 }
```
```json
// example result (abridged)
{
  "fromToTo": { "max": 0.18, "rms": 0.06, "mean": 0.04, "p95": 0.15, "signedMean": -0.03, "signedMin": -0.18, "signedMax": 0.05, "worstPoint": [42.1, 7.3, 0.0], "samples": 17230, "signedSamples": 17230, "ambiguousSamples": 0, "ambiguousFraction": 0.0 },
  "toToFrom": { "max": 0.22, "rms": 0.08, "mean": 0.05, "p95": 0.19, "signedMean": 0.02, "signedMin": -0.06, "signedMax": 0.22, "worstPoint": [41.9, 7.1, 0.0], "samples": 17230, "signedSamples": 17230, "ambiguousSamples": 0, "ambiguousFraction": 0.0 },
  "symmetricHausdorff": 0.22,
  "signMode": "robust",
  "sections": [ { "offset": 5.0, "signedMean": -0.03, "rms": 0.05, "samples": 2900 } ]
}
```

**Notes**: Unlike [`measure_distance`](#measure_distance) (minimum gap, ≈0 for overlapping bodies), this samples each body's tessellated surface. Fidelity scales with `deflection`. Import the reference mesh with [`import_file`](io.md#import_file)`(format: "stl")` or load an invalid in-progress reconstruction with [`read_brep`](io.md#read_brep)`(allowInvalid: true)` before calling.

---

## `measure_vertex_fit`

Exact per-vertex distance table from `fromBodyId`'s own vertices to `toBodyId`'s real BRep geometry (#118). Every scene body is stored as BRep (an STL import is a facet shell, one planar face per triangle), so `fromBodyId`'s own vertices ARE its mesh corner points; each is measured via exact BRepExtrema (no re-tessellation), with the nearest entity kind on `toBodyId` classified per vertex. Swift-only.

**Server:** Swift

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `fromBodyId` | string | yes | Body whose own vertices are measured (typically a mesh/STL import). Must differ from `toBodyId`. |
| `toBodyId` | string | yes | Body each vertex is measured against (typically a BRep solid, e.g. a reconstruction). |
| `maxVertices` | integer (≥1) | no | Cap on vertices measured (stride-subsampled if `fromBodyId` has more). Default 2000. |
| `worstN` | integer (≥0) | no | Worst-N vertices (by distance, largest-first) included in the response. Default 20. |
| `includeAllVertices` | boolean | no | Return every sampled vertex's entry, not just the worst-N. Default false. |

**Returns**: JSON object: `vertexCount` (total vertices on `fromBodyId`), `sampledCount`, `stride`, `mean`/`rms`/`max`/`p95` (all sampled distances), `worst` (array of `{ index, point, distance, nearestKind }`, largest-first), `vertices` (same shape, every sampled entry, only when `includeAllVertices: true`), and `warnings`.

**Example**

```json
// tool call arguments
{ "fromBodyId": "scan_mesh", "toBodyId": "recon", "worstN": 5 }
```
```json
// example result (abridged)
{
  "vertexCount": 812, "sampledCount": 812, "stride": 1,
  "mean": 0.021, "rms": 0.034, "max": 0.211, "p95": 0.098,
  "worst": [
    { "index": 403, "point": [12.4, -3.1, 8.0], "distance": 0.211, "nearestKind": "edge" }
  ],
  "warnings": []
}
```

**Notes**: the instrument neither [`measure_distance`](#measure_distance) (body-to-body, capped at 32 pairs), [`measure_deviation`](#measure_deviation) (mesh-to-mesh, approximate re-tessellation, no raw per-vertex table), nor `find_correspondences` (only matches topological vertices, a handful on a typical solid) provides. Entity INDEX (which specific face/edge) isn't resolved, only the kind (vertex/edge/face): resolving the index would multiply the per-vertex BRepExtrema cost by the target's face/edge count for a "nice to have." The tool spends its second (expensive) BRepExtrema call only on entries that reach the response, not every sampled vertex.

---

## `deviation_histogram`

Signed point-to-surface deviation *distribution* between two bodies, the statistical companion to `measure_deviation`, with an optional histogram PNG (#62). Swift-only.

**Server:** Swift

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `fromBodyId` | string | yes | Candidate body. |
| `referenceBodyId` | string | yes | Reference body. |
| `deflection` | number | no | Mesh linear deflection. Default 0.5% of the from-body bbox diagonal. |
| `bins` | integer (1 to 10000) | no | Histogram bucket count. Default 40. 1 is raised to 2. |
| `maxSamples` | integer (≥1) | no | Max from-surface vertices sampled (stride-subsampled). Default 50000. |
| `tolerance` | number | no | If set, the report includes `withinTolerance` (fraction of samples within `tolerance` of the nearest reference surface). |
| `signMode` | string | no | `robust` (default) or `nearest`; see [Which way is out?](#which-way-is-out-signmode). |
| `outputPath` | string | no | Write a histogram PNG here. Omit for numbers only. |

**Returns**: `{ mean, std, median, p95, signedMin, signedMax, maxAbs, withinTolerance?, buckets: [{ lo, hi, count }], samples, signedSamples, ambiguousSamples, ambiguousFraction, signMode }`. Sign convention: + proud, − shy.

The distribution (`mean` / `std` / `median` / `signedMin` / `signedMax` / `buckets`) is built from sign-reliable samples only, because one flipped sign plants a mirror hump at −d and reads as exactly the bimodal systematic error this tool exists to spot. They come back **`null`** (and `buckets` empty, and no PNG) when nothing had a trustworthy sign. `p95` / `maxAbs` / `withinTolerance` are magnitudes to the **nearest** surface and keep every sample, so `maxAbs` can be *smaller* than `|signedMin|` against an open thin-walled reference; see below.

---

## Which way is out? (`signMode`)

`measure_deviation`, `deviation_histogram` and [`signed_deviation_heatmap`](mesh-visualization.md#signed_deviation_heatmap) share one signed-distance engine, so they share a `signMode` knob.

A deviation's **sign** depends on which reference triangle a sample is judged against, and against an **open, thin-walled** reference (a raw scan / STL skin) the nearest one is often the wrong one. A candidate flank sitting 4.5 mm inside a 2 mm wall is only 2.5 mm from that wall's *inner* surface, so that surface wins on proximity and, its outward normal facing the cavity, reports **+2.5 proud for a part that is 4.5 shy**. Wrong side, wrong magnitude, and nothing ties, so no coin-flip check catches it ([#72](https://github.com/SecondMouseAU/OCCTMCP/issues/72)).

| mode | behaviour |
|------|-----------|
| `robust` *(default, v1.17.0+)* | Rejects reference triangles whose outward normal opposes the sample's own before the nearest survivor wins, recovering both the side and the magnitude. Samples with no compatible surface in reach are reported `ambiguous` and withheld from the signed statistics rather than guessed. |
| `nearest` | The nearest triangle wins, whatever it is: the pre-v1.17 rule. Correct against a watertight / single-surface reference. |

**Two families of number, and `signMode` moves only one:**

| family | measures to | moved by `signMode`? |
|--------|-------------|:--------------------:|
| `max` / `rms` / `mean` / `p95` / `worstPoint` / `symmetricHausdorff` / `maxAbs` / `withinTolerance` | the **nearest** reference surface | no, same meaning as pre-v1.17 |
| `signedMean` / `signedMin` / `signedMax` / `sections` / histogram buckets / heatmap colours | the surface the sample **corresponds to** | yes |

Against a watertight reference these are the same surface and the two families agree. Against an open thin-walled one they diverge on purpose: `max: 2.5` next to `signedMin: -4.5` says the nearest reference geometry is an inner wall 2.5 away while the skin that flank belongs to is 4.5 above it. Both true. **A gap between them is itself the tell that the reference is thin-walled.**

An `ambiguousFraction` near 1.0 means the reference's winding is likely inverted relative to the sampled body; the signed figures then come back `null` rather than a zero that would read as *perfectly centred*.

---

## `cross_section_compare`

Slice **both** bodies at N stations across their shared axis-extent overlap and compare the 2D profiles, the highest-leverage detector of a reconstruction whose cross-section is the wrong shape everywhere yet whose 3D mean looks fine (#61, #66, #70). Swift-only.

**Server:** Swift

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `fromBodyId` | string | yes | Candidate body (e.g. the reconstruction). |
| `referenceBodyId` | string | yes | Reference body (e.g. the source mesh). |
| `axis` | number[3] | yes | `[x,y,z]` section sweep axis (e.g. the carbody longitudinal axis). |
| `stations` | integer (1 to 10000) | no | Number of evenly-spaced cut planes across the shared overlap. Default 12. |
| `through` | number[3] | no | A point the axis passes through. Default: from-body bbox centre. |
| `deflection` | number | no | Mesh linear deflection. Default 0.5% of the from-body bbox diagonal. |
| `outerEnvelope` | boolean | no | Compare against the reference's **outer boundary per angular direction** (default `true`) so inner window-return / frame paths of a thin-wall or scanned part don't pollute the metric. `false` = raw point-to-main-loop. |
| `outputDir` | string | no | Directory for per-station overlay PNGs. Omit for numbers only. |
| `imagePrefix` | string | no | Filename prefix for station PNGs. Default `"section"`. |

**Returns**: a report with `overlap` (`[lo,hi]` shared axis extent), `referenceMode` (`"envelope"` | `"profile"`), `meanSignedAcrossSections`, `maxAbsSignedSection`, `worstStation` / `worstAxisCoord`, `warnings[]`, and a `sections[]` array. Each section carries `station`, `axisCoord` (**world** position along the axis), `offset` (overlap-relative), `signedMean` / `rms` / `maxAbs`, `centroidOffset`, `areaRatio`, `shapeL2` (pose-invariant shape scalar, defined for open profiles too), `fromContours` / `referenceContours` / `fromOpenPaths` / `referenceOpenPaths`, `openProfile`, `registrationSmell`, and `imagePath`.

**Notes**: Handles open-shell references (raw scan / STL skin) whose sections are open arcs. `registrationSmell` flags a station that sliced only one body (mis-registration / differing extents). Pair with [`import_file`](io.md#import_file)`(format: "stl")` to get the reference mesh into the scene.

---

## `symmetric_difference_volume`

The two ONE-SIDED volumes between a candidate and a reference body, and their sum: the direct geometric fidelity figure a mean/RMS surface deviation can hide via cancellation (a part undersized in one place and oversized in another reads *better* on a mean). `boolean_op` cannot produce a true symmetric-difference solid against a mesh-only, possibly non-watertight reference (empirically: `subtract` fails both directions on a real STL reference); this instead classifies sample points against both bodies via `OCCTSwiftMesh.Mesh.windingNumber(at:)`, the generalized winding number, which stays a well-defined real number on open/self-intersecting meshes rather than the undefined result a parity/ray test gives ([#122](https://github.com/SecondMouseAU/OCCTMCP/issues/122)). Swift-only.

**Server:** Swift

**Parameters**

| name | type | required | description |
|------|:----:|:--------:|-------------|
| `fromBodyId` | string | yes | Candidate body (e.g. the reconstruction). |
| `referenceBodyId` | string | yes | Reference body (e.g. the source mesh); may be a non-watertight mesh. |
| `deflection` | number | no | Mesh linear deflection. Default 0.5% of the from-body bbox diagonal. |
| `maxSamples` | integer (1 to 1000000) | no | Monte Carlo sample points (deterministic Halton low-discrepancy sequence) tested against both meshes. Default 300. |

**Returns:** `{ samples, ambiguousSamples, ambiguousFraction, boundingBoxVolumeMm3, fromVolumeMm3, referenceVolumeMm3, intersectionVolumeMm3, unionVolumeMm3, fromOnlyVolumeMm3, referenceOnlyVolumeMm3, symmetricDifferenceVolumeMm3, symmetricDifferenceFraction, estimatedStdErrMm3, fromExactVolumeMm3, referenceExactVolumeMm3, fromWatertight, referenceWatertight, reliable, warnings }`.

- `fromOnlyVolumeMm3`: excess / over-build material (inside the candidate, not the reference).
- `referenceOnlyVolumeMm3`: missing / under-build material (inside the reference, not the candidate).
- `symmetricDifferenceVolumeMm3`: the sum of the two; `symmetricDifferenceFraction` is that divided by the union volume (1 minus IoU: 0 = identical, 1 = disjoint), `null` when the union itself sampled to ~0.
- `estimatedStdErrMm3`: Monte Carlo standard error on `symmetricDifferenceVolumeMm3`. A measured value under ~2x this is noise-dominated at the current `maxSamples`, not necessarily a well-registered pair; raise `maxSamples` to resolve it.
- `fromExactVolumeMm3` / `referenceExactVolumeMm3`: exact BREP mass-properties volume where computable, reported as a cross-check only (silently unreliable for a non-closed shape, which is exactly the reference-body case this tool exists to handle).
- `reliable`: `false` when `ambiguousFraction` exceeds 15% (the winding-number classification itself was too uncertain at this sample count), or when a body's sampled volume disagrees with its own exact BREP volume by more than sampling noise can explain.

**Example**

```json
// tool call arguments
{ "fromBodyId": "recon", "referenceBodyId": "source_mesh", "maxSamples": 2000 }
```
```json
// example result (abridged)
{
  "fromVolumeMm3": 58900.3, "referenceVolumeMm3": 58750.1,
  "fromOnlyVolumeMm3": 210.4, "referenceOnlyVolumeMm3": 60.2,
  "symmetricDifferenceVolumeMm3": 270.6, "symmetricDifferenceFraction": 0.0046,
  "estimatedStdErrMm3": 38.1, "reliable": true, "warnings": []
}
```

**Notes:** Cost is `O(fromTriangles + referenceTriangles)` per sample point, so total cost scales with `maxSamples × (fromTriangles + referenceTriangles)`: `windingNumber` has no spatial acceleration upstream (fine at the diagnostic sample counts this tool targets, not fine at the 5-digit `maxSamples` values `measure_deviation` defaults to). Keep `maxSamples` modest for scan-scale meshes; raise it only when `estimatedStdErrMm3` says the current sample count can't resolve the difference you're looking for. Classification is orientation-agnostic (a point classifies as inside when the winding number is close to *any* nonzero integer, not specifically +1), so an inverted-winding reference still reports correctly without a separate orientation pre-pass. `fromVolumeMm3`/`referenceVolumeMm3` are each estimated from their OWN body's confidently-classified samples only, independent of the other body's mesh quality; the joint figures (`intersectionVolumeMm3`, `fromOnlyVolumeMm3`, `referenceOnlyVolumeMm3`, `symmetricDifferenceVolumeMm3`) need both bodies confident at the same sample point and extrapolate from that jointly-confident subset when some samples are ambiguous.

---

## `recognize_features`

Detect pockets and holes via OCCTSwift's Attributed Adjacency Graph (AAG) heuristics.

**Server:** Swift + Node

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `bodyId` | string | yes | Body to analyse. |
| `kinds` | string[] (enum) | no | Feature kinds to detect: `pocket`, `hole`. Default: both. |

**Returns**: JSON object with a `features` array. Each entry includes the feature `kind`, the face indices that make up the feature, and geometric properties (e.g. diameter for holes, depth for pockets).

**Example**

```json
// tool call arguments
{ "bodyId": "flange", "kinds": ["hole"] }
```
```json
// example result
{
  "features": [
    { "kind": "hole", "faces": ["face[4]", "face[5]"], "diameter": 6.0, "depth": 12.0 },
    { "kind": "hole", "faces": ["face[8]", "face[9]"], "diameter": 6.0, "depth": 12.0 }
  ]
}
```

**Notes**: For the full graph-level feature recognition pipeline (B-Rep graph output, `featureNodeIds`) see [`feature_recognize`](topology-graph.md#feature_recognize) in the Topology graph family. This tool returns a lightweight per-body feature list; `feature_recognize` writes a labelled `TopologyGraph` for downstream reconstruction use.

---

## `inspect_assembly`

Walk an XCAF assembly hierarchy and return the component tree with transforms.

**Server:** Swift + Node

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `bodyId` | string | no | Scene body. The tool reads the body's own file, and the file's extension decides the answer: a `.step` / `.stp` body gives the full tree, a `.brep` body a single node. Not together with `inputPath`. |
| `inputPath` | string | no | Absolute path to a STEP (`.step`, `.stp`), XBF (`.xbf`) or BREP (`.brep`) file. Any other extension is an error. |
| `depth` | integer (≥0) | no | Maximum tree depth to traverse. Default: unlimited. |

Give one of `bodyId` and `inputPath`. A call with both is refused by both servers, whatever they
hold, and reads neither (SecondMouseAU/OCCTMCP#373); before this `inputPath` was used and `bodyId`
dropped without a word.

**Returns**: JSON assembly tree: each node has `name`, `shape` (if a leaf), `transform` (4×4 matrix), and a `children` array. A `.brep` file, whether named by `inputPath` or by the file of a `bodyId`, returns a single-node tree, because a BREP carries no XCAF metadata. A `.step` / `.stp` file, named either way, returns the full tree: a STEP assembly body is not a single-node answer, and a large assembly's tree is large (a 95-part assembly measured about 60 KB in SecondMouseAU/OCCTMCP#299), so pass `depth` to cut it. The counts (`totalComponents` and the rest) count the nodes the walk reached, so a `depth` cut lowers them.

**Example**

```json
// tool call arguments
{ "inputPath": "/Users/me/Downloads/assembly.step", "depth": 3 }
```
```json
// example result
{
  "name": "Assembly",
  "transform": [[1,0,0,0],[0,1,0,0],[0,0,1,0],[0,0,0,1]],
  "children": [
    { "name": "BaseFrame", "shape": "BaseFrame", "transform": [[1,0,0,0],[0,1,0,0],[0,0,1,0],[0,0,0,1]], "children": [] },
    { "name": "Lid", "shape": "Lid", "transform": [[1,0,0,50],[0,1,0,0],[0,0,1,0],[0,0,0,1]], "children": [] }
  ]
}
```

**Notes**: Pass `inputPath` or a `bodyId` whose file is STEP to get the full multi-level component tree from a STEP/XBF file. IGES is not read: the Swift server and `occtkit inspect-assembly` both refuse it as an unsupported extension. A body whose file is STEP exists only when a host registers one (`import_file` and `occtkit import` write BREP bodies, one per solid), so to see the tree of an imported assembly pass the original STEP file as `inputPath`. An `.xbf` input (for example the output of [`set_assembly_metadata`](io.md#set_assembly_metadata)) is read with the OCAF reader; an empty, non-OCAF or unreadable `.xbf` returns an error. Use [`import_file`](io.md#import_file) first if you want the assembly bodies added to the scene.
