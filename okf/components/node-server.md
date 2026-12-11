---
type: component
title: The Node server
resource: https://github.com/SecondMouseAU/OCCTMCP/tree/main/src
tags: [component, node, typescript, occtkit, mcp]
description: The original Node/TypeScript implementation, file by file: what each module owns, how occtkit is resolved and served, and which tool surface it deliberately does not carry.
generated: { by: human:gsdali, at: 2026-09-06 }
---

# The Node server

The Node server is a single-process Node.js app (ESM, strict TypeScript):

- `src/index.ts`: `createServer()` factory + stdio binding
- `src/tools.ts`: Core: `execute_script`, `get_scene`, `get_script`, `export_model`, `get_api_reference`. Delegates to a long-lived `occtkit run --serve` child by default, falls back to one-shot `occtkit run <path>` if serve mode is unavailable. `execute_script` calls `ensureScriptWorkspace` before either (#339), so the 2 minute limit on a script run does not include the build
- `src/scene-tools.ts`: Pure-TS scene-mutation tools (`remove_body`, `clear_scene`, `rename_body`, `set_appearance`, `compare_versions`, `export_scene`). `export_scene` is the exception: generates a one-shot Swift script run via `occtkit run`, after `ensureScriptWorkspace` has built the script workspace under its own limit (#338). Maintains an in-memory ring buffer of the last 10 manifest snapshots for `compare_versions`
- `src/api-tools.ts`: Wrappers around occtkit verbs (`validate_geometry` → `graph-validate`, `recognize_features` → `feature-recognize`, `apply_feature` → `reconstruct`, `generate_drawing` → `drawing-export`)
- `src/verb-tools.ts`: Wrappers around the rest of the occtkit verbs (compute_metrics / query_topology / measure_distance / check_thickness / analyze_clearance / generate_mesh / transform_body / boolean_op / mirror_or_pattern / heal_shape / read_brep / import_file / render_preview)
- `src/occtkit.ts`: Resolves how to invoke `occtkit`: prefers PATH, falls back to `swift run -c release occtkit` inside the sibling OCCTSwiftScripts repo. `ensureScriptWorkspace` runs a throwaway script once per process with a 10 minute limit, because `occtkit run` builds and runs in one process and the first build compiles OCCTSwift, which takes minutes on a clean machine; a script run after it only compiles itself. `execute_script` and `export_scene` both wait on it. On the WASI occtkit, which has no `run`, there is nothing to build and it returns at once. `filterBuildOutput`, which drops the OCCT bridge nullability warnings from what a build printed, lives here too
- `src/occtkit-serve.ts`: Singleton long-lived `occtkit run --serve` child. JSONL request/response over stdin/stdout. Per-request timeout kills the child and respawns on next call. The child builds nothing until it is sent a request
- `src/paths.ts`: Same resolution rules as the Swift `Paths.swift`. `scriptEnvironment` is the environment of every `occtkit run` child (the workspace build, both `execute_script` modes and `export_scene`): with `OCCTMCP_OUTPUT_DIR` set it adds `OCCTSWIFT_OUTPUT_DIR`, which `ScriptContext` reads, as an absolute path (#344). Without the override nothing is changed, and the child resolves the same default `outputDir` does. The serve child gets it when it is spawned. The verbs are handed their output directory in their request, so they do not need it
- `src/api-reference.ts`: **Generated** OCCTSwift API reference, rewritten by `scripts/generate-api-reference.mjs` (runs as `npm run prebuild`). Parses `~/Projects/OCCTSwift/Sources/OCCTSwift/*.swift` and groups public funcs via the editorial `CATEGORIES` array. New OCCTSwift methods that don't match any category are surfaced in the generator's stderr "UNMATCHED" report: extend `CATEGORIES` (add a `markRx` or `nameRx` rule) when something important is missing.

The Node server does not expose the v0.4+ tool surface (selection / remap / annotations / history). Those are Swift-only. So is the `script` category of `get_api_reference` (the `execute_script` API, SecondMouseAU/OCCTMCP#299): the Node `API_REFERENCE` is the generated OCCTSwift signature list, which has no ScriptHarness page. The Node tool descriptions carry the same units sentence, `inspect_assembly` wording and `get_scene` directory-listing label as the Swift server (`LENGTH_UNITS` in `src/index.ts`, `getScene` in `src/tools.ts`).
