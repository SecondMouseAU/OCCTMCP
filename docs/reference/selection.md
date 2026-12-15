---
title: Selection & remap
parent: Tool Reference
nav_order: 6
---

# Selection & remap

These tools let an LLM pick faces, edges, or vertices on scene bodies and carry those picks forward
across mutations, transforms, and pattern instances. All eight tools are **Swift only**: the Node
server does not expose them.

`get_selection`/`highlight_selection` (#189/#190) are a distinct pair within this family: instead of
picking topology in this server's own scene, they bridge to a *live viewport host* process (e.g.
ACADStudio) reading/writing sidecar files in the resolved output directory, per the wire format in
[`SecondMouseAU/OCCTSwiftInteraction#17`](https://github.com/SecondMouseAU/OCCTSwiftInteraction/issues/17).
No host implements the writer/watcher side yet as of this writing; both tools are host-agnostic by
construction and degrade to an explicit `noHost`/`timeout` result rather than hanging when nothing is
listening.

## Tools

- [`select_topology`](#select_topology) · [`remap_selection`](#remap_selection) · [`find_correspondences`](#find_correspondences) · [`select_by_feature`](#select_by_feature) · [`list_selections`](#list_selections) · [`clear_selections`](#clear_selections) · [`get_selection`](#get_selection) · [`highlight_selection`](#highlight_selection)

---

## `select_topology`

Pick faces, edges, or vertices on a scene body matching optional filter criteria. Mints and
registers server-tracked `selectionId`s in the format `sel:<bodyId>#<kind>[<idx>]`.

**Server:** Swift only

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `bodyId` | string | yes | Body to select topology on. |
| `kind` | string (`"body"` \| `"face"` \| `"edge"` \| `"vertex"`) | yes | Topological entity type to select. |
| `filter` | object | no | face: `surfaceType`, `minArea`, `maxArea`, `normalDirection`, `normalTolerance` (a tolerance on `|cos θ - 1|` between the face normal and `normalDirection`, default 0.01, not degrees). edge: `curveType`, `minLength`, `maxLength`. A vertex or a body takes no key. A key for another kind of entity is an error naming the key and the entity (`` `filter.minLength` does not apply to a face. A face takes ... ``), and any key is one on a vertex or a body, unless the value is `null` (SecondMouseAU/OCCTMCP#326); before that it was ignored. [`query_topology`](introspection.md#query_topology) takes the same eight keys, read and applied by the same code (SecondMouseAU/OCCTMCP#312). `minArea`, `maxArea`, `minLength`, `maxLength` and `normalTolerance` take a whole number (`50000`) or a decimal (`50000.5`); a value of any other type (a string, a boolean, an array, an object) is an error naming the field (`` `filter.minArea` must be a number ``), never a bound that is dropped (SecondMouseAU/OCCTMCP#296), and so is a `normalDirection` that is not an array of three finite numbers or is all zero, and a `surfaceType` or `curveType` that is not a string. `null` reads as no bound. A key that is none of the eight is an error naming it and listing them, so a misspelt `minlength` is not read as no bound. A negative `normalTolerance`, and a `normalTolerance` with no `normalDirection` to apply to, are errors too. A face whose normal cannot be evaluated does not match a `normalDirection` (before SecondMouseAU/OCCTMCP#312 it was kept). A range with its minimum above its maximum keeps nothing, and `matched` says `0`. A `filter` that is not an object (a string, a number, a boolean, an array) is an error naming `filter` (SecondMouseAU/OCCTMCP#313), never read as no filter. |
| `limit` | integer (≥ 1) | no | Maximum number of entities to return. A `limit` that is not a whole number of at least 1 (`"1"`, `1.5`, `0`, `-1`) is an error naming `limit`, never read as no limit (SecondMouseAU/OCCTMCP#313); before that a string or a fraction was ignored and a negative number stopped the server with a Swift runtime trap. |

**Returns:** An object `{ selections, total, matched, truncated }`. `selections` is the array of
`selectionId` strings plus an anchor snapshot (centroid, kind, index) for each matched entity.
`total` is the number of entities the tool examined on the body (every face, edge or vertex of
that kind, or 1 for `body`), counted before `filter` and `limit` apply: it does not shrink when
the filter matches fewer, so it is not a match count (SecondMouseAU/OCCTMCP#296). `matched`
(SecondMouseAU/OCCTMCP#315) is the match count: how many entities passed the filter, counted before
`limit` applies, so with no filter it equals `total` (`1` for `body`), and when `truncated` is true it
is the size of the whole match. `selections` holds the matches, up to `limit`, and `truncated` is
true when `matched` is more than the rows it holds. The registry retains these until `clear_selections` is called or the session
ends. Edge anchors (#119) also carry `endpoints` (`[start, end]`, every edge kind) plus a unit
`direction` for LINE edges, and `circleCenter`/`radius`/`axis`/`startAngle`/`endAngle` (radians,
measured from the circle's own xAxis) for CIRCULAR edges.
Face anchors (#249) for a `cylinder` or `sphere` surface carry `radius`, plus `axis` and `axisPoint`
(a point on the axis) for a cylinder or `sphereCenter` for a sphere; `get_selection` anchors carry the same.

**Units:** an anchor's `area` is in the square of the model unit. Its `center`, `circleCenter`,
`endpoints`, `axisPoint`, `sphereCenter`, `radius` and `length` are in the model unit itself, and
`startAngle` and `endAngle` are radians. The unit is millimetres for a body that came from STEP and
otherwise the unit the body was made or read in. Nothing is converted or labelled (see
[Units](core.md#units)). The `minArea`, `maxArea`, `minLength` and `maxLength` bounds are compared
with `area` and `length` as they are, so they are in the same unit.

**Example**

```json
// tool call arguments
{ "bodyId": "part", "kind": "face", "filter": { "surfaceType": "plane", "normalDirection": [0, 0, 1], "normalTolerance": 0.01 }, "limit": 1 }
```
```json
// example result: 1 face matched, on a body that has 6 (total counts the body, matched the filter)
{
  "selections": [
    {
      "selectionId": "sel:part#face[2]",
      "bodyId": "part",
      "kind": "face",
      "anchorIndex": 2,
      "anchor": { "center": [0.0, 0.0, 10.0], "normal": [0.0, 0.0, 1.0], "area": 400.0, "surfaceType": "plane" }
    }
  ],
  "total": 6,
  "matched": 1,
  "truncated": false
}
```

**Notes:** `selectionId`s produced here can be passed directly to `add_dimension`,
`remap_selection`, and `find_correspondences`. Use `list_selections` to review all live picks.

---

## `remap_selection`

Remap one or more `selectionId`s to their post-mutation equivalents on the same body. Uses
history-backed resolution (exact, zero-distance) for tools that record topology history
(`transform_body`, `heal_shape`, `boolean_op`, `apply_feature`); falls back to a
closest-centroid heuristic for all other mutations. `heal_shape` resolves via real per-subshape
history (OCCTSwift v1.13.0) rather than a topology-count heuristic. `select_topology` mints a
durable GraphUID per pick in addition to its `selectionId`; `remap_selection` tries that GraphUID
first, then the recorded history graph, then the centroid heuristic.

A body mutated twice in a row by history-bearing tools (e.g. `apply_feature` called twice)
correctly chains the connecting history across both mutations; the second mutation absorbs into
the same retained graph as the first, not a fresh disposable one.

A tool that leaves a body as it was leaves that body's `selectionId`s on its own faces and edges:
`boolean_op` with the inputs kept, and `apply_feature` or `heal_shape` into a new `outputBodyId`.
Use [`find_correspondences`](#find_correspondences) to find the matching entity on another body.

**Server:** Swift only

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `selectionIds` | string[] | yes | One or more `selectionId`s to remap. |
| `toleranceMmFraction` | number | no | Fraction of body bbox diagonal to use as the match tolerance. Default `0.01`. |

**Returns:** For each input `selectionId`: zero or more new `selectionId`s plus a `fate` string
(`"preserved"` \| `"approximate"` \| `"lost"`). Fate is `"preserved"` when history confirms an
exact match, `"approximate"` for centroid-heuristic matches, `"lost"` when no post-mutation
entity falls within the tolerance.

**Example**

```json
// tool call arguments
{ "selectionIds": ["sel:part#face[2]"] }
```
```json
// example result
{
  "remapped": [
    {
      "input": "sel:part#face[2]",
      "outputs": ["sel:part#face[2]"],
      "fate": "preserved",
      "confidenceMm": 0.0
    }
  ]
}
```

**Notes:** This tool handles the *within-body* case only. To carry a pick from a source body
onto a mirrored or patterned copy, use `find_correspondences`.

---

## `find_correspondences`

Map `selectionId`s from a source body onto a target body that is a known transform of the source
(typically a `mirror_or_pattern` output). Applies an optional explicit transform to each source
anchor centroid, then nearest-neighbour searches among the target's topology.

**Server:** Swift only

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `sourceSelectionIds` | string[] | yes | `selectionId`s minted on the source body. |
| `targetBodyId` | string | yes | Body ID of the transformed copy to map onto. |
| `toleranceMmFraction` | number | no | Fraction of target bbox diagonal to use as the match tolerance. Default `0.01`. |
| `transform` | object | no | Transform applied to source anchors before nearest-neighbour search. Exactly one of `translate` / `mirror` / `rotate` / `compound` per object. See sub-fields below. |

**`transform` sub-fields**

| name | type | description |
|------|------|-------------|
| `kind` | string (`"translate"` \| `"mirror"` \| `"rotate"` \| `"compound"`) | Required discriminator. |
| `offset` | number[3] | `translate`: `[dx, dy, dz]`. |
| `planeOrigin` | number[3] | `mirror`: a point on the mirror plane. |
| `planeNormal` | number[3] | `mirror`: plane normal (normalised internally). |
| `axisOrigin` | number[3] | `rotate`: a point on the rotation axis. |
| `axisDirection` | number[3] | `rotate`: axis direction (any length). |
| `angleDeg` | number | `rotate`: angle in degrees, right-hand rule about `axisDirection`. |
| `steps` | object[] | `compound`: array of nested transform objects applied in order. |

**Returns:** For each source `selectionId`: one target `selectionId` (or `null`) plus
`confidenceMm` and `fate` (`"matched"` \| `"lost"`).

When `transform` is omitted, resolution falls back to provenance metadata recorded by
`mirror_or_pattern` (stored in `provenance.json`), then to bbox-translation inference, and
finally to an identity fallback. The response includes a `transformSource` field indicating which
path resolved (`"explicit"` \| `"provenance"` \| `"bbox-inference"` \| `"identity-fallback"`).

The response also includes a `warnings` array. It is populated whenever `transform` is omitted and
`sourceSelectionIds` cannot be correlated to a single source body for the provenance/bbox-inference
fallbacks to run against: the ids span more than one body, the array is empty, or every id fails to
parse as a `selectionId`. In each of those cases both fallbacks are skipped and `transformSource`
reports `"identity-fallback"`. The Swift server also warns `Provenance not consulted: ...` when
`provenance.json` exists and cannot be read: the call still answers, from the bbox inference, and
the file is left as it is ([#383](https://github.com/SecondMouseAU/OCCTMCP/issues/383)).

**Example**

```json
// tool call arguments
{
  "sourceSelectionIds": ["sel:part#face[2]"],
  "targetBodyId": "part_mirror",
  "transform": {
    "kind": "mirror",
    "planeOrigin": [0, 0, 0],
    "planeNormal": [1, 0, 0]
  }
}
```
```json
// example result
{
  "transformSource": "explicit",
  "correspondences": [
    {
      "source": "sel:part#face[2]",
      "target": "sel:part_mirror#face[5]",
      "confidenceMm": 0.0,
      "fate": "matched"
    }
  ]
}
```

**Notes:** For within-body remapping after a mutation, use `remap_selection` instead. Linear and
circular pattern outputs produce N copies; provenance is not written for them, so supply an
explicit `transform` or rely on bbox-translation inference.

---

## `select_by_feature`

Run AAG feature recognition on a body and register a `selectionId` for each detected hole or
pocket, without requiring a prior `query_topology` call.

**Server:** Swift only

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `bodyId` | string | yes | Body to recognise features on. |
| `kinds` | Array of `"pocket"` \| `"hole"` | no | Feature kinds to detect. Defaults to both when omitted. |

**Returns:** Array of `selectionId`s (one per detected feature instance) plus metadata
(kind, representative face indices). The picks are registered in the `SelectionRegistry` and
can be forwarded directly to `add_dimension`.

**Units:** each pick's anchor `detail` carries `area` in the square of the model unit and `center` in
the model unit, on the face the feature was found on. The unit is millimetres for a body that came
from STEP and otherwise the unit the body was made or read in. Nothing is converted or labelled (see
[Units](core.md#units)).

**Example**

```json
// tool call arguments
{ "bodyId": "bracket", "kinds": ["hole"] }
```
```json
// example result
{
  "selections": [
    { "selectionId": "sel:bracket#face[4]", "featureKind": "hole" },
    { "selectionId": "sel:bracket#face[7]", "featureKind": "hole" }
  ]
}
```

**Drives:** AAG feature recognition (same engine as `recognize_features`).

---

## `list_selections`

Return every active `selectionId` held in the `SelectionRegistry` together with its anchor
metadata. A cheap introspection call, useful when the session context no longer holds the
original pick results.

Scoped to anchor-based selections (`select_topology`, `select_by_feature`, `remap_selection`,
`find_correspondences`); `pick_surface_point` results have no `TopologyAnchor` (a free surface
point isn't a face/edge/vertex pick) and don't appear here, even though they're live in the
registry. See `clear_selections` below: its `cleared` count does include them.

**Server:** Swift only

No parameters.

**Returns:** Array of entries, each with `selectionId`, `bodyId`, `kind`, `index`, and
`centroid`. Returns an empty array when the registry is clear.

**Example**

```json
// tool call arguments
{}
```
```json
// example result
{
  "selections": [
    {
      "selectionId": "sel:part#face[2]",
      "bodyId": "part",
      "kind": "face",
      "index": 2,
      "centroid": [0.0, 0.0, 10.0]
    }
  ]
}
```

---

## `clear_selections`

Drop every `selectionId` from the `SelectionRegistry`. Any existing `selectionId` strings
become invalid after this call.

**Server:** Swift only

No parameters.

**Returns:** `{ "cleared": <count> }`: the number of entries removed, counting both anchor-based
selections and point-snapshot-only picks (`pick_surface_point`), which is everything `clear()` actually
discards, not just the anchor-scoped subset `list_selections` enumerates ([#150](https://github.com/SecondMouseAU/OCCTMCP/issues/150)).

**Example**

```json
// tool call arguments
{}
```
```json
// example result
{ "cleared": 3 }
```

---

## `get_selection`

Read a live viewport host's current selection from `<output_dir>/selection.json` + `host.lock`, per
the wire format in `SecondMouseAU/OCCTSwiftInteraction#17`.

**Server:** Swift only

No parameters.

**Returns:** A three-state result: `state: "noHost"` (`selections: null`, meaning no viewport host is
running at all) vs `state: "hostRunning"` with `selections: []` (host live, nothing picked) or
`selections: [...]` (host live, N items picked). Never collapses those into one boolean/empty-array
reading. Each resolved selection carries `selectionId`, `bodyId`, `kind`, `index`, the host's own
`uid` (passed through as-is), an `anchor` snapshot (area/bounds/centroid for a face, length/curveType/
endpoints for an edge, position for a vertex, resolved the same way `select_topology` resolves a
match), or an `error` string when that one entry couldn't be resolved (bad `bodyId`, out-of-range
`index`) without failing the rest of the response. A host that's running but whose `selection.json` is
missing or malformed (a torn read) is reported as an explicit tool error, never swallowed into an
empty selection list.

A pick on a 2D drawing entity (SecondMouseAU/OCCTMCP#277), written by a host with a drawings pane
as `kind: "drawing-entity"`, is returned as itself and is not resolved against the scene. Its row
carries only `bodyId` (the drawing case the host holds, not a scene body), `kind`, `entity` and
`entityType`: no `selectionId` (there is no scene geometry to compose with `remap_selection` or
`measure_distance`), no `anchor`, no `index`, no `uid`. `entity` is the entity's DXF identity as one
string, passed through exactly as the host wrote it: the handle where the file has one, else the
section and position (`ENTITIES:12`), preceded by the references of a block expansion it came
through, outermost first, joined with `/` (`8E/31`). It is the same identity the drawing read tools
report as `via`, then `handle` (or `locator` when the file has none), so a caller finds the entity
again by matching those. `entityType` is the DXF record type and is advisory: it is absent when the
host did not send one, or sent one that is not a string. A drawing-entity entry with no `entity`, a
`null` one, one that is not a string, or one that is empty or only whitespace names no entity, so that
row gets an `error` and the rest of the response is unaffected. A drawing-entity entry may also leave
out `index` and `uid`, or give ones of the wrong type, since the kind has neither, and so may an
entry of a kind this server does not know; a model entry still needs its `index`, and a file without
it is reported as malformed. An unusable `entity` is not echoed on the error row. Model and drawing
picks can share one `selection.json`; the rows keep the file's order and count.

Any other kind this server does not know is still a per-entry `error`, never a failed call, so a kind
added later does not break the read. It is reported as an unknown kind whether or not its `bodyId`
is in the scene, and its row carries only `bodyId`, `kind` and `error`. `highlight_selection` takes
only the model kinds (`body`, `face`, `edge`, `vertex`): highlighting a drawing entity is not part
of this bridge.

**Units:** an `anchor` is the same snapshot `select_topology` returns, so its `area` is in the square
of the model unit and its `center`, `endpoints`, `radius` and `length` are in the model unit itself,
the unit being millimetres for a body that came from STEP and otherwise the unit the body was made or
read in (see [Units](core.md#units)). A `drawing-entity` pick is not resolved against the scene and
carries no such number.

**Example**

```json
// tool call arguments
{}
```
```json
// example result
{
  "state": "hostRunning",
  "revision": 4,
  "updatedAt": "2026-08-21T00:00:00Z",
  "selections": [
    {
      "selectionId": "sel:part#face[2]",
      "bodyId": "part",
      "kind": "face",
      "index": 2,
      "uid": "host-graphuid-string",
      "anchor": { "center": [0.0, 0.0, 10.0], "area": 314.15, "surfaceType": "plane" }
    },
    {
      "bodyId": "6575N383",
      "kind": "drawing-entity",
      "entity": "8E/31",
      "entityType": "DIMENSION"
    }
  ]
}
```

**Notes:** The resulting `selectionId`s compose with `remap_selection`/`find_correspondences`/
`add_dimension`/`measure_distance` exactly like ones `select_topology` minted itself. The host's
`uid` is an opaque string from its own process-local `BRepGraph.GraphUID` and is never treated as a
uid this server's own registry could resolve.

---

## `highlight_selection`

Ask a live viewport host to highlight one sub-shape, by writing
`<output_dir>/highlight_requests/<id>.json` and polling
`<output_dir>/highlight_requests/handled/<id>.json` for the host's real outcome.

**Server:** Swift only

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `bodyId` | string | yes | Body the highlighted sub-shape belongs to. |
| `kind` | string (`"body"` \| `"face"` \| `"edge"` \| `"vertex"`) | yes | Topological entity type. |
| `index` | integer (≥ 0) | yes | Entity index (host-scoped; not validated against this server's own scene). |
| `scheme` | string (`"replace"` \| `"add"` \| `"remove"` \| `"xor"`) | yes | Mirrors `OCCTSwiftAIS.SelectionScheme`. Applies to the attention slot unless `target` is `"selection"`. Under attention, `replace`/`add` set the marker, `remove` clears it if it matches, `xor` toggles it; the slot holds one entity at a time. With `target: "selection"`, `replace` discards the human's current selection; use `add`, `remove` or `xor` to keep it (#197). |
| `target` | string (`"attention"` \| `"selection"`) | no | What gets marked. Default `"attention"`: the agent's own marker, leaving the human's selection and `selection.json` alone. `"selection"` changes the human's selection. `kind: "body"` is rejected client-side under attention (no whole-body marker); pass `target: "selection"`. A request with a non-blank `question` always lands in the selection, whatever `target` says. Always written into the request file. |
| `question` | string | no | Optional natural-language context for the host to show alongside the highlight. A question with a visible character is written exactly as sent (not trimmed). An empty or blank question (see below) counts as no question: it is dropped, not written, and the request is checked and written as one without it, so under `target: "attention"` a `label` is validated and written and `kind: "body"` is refused. |
| `label` | string | no | Short text naming what the attention marker points at, 1 to 80 characters and not blank (a longer or blank label is an error naming the limit and the length received; nothing is written). Written as `label` in the request only under `target: "attention"`; under `"selection"` it is ignored. Omitted from the request when not supplied. Hosts on OCCTSwiftInteraction 3.0.0-beta.4 or later show it beside the marker (SecondMouseAU/OCCTSwiftInteraction#35); an older host ignores the extra key. It is also ignored when a non-blank `question` is given, because such a request always selects. |
| `timeoutSeconds` | number | no | How long to poll `handled/<id>.json` before returning `outcome: "timeout"`. Default `5.0`. |

**Returns:** `{ "id": <string or null>, "outcome": <string>, "reason": <string or null> }`. `outcome`
is the host's own `"applied"`/`"rejected"`/`"superseded"` (read from its `handled/<id>.json`), or
`"timeout"` if nothing answers within the deadline, plus `target` (where an applied request landed) when the host reports it, or `"noHost"` (with `id: null`, no request
written) if no viewport host is running at all.

It also repeats the request it wrote (SecondMouseAU/OCCTMCP#299), so a caller can see what was asked
without keeping its own record: `bodyId`, `kind`, `index` and `scheme` exactly as sent, and `label`
when the request carried one. The `label` is the one that was written, not the one that was sent: it
is absent under `target: "selection"` and when a non-blank `question` made the request select,
because the request carries no label then. `scheme` is there because an applied `remove` clears the
attention marker instead of showing anything. All five are absent for `noHost`, where no request was
written, and every other outcome (`timeout`, `error`, `cancelled` as well as the host's own) carries
them. An argument error (an unknown `kind`, `scheme` or `target`, a blank `label`, a failed write) is
a plain-text error result with no outcome, and repeats nothing. Fields are only added; `id`, `outcome`, `reason` and `target` read as before.

These are the request, not a read of the viewport: no tool reads the attention marker back
(`get_selection` reads the human's selection from `selection.json`), so `applied` with these
fields confirms what the host was asked to show and that it said it did, not what is on screen.

**Example**

```json
// tool call arguments
{ "bodyId": "part", "kind": "face", "index": 2, "scheme": "replace" }
```
```json
// example result
{ "id": "3f9b1c2a-...", "outcome": "applied", "target": "attention", "bodyId": "part", "kind": "face", "index": 2, "scheme": "replace" }
```

**Notes:** `kind`/`scheme` are validated against their closed wire-format enums before anything is
written; a malformed request is never written. `bodyId`/`index` are written through UNVALIDATED
against the live scene (this tool has no other access to check them). A bad reference still writes
the request and comes back as the host's own `rejected` outcome through the same poll, not a
client-side pre-check. `id` is generated by this tool, never supplied by the caller.

**Blank text (SecondMouseAU/OCCTMCP#293).** The viewport host reads a `question` or a `label` that
draws nothing as no text (SecondMouseAU/OCCTSwiftInteraction#62 and SecondMouseAU/OCCTSwiftInteraction#54), and this tool applies the
same rule to both through one helper, so the two sides agree. Text is blank when it is empty or
every Unicode scalar is `White_Space`, a control character (general category Cc), a
`Default_Ignorable_Code_Point` (such as U+3164 HANGUL FILLER or U+200D ZERO WIDTH JOINER), or one
of U+2800 BRAILLE PATTERN BLANK, U+FFF9 to U+FFFB, U+FFFC, U+16FE4 and U+1D159. One scalar with a
visible character makes the text visible, wherever it sits. A blank `question` is dropped (nil,
the empty string and a blank one all mean no question); a blank `label` is refused with an error
saying it must not be empty or blank. A `question` with a visible character is written exactly as sent. If the host still
drops a question it reads as blank, an `applied` answer carries `reason: "question dropped: it has
no visible character"`, and the result passes `reason` through.
