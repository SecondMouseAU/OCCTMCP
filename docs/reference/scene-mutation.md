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

**Returns**: Confirmation text, or an error if the body id is not found in the manifest. The Swift
server also drops the body's record from `provenance.json`, under `provenance.lock`; that is best
effort, since the body is already gone: a `provenance.json` that cannot be read is left as it is and
the text ends `Warning: failed to update provenance.json: ...`
([#383](https://github.com/SecondMouseAU/OCCTMCP/issues/383)). A file that stayed is named after the
confirmation, in both servers, as `Could not remove ../x.brep, a file of a removed body: it is not
inside the scene directory, so it was left alone.` or with the system's reason, such as `Permission
denied` ([#391](https://github.com/SecondMouseAU/OCCTMCP/issues/391)).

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

**Returns**: Confirmation text listing how many bodies were removed. The Swift server also deletes
`provenance.json`, unless it cannot be read: then it is left as it is and the text ends `Warning:
failed to clear provenance.json: ...` ([#383](https://github.com/SecondMouseAU/OCCTMCP/issues/383)).
Each file that stayed is named in the same way as for `remove_body`
([#391](https://github.com/SecondMouseAU/OCCTMCP/issues/391)).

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

Change a body's id in the scene manifest. Fails if the new id is already in use.

**Server:** Swift + Node

**Parameters**

| name | type | required | description |
|------|------|:--------:|-------------|
| `bodyId` | string | yes | Current id of the body to rename. |
| `newBodyId` | string | yes | The replacement id. Must not already exist in the scene, and must not be empty. |

**Returns**: Confirmation text, or an error if `bodyId` is not found or `newBodyId` is taken.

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
