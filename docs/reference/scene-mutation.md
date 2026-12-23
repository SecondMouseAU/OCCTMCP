---
title: Scene mutation
parent: Tool Reference
nav_order: 2
---

# Scene mutation

These tools reshape the live scene manifest (adding, removing, renaming, recolouring, and comparing
bodies) without re-running a script. Every write triggers an automatic viewport reload via
`ScriptWatcher`.

In both servers the four tools here that change the scene do so under `manifest.lock`, on the manifest
as it is then, so calls that overlap, and two servers on one output directory, keep each other's
changes. A call that cannot get the lock within 30 seconds changes nothing and says so. The Node server
writes without the lock on a system with no `flock(1)`.

## Tools

- [`remove_body`](#remove_body) · [`clear_scene`](#clear_scene) · [`rename_body`](#rename_body) · [`set_appearance`](#set_appearance) · [`compare_versions`](#compare_versions)

---

## `remove_body`

Delete a single body from the scene by id. Re-emits the manifest and removes the body's BREP file
from the output directory, unless another body names that file too, in which case it is kept.
`clear_scene` and `boolean_op` with `removeInputs` delete files by the same rule. A file that is not
inside the scene directory, or is one the scene keeps, is never deleted, whatever the manifest says
(`"file": "../x.brep"`), and nor is one that the system will not let go.

**Server:** Swift + Node

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `bodyId` | string | yes | The id of the body to remove. |

**Returns**: Confirmation text, or an error if the body id is not found in the manifest. Both
servers then drop what the body leaves in the sidecars of the output directory
([#393](https://github.com/SecondMouseAU/OCCTMCP/issues/393),
[#395](https://github.com/SecondMouseAU/OCCTMCP/issues/395)), by one rule:

| File | Dropped | Kept |
|------|---------|------|
| `provenance.json` | the record kept under the body's id | the record of a body that was made from it, which is that body's |
| `zones.json` | every zone of the body | the zones of other bodies |
| `annotations.json` | every dimension with an anchor on the body: `sel:<bodyId>#...` or `pick:<bodyId>#...` | the other dimensions, and every primitive: a primitive belongs to no body, and [`remove_scene_annotation`](annotations.md#remove_scene_annotation) removes it. A dimension anchored on a point that `pick_surface_point` was given an explicit `id` for stays too: that id names no body, and the server does not record which body the point was picked on (see [`add_dimension`](annotations.md#add_dimension) for why, and what a fix would cost) |

Each file is changed under its own lock (`provenance.lock`, `zones.lock`, `annotations.lock`, shared
with the Swift server), a file that is not there is not made, and a file is written only when a
record goes. That is best effort, since the body is already gone: a file that is there and cannot
be read is left as it is, byte for byte, the other files are cleaned all the same, and the text
ends `Warning: failed to update <name>.json: ...` for each file that was not cleaned. The viewport
reloads on the manifest, not on these files. [`boolean_op`](construction.md#boolean_op) with
`removeInputs` and an [`execute_script`](core.md#execute_script) run that replaces the scene take
bodies out by the same rule ([#399](https://github.com/SecondMouseAU/OCCTMCP/issues/399),
[#403](https://github.com/SecondMouseAU/OCCTMCP/issues/403)).

The manifest's lock is let go before the first of these locks is taken, so another call can add a
body under the id that was just freed, with records of its own, before the cleanup runs. The cleanup
therefore reads the manifest again once it holds each file's lock, and leaves the records of an id
the scene has by then: they are that body's
([#404](https://github.com/SecondMouseAU/OCCTMCP/issues/404)). What is left over is the other order:
when the cleanup runs after the new body is in the manifest, what the removed body left stays under
the id and reads as the new body's, until a tool writes that body's own records over it
(`segment_mesh_zones` replaces a body's zones) or the body is removed. Nothing of a body that is in
the scene is lost.
A file of the body that stayed is named after the confirmation, before these warnings, in both servers, as
`Could not remove ../x.brep, a file of a removed body: it is not inside the scene directory, so it was left
alone.` or with the system's reason, such as `Permission denied`
([#391](https://github.com/SecondMouseAU/OCCTMCP/issues/391)).

**Example**

```json
// tool call arguments
{ "bodyId": "bracket" }
```
```json
// example result
{ "removed": "bracket" }
```

---

## `clear_scene`

Remove every body from the current scene. Optionally preserves the `compare_versions` history ring
buffer so diffs against earlier states remain available after the reset.

**Server:** Swift + Node

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `keepHistory` | boolean | no | If true, keep the compare_versions history ring. Default false. |

**Returns**: Confirmation text listing how many bodies were removed. Both servers then drop what
the bodies leave in the sidecars, by the rule of [`remove_body`](#remove_body) applied to every body
([#393](https://github.com/SecondMouseAU/OCCTMCP/issues/393),
[#395](https://github.com/SecondMouseAU/OCCTMCP/issues/395)): `provenance.json` is deleted, `zones.json`
keeps no zone, `annotations.json` keeps no dimension and every primitive. A body another call added
before the cleanup ran keeps its records, as after `remove_body`
([#404](https://github.com/SecondMouseAU/OCCTMCP/issues/404)): `provenance.json` then stays, with the
records of the bodies the scene has, and a dimension stays when every anchor of it is on such a body.
A file that cannot be read is
left as it is and the text ends `Warning: failed to clear <name>.json: ...` for each such file, as
`remove_body`'s does. What cannot be read is what the Swift server's decoders refuse. The Node server
checks each record for the fields a decoder needs and their types, not what is inside them (a zone's
`fit`, a primitive's `params`), so it can edit a file the Swift server would refuse for something
deeper; it writes back what it read, so it loses nothing it does not understand. Each file that stayed is named after the confirmation, before these warnings, in the same way as for
`remove_body` ([#391](https://github.com/SecondMouseAU/OCCTMCP/issues/391)).

**Example**

```json
// tool call arguments
{ "keepHistory": true }
```
```json
// example result
{ "cleared": 3 }
```

---

## `rename_body`

Change a body's id in the scene manifest, in its `bodies` and in the `sourceBodyId` of each graph made
from the body, and move what the sidecars hold under the old id to the new one. Fails if the new id is
already in use.

**Server:** Swift + Node

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `bodyId` | string | yes | Current id of the body to rename. |
| `newBodyId` | string | yes | The replacement id. Must not already exist in the scene, and must not be empty. |

**Returns**: Confirmation text, or an error if `bodyId` is not found or `newBodyId` is taken. In the
write that renames the body, both servers give each entry of the manifest's `graphs` whose
`sourceBodyId` is the old id the new one, so a graph still names the body it was built from
([#402](https://github.com/SecondMouseAU/OCCTMCP/issues/402)); a graph's own `id`, `file` and `stats`
are kept, and so is a graph of another body or of none. Both servers then move the records of the body
in the sidecars of the output directory, by one rule
([#400](https://github.com/SecondMouseAU/OCCTMCP/issues/400)):

| File | Moved | Left as it is |
|------|-------|---------------|
| `provenance.json` | the record kept under the old id is kept under the new one, and the `sourceBodyId` of every record made from the body says the new id | the other records |
| `zones.json` | every zone of the body takes the new `bodyId`, and the new `zoneId` where it is the id a segmentation mints, `zone:<bodyId>#<index>` (`list_zones` for the new id finds them, and `zone_continuity_sweep` takes `zone:<newBodyId>#<index>`); a `zoneId` of another shape is kept | the zones of other bodies |
| `annotations.json` | the id in every anchor on the body: `sel:<old>#face[0]` becomes `sel:<new>#face[0]`, and `pick:<old>#<tag>` becomes `pick:<new>#<tag>` | the other dimensions, every primitive, and a dimension's `id`, `value`, `label` and `anchorPoints` |

A record already under the new id belongs to a body that is gone (the rename is refused while the id
is in use), so it is dropped first: the body has the records it had, or none, and two zones never
share an id. Each file is changed under its own lock (`provenance.lock`, `zones.lock`,
`annotations.lock`, shared with the Swift server), a file that is not there is not made, and a file
is written only when a record changes. That is best effort, since the body is already renamed: a file
that is there and cannot be read is left as it is, byte for byte, the other files are changed all the
same, and the text ends `Warning: failed to update <name>.json: ...` for each file that was not. A
rename that is refused changes none of them, and no graph.

The sidecars are changed after the manifest's lock is let go, so each file is left as it is when the
scene, read again under that file's lock, holds the old id again
([#404](https://github.com/SecondMouseAU/OCCTMCP/issues/404)): another call has added a body under
it, and the records under it may be that body's. A body that has been renamed again or removed by
then still has its records moved to the new id, where the cleanup of that later call finds them. One
window is left: a record another call writes for the new id after the manifest has it and before the
file is changed is taken for one a gone body left, and dropped.

What a rename does not move: a `selectionId` the caller holds (`sel:<old>#face[0]`) still goes stale,
as it did, and the Swift server keeps the body's topology history under the new id; a body that
`segment_mesh_zones` registered for a zone (`<bodyId>_zone<n>`) is another body and keeps its id.

**Example**

```json
// tool call arguments
{ "bodyId": "part", "newBodyId": "housing" }
```
```json
// example result
{ "renamed": { "from": "part", "to": "housing" } }
```

---

## `set_appearance`

Update colour, opacity, roughness, metallic, or display name for a scene body without re-running a
script. The viewport reloads automatically.

**Server:** Swift + Node

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `bodyId` | string | yes | Id of the body whose appearance to update. |
| `color` | number[] | no | RGBA or RGB array (0–1 per channel). |
| `opacity` | number | no | Sets colour alpha (0–1). Leaves RGB unchanged. |
| `roughness` | number | no | PBR roughness (0–1). |
| `metallic` | number | no | PBR metallic factor (0–1). |
| `name` | string | no | Display name shown in the viewport body list. |

**Returns**: Confirmation text with the updated appearance values, or an error if the body is not
found.

**Example**

```json
// tool call arguments
{ "bodyId": "housing", "color": [0.8, 0.2, 0.1], "opacity": 0.7, "name": "Housing (translucent)" }
```
```json
// example result
{ "updated": "housing", "color": [0.8, 0.2, 0.1, 0.7], "name": "Housing (translucent)" }
```

---

## `compare_versions`

Diff the current scene against a snapshot from N `execute_script` runs ago. Detects added, removed,
appearance-changed, and BREP-file-changed bodies. Snapshots are held in an in-memory ring buffer of
the last 10 runs; requesting `since` beyond the available depth returns an error.

**Server:** Swift + Node

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `since` | integer ≥ 1 | no | How many runs back to compare against. Default 1. |

**Returns**: A diff object with `added`, `removed`, `appearanceChanged`, and `fileChanged` arrays
of body ids, plus the snapshot age. Returns an error if fewer than `since` snapshots exist.

**Example**

```json
// tool call arguments
{ "since": 2 }
```
```json
// example result
{
  "since": 2,
  "added": ["rib"],
  "removed": [],
  "appearanceChanged": ["housing"],
  "fileChanged": ["housing"]
}
```

**Notes**: The ring buffer is in-memory: it resets when the server restarts. Use `keepHistory: true`
on `clear_scene` to retain snapshots across a scene reset. On the Swift server `execute_script` adds a
snapshot each time a run's output replaces an existing scene (a failed run, a run that wrote no
manifest, and a first run into an empty scene add none). On the Node server it adds one before every
run that starts with a scene, a failed run included. Each tool that writes the scene adds one too
(rename, set_appearance, an import, etc.), and adds none when it is refused or fails. On the Swift
server a run writes its body files under new names, so the bodies it emits again are reported under
`fileChanged` even when their geometry is the same.
