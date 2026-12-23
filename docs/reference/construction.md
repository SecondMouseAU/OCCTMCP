---
title: Construction
parent: Tool Reference
nav_order: 4
---

# Construction

These tools mutate scene bodies by applying features, spatial transforms, boolean set operations, and mirror/pattern operations. Reach for them when you need to modify existing geometry rather than author it from scratch: feature application and booleans both record topology history so [`remap_selection`](selection.md#remap_selection) can carry `selectionId`s across the mutation.

Each one writes its change to the scene as it is when it finishes, so a change made while it ran is
kept, and a source that has gone or an id that has been taken is an error: see
[Changes made while a tool runs](core.md#changes-made-while-a-tool-runs).

## Tools

- [`apply_feature`](#apply_feature) · [`transform_body`](#transform_body) · [`boolean_op`](#boolean_op) · [`mirror_or_pattern`](#mirror_or_pattern)

---

## `apply_feature`

Apply a single parametric feature (hole, fillet, chamfer, extrude, revolve, thread, or boolean) to a scene body via OCCTSwift's `FeatureReconstructor`.

**Server:** Swift + Node

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `bodyId` | string | yes | ID of the target body in the scene. |
| `feature` | object | yes | FeatureSpec object with a `kind` discriminator. See OCCTSwift/Sources/OCCTSwift/FeatureReconstructor.swift for the schema. |
| `outputBodyId` | string | no | If provided, the result is added as a new body under this ID; otherwise the source body is replaced in place. An empty string is [refused](README.md). |

**Returns**: A report with `outputPath`, `inPlace`, `bodyId`, `outputBodyId`, `fulfilled`, `skipped` and `annotations`. `fulfilled` names the feature's `id`, or `@feature` for one sent without an `id`. A feature that cannot be applied is an error that says why, and the body and the scene are left as they were; an unknown `kind` is an error that lists the kinds. A point or direction of the wrong length or type (`axis_point` with two numbers, a profile point with three) is an error that names the field. So is a field the `kind` needs that is left out or sent as `null` (`` `feature.diameter` is required for kind "hole". ``), and a number or string of another type (`` `feature.radius` must be a number, got a string. ``). With several such fields, one is named per call.

**Example**

```json
// tool call arguments: fillet every edge of "block" with radius 2 mm, in place
{
  "bodyId": "block",
  "feature": { "kind": "fillet", "radius": 2.0 }
}
```
```json
// example result
{ "bodyId": "block", "inPlace": true, "outputPath": "…/block.brep" }
```

**Notes**: The `feature` object is a FeatureSpec keyed by a `kind` discriminator. The decoded kinds and their fields (note **snake_case** keys; this is the JSON the reconstructor decodes, not the Swift labels):

| `kind` | fields |
|--------|--------|
| `fillet` | `radius` (blends **all** edges) |
| `chamfer` | `distance` (chamfers **all** edges) |
| `hole` | `axis_point` `[x,y,z]`, `axis_direction` `[x,y,z]`, `diameter`, `depth` (optional) |
| `thread` | `hole_ref`, `thread_spec` (e.g. `"M5x0.8"`), `length` (optional). It is recorded as an annotation and changes no geometry. |
| `extrude` | `profile_points_2d` `[[x,y],…]`, `plane_origin`, `plane_normal`, `length` |
| `revolve` | `profile_points_2d`, `axis_origin`, `axis_direction`, `angle_deg` (optional, default 360) |
| `boolean` | `op` (`union`/`subtract`/`intersect`), `left`, `right`. The only shape `apply_feature` holds to name here is `@input`, the body itself; to combine two bodies use [`boolean_op`](#boolean_op). |

`apply_feature` in place records per-feature topology history (via `BuildResult.histories[id]`), so [`remap_selection`](selection.md#remap_selection) can map the body's `selectionId`s across the edit. Into a new `outputBodyId` the source body is unchanged, and its `selectionId`s stay on its own faces and edges, and the new body takes the source's name, colour, roughness and metallic as they are when it is written ([Changes made while a tool runs](core.md#changes-made-while-a-tool-runs)). Accepts `brep` bodies only: it writes BREP and copies the body's `format` onto the result, so a body of any other format is refused with `This tool edits brep bodies only` and left untouched (see [Body formats](core.md#body-formats-and-supplying-a-bodys-shape)).

**Drives**: `OCCTSwift.FeatureReconstructor`; `occtkit reconstruct` (Node).

---

## `transform_body`

Apply translate, rotate, and/or uniform scale to a scene body.

**Server:** Swift + Node

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `bodyId` | string | yes | ID of the body to transform. |
| `translate` | number[3] | no | Translation vector `[dx, dy, dz]` in mm. |
| `rotateAxisAngle` | number[4] | no | Axis-angle rotation `[axisX, axisY, axisZ, radians]`. |
| `rotateEulerXyz` | number[3] | no | Euler rotation `[rx, ry, rz]` in radians applied X→Y→Z. |
| `scale` | number | no | Uniform scale factor, about the origin, applied after `translate` and the rotations. Swift server: not `0` and not infinite or NaN (an error that names `scale`); a negative number scales by its magnitude and also reflects the body through the origin. |
| `inPlace` | boolean | no | If true, replaces the body in place (the default when `outputBodyId` is omitted). `false` needs an `outputBodyId`. |
| `outputBodyId` | string | no | If provided, the transformed result is added as a new body; the original is kept. Does not go with `inPlace: true`. Not empty. |

`inPlace` and `outputBodyId` both say where the result goes. In both servers:

| `inPlace` | `outputBodyId` | Answer |
|-----------|----------------|--------|
| left out | left out | The source body is replaced. |
| left out | an id | A new body is added; the source is kept. |
| `true` | left out | The source body is replaced. |
| `true` | an id | Refused, and nothing is written (SecondMouseAU/OCCTMCP#366). To replace the source, leave `outputBodyId` out; to keep it, leave `inPlace` out or send `false`. Before this the source was replaced and no body of that id was made. |
| `false` | left out | Refused, and nothing is written. |
| `false` | an id | A new body is added; the source is kept. |
| left out or `true` | `""` | Refused as an empty id, and nothing is written (SecondMouseAU/OCCTMCP#373). Before this the Swift server added a body whose id was `""` when `inPlace` was left out, and replaced the source when it was `true`; the Node server replaced the source. |
| `false` | `""` | Refused as `false` with `outputBodyId` left out is. |

A new body's `outputBodyId` must be one the scene does not have, so the source's own id is refused.
A new body takes the source's name, colour, roughness and metallic as they are when it is written, not
as they were when the call began ([#386](https://github.com/SecondMouseAU/OCCTMCP/issues/386)).

**Returns**: Updated scene manifest reflecting the moved/scaled body.

**Example**

```json
// tool call arguments: move "bracket" 50 mm along Z and rotate 90° around Z
{
  "bodyId": "bracket",
  "translate": [0, 0, 50],
  "rotateAxisAngle": [0, 0, 1, 1.5708],
  "outputBodyId": "bracket_placed"
}
```
```json
// example result
{
  "bodies": [
    { "id": "bracket", "name": "Bracket" },
    { "id": "bracket_placed", "name": "Bracket (placed)" }
  ]
}
```

**Notes**: Multiple transform parameters may be combined in a single call; they are composed in the order translate → rotateAxisAngle → rotateEulerXyz → scale. What a bad `scale` answers on the Swift server (SecondMouseAU/OCCTMCP#314), measured against OCCTSwift 4.0.0, where `Shape.scaled(by:)` does not refuse a zero or NaN factor itself and answers nil for some bodies (a cylinder) and an invalid shape for others (a box, a sphere):

| `scale` | Answer |
|---------|--------|
| `0` (or `-0`) | An error: `` `scale` must not be 0 ``, with the reason. Nothing is written. |
| `NaN`, `Infinity`, `-Infinity` | An error that names `scale` (`` `scale` must be a number `` from the argument reader). A JSON request cannot carry one, since `1e999` fails to decode, so this is reached only by a caller that builds the number in process. Nothing is written. |
| a negative number | Accepted. The body is scaled by the magnitude and reflected through the origin: `-2` on a box spanning x 95 to 105 gives x -210 to -190, a valid solid of 8 times the volume. |
| a positive number so far from 1 that the kernel's result is an invalid shape | An error that names `scale` and says the kernel reports the result as an invalid shape (only when the body was valid before the scale: one that was already invalid keeps `Failed to write BREP: Shape is invalid or empty`). `1e-15` does this for a box, a cylinder and a sphere of radius 10, and `1e200` does it for the sphere; `1e-9` does it for the cylinder and the sphere but not for a 10 x 20 x 30 box. Nothing is written. |
| a number so large the kernel returns no shape (`1e150` on a box, `1e20` on a cylinder) | An error that starts `Scale failed` and names the `scale`. |
| any other positive number | Applied, however small the result. The kernel keeps a 10 x 20 x 30 box valid at `1e-9`, which is a box 1e-8 x 2e-8 x 3e-8 across, below its own linear tolerance of 1e-7, and the tool does not second-guess it: `scale` times the body's size is not a rule the measurements above support, because the box survives at a size where the cylinder does not. |

The Node server has none of this. It wraps `occtkit transform`, which passes the factor to the same `Shape.scaled(by:)` and, going by the source of OCCTSwiftScripts 1.7.1 (not run), answers a zero scale with `occtkit transform failed.` and `scale failed` for a body the kernel answers nil for, or with `Failed to write BREP at <path>: Shape is invalid or empty` for one it does not. It is the same kernel call, so a negative scale is scaled and reflected the same way.

`transform_body` is a rigid/similarity transform and preserves topology 1-to-1, so [`remap_selection`](selection.md#remap_selection) resolves any `selectionId` on the original via the implicit identity path (no history record is written). Accepts `brep` bodies only: it writes BREP and copies the body's `format` onto the result, so a body of any other format is refused with `This tool edits brep bodies only` and left untouched (see [Body formats](core.md#body-formats-and-supplying-a-bodys-shape)).

**Drives**: `OCCTSwift.Shape.transformed`; `occtkit transform` (Node).

---

## `boolean_op`

Boolean set operation (union / subtract / intersect / split) between two scene bodies. The result is always added as a new body.

**Server:** Swift + Node

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `op` | string | yes | Operation: `"union"`, `"subtract"`, `"intersect"`, or `"split"`. |
| `aBodyId` | string | yes | ID of the first (base) body. |
| `bBodyId` | string | yes | ID of the second (tool) body. |
| `outputBodyId` | string | no | ID for the result body. Defaults to `<op>-<aBodyId>-<bBodyId>`, which is held to the [rule for an id](README.md) too: one that is more than 200 bytes, or holds a `/`, is refused before the scene is read and nothing is written, with the argument to give. An id the scene already has is refused before the work, except an input's id when `removeInputs` is true. So is an empty string. |
| `removeInputs` | boolean | no | If true, removes `aBodyId` and `bBodyId` from the scene after the operation, so the result may take the id of either (SecondMouseAU/OCCTMCP#364), and drops the records each input leaves in `provenance.json`, `zones.json` and `annotations.json` (below). |

**Returns**: Updated scene manifest. Errors from OCCT (non-manifold inputs, no intersection, etc.) are returned as an error string.

**Example**

```json
// tool call arguments: subtract a hole body from a plate
{
  "op": "subtract",
  "aBodyId": "plate",
  "bBodyId": "hole",
  "outputBodyId": "plate_drilled",
  "removeInputs": true
}
```
```json
// example result
{
  "bodies": [
    { "id": "plate_drilled", "name": "plate_drilled" }
  ]
}
```

**Notes**: A call that is refused changes nothing and leaves no BREP file behind. With `removeInputs`
the call is refused when an input's file changed while it ran: see
[Changes made while a tool runs](core.md#changes-made-while-a-tool-runs). An input's file that is not
inside the scene directory is not deleted, and the answer names it (`a file of a removed input`), as
`remove_body` does ([#391](https://github.com/SecondMouseAU/OCCTMCP/issues/391)).

With `removeInputs` both servers also drop what each removed input leaves in the sidecars, by the rule
of [`remove_body`](scene-mutation.md#remove_body) and in the same words
([#399](https://github.com/SecondMouseAU/OCCTMCP/issues/399)): the record kept under its id in
`provenance.json`, its zones in `zones.json`, and the dimensions with an anchor on it in
`annotations.json`, each file changed once under its own lock. A record of another body made from an
input stays, as do the primitives. An input whose id the result takes is not gone: the id names the
result, as after an edit in place (the topology history continues under it, below), so its records
stay and only the other input's go. They may no longer fit the result, which a boolean changes more
than a transform: a zone's `meshSignature` is checked by a sweep, but a dimension keeps the value and
anchor points it was measured with; remove one with
[`remove_scene_annotation`](annotations.md#remove_scene_annotation), or give the result another id. This happens once the manifest has changed: a call that is refused,
or that fails in the kernel or at the write, leaves every record as it was, and so does a call without
`removeInputs`. A file that cannot be read is left as it is, and the answer ends
`Warning: failed to update <name>.json: ...` for each, the inputs being removed all the same. As
after `remove_body`, the records of an id that another call has given to a new body before the
cleanup runs stay ([#404](https://github.com/SecondMouseAU/OCCTMCP/issues/404)).

[`remap_selection`](selection.md#remap_selection) looks a `selectionId` up under the body id it was made on. An input that stays in the scene is unchanged, so a selection on it resolves to its own face or edge and never to the result's. With `removeInputs` a selection on an input is `lost` unless the result takes that input's id. Then the topology history `boolean_op` records (via OCCTSwift `*WithFullHistory` variants) carries the selection onto the result, including after a union of disjoint bodies, where the kernel records no history because nothing changed. To find the face of a new result that matches one on a kept input, use [`find_correspondences`](selection.md#find_correspondences).

Accepts `brep` bodies only: it writes BREP and copies the body's `format` onto the result, so a body of any other format is refused with `This tool edits brep bodies only` and left untouched (see [Body formats](core.md#body-formats-and-supplying-a-bodys-shape)).

**Drives**: `OCCTSwift.Shape` boolean operators (`+`, `-`, `&`, `split`); `occtkit boolean` (Node).

---

## `mirror_or_pattern`

Mirror a body through a plane, or create a linear or circular pattern. The Swift server adds a single (possibly compound) new body to the scene; the Node server adds one body per instance.

**Server:** Swift + Node

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `bodyId` | string | yes | ID of the source body to mirror or copy. |
| `kind` | string | yes | Pattern type: `"mirror"`, `"linear"`, or `"circular"`. |
| `params` | object | yes | Kind-specific parameters. Mirror: `planeNormal` (required), `planeOrigin` (optional). Linear: `direction`, `spacing`, `count`. Circular: `axisOrigin`, `axisDirection`, `totalCount`, `totalAngle` (optional, radians; omitted is a full circle, divided equally). A partial `totalAngle` steps the copies in `totalCount - 1` equal steps, so the last copy lands at that angle; before OCCTSwift 4.0.0 it stopped one step short. On the Swift server `count` and `totalCount` are whole numbers from 1 to 10000. |
| `outputBodyId` | string | no | ID for the result, `<kind>-<bodyId>` when left out; not empty, and [usable as a file name](README.md), which the id made from the body's is held to as well (refused before the scene is read, naming this argument). An id the scene has is refused before the work, and in the Node server every instance id (`<outputBodyId>-0` to `<outputBodyId>-<count - 1>`), not only the first. The Swift server adds one body of this id. The Node server adds one body per instance and numbers them from it: `<outputBodyId>-0`, `<outputBodyId>-1`, so a mirror is `<outputBodyId>-0` there. |
| `outputBodyIdPrefix` | string | no | The Node server's name for `outputBodyId` before both servers took the same one. Both servers still accept it as the same argument; sending both is an error unless they are equal. |

**Returns**: Updated scene manifest with the new pattern body added. The new body is named `<kind> <source name>` and takes the source's colour, roughness and metallic as they are when it is written ([#386](https://github.com/SecondMouseAU/OCCTMCP/issues/386)). For mirrors, the mirror plane is written to `provenance.json` in the output directory so [`find_correspondences`](selection.md#find_correspondences) can recover the transform automatically. The write to `provenance.json` is best effort, since the body is already in the scene: a `provenance.json` that cannot be read is left as it is and the result ends `Warning: failed to write provenance.json: ...`.

**Example**

```json
// tool call arguments: mirror "fin" through the XZ plane (Y=0)
{
  "bodyId": "fin",
  "kind": "mirror",
  "params": {
    "planeNormal": [0, 1, 0],
    "planeOrigin": [0, 0, 0]
  },
  "outputBodyId": "fin_mirrored"
}
```
```json
// example result
{
  "bodies": [
    { "id": "fin", "name": "Fin" },
    { "id": "fin_mirrored", "name": "fin_mirrored" }
  ]
}
```

**Notes**: `mirror_or_pattern` produces new bodies rather than mutating in place, so [`remap_selection`](selection.md#remap_selection) does not apply across source → copy. Use [`find_correspondences`](selection.md#find_correspondences) instead: for mirrors it reads the provenance transform automatically; for linear/circular patterns supply the instance transform explicitly (provenance is not written for multi-copy patterns). Accepts `brep` bodies only: it writes BREP and copies the body's `format` onto the result, so a body of any other format is refused with `This tool edits brep bodies only` and left untouched (see [Body formats](core.md#body-formats-and-supplying-a-bodys-shape)).