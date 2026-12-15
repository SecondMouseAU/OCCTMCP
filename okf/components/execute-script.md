---
type: component
title: execute_script
resource: https://github.com/SecondMouseAU/OCCTMCP/blob/main/Sources/OCCTMCPCore/Tools/ExecuteScriptTool.swift
tags: [component, execute-script, occtkit, manifest, viewport]
description: The data flow behind execute_script, and why writing manifest.json is the side effect that matters.
generated: { by: human:gsdali, at: 2026-09-06 }
---

# execute_script

1. Stashes the source for `get_script` and makes a stage directory under the system temp directory, outside the scene.
2. Under the workspace's lock, writes the code into the cached SwiftPM workspace (`~/.occtmcp-cache/workspace`, `Sources/Script/main.swift`), runs `swift build -c release`, and copies the built program, with any resource bundle or library beside it, into a temp directory of the call's own. It then releases the lock, runs the copy and removes it. A copy is named for the server's process, so the next call, from any server, removes those of servers that ended while their scripts ran. Only the program, not the build, is given `OCCTSWIFT_OUTPUT_DIR` set to the stage. That is the variable `ScriptContext` reads; `OCCTMCP_OUTPUT_DIR`, which names the scene, is never exported to the child. Cold start of the underlying SwiftPM workspace is 60+s on first call.
3. Filters noisy OCCT bridge nullability warnings from build output; compiler diagnostics still reach the LLM under the `Script failed.` prefix.
4. Classifies the run (`ExecuteScriptStage.swift`). A non-zero exit fails it; so does `run-failed.json` (`ctx.fail(_:)`) even after an exit of zero; so does a manifest that cannot be read or that lists a file the stage lacks or a name that is not a plain file name. A clean exit with no manifest is a success that changed nothing. A failed run leaves the scene as it was.
5. Promotes a clean run. Once the promotion has succeeded, `SceneHistory` records the scene it replaced, so `compare_versions` has history; a vetoed write or a promoter that threw leaves the history as it was. With a host's `ScriptStagePromoter` the host promotes; otherwise the scene is replaced: the listed files are copied in under names no earlier file has, `manifest.json` is swapped through `ManifestStore.update(willWrite:written:_:)`, and the files the previous manifest listed are removed, and an unlisted artefact of the run replaces the file of its name, all before `manifest.lock` is let go (SecondMouseAU/OCCTMCP#385: another tool cannot take a freed name in between). A previous file that a body of the new manifest reads through a symlink, or a chain of them, is kept. A previous file that is not inside the scene directory is left alone, and the run's warnings name it, in the same words as `remove_body` (SecondMouseAU/OCCTMCP#391). Sidecars such as `annotations.json` are not touched; `provenance.json` is cleared as `clear_scene` clears it.
6. Reads `manifest.json` from the scene and returns it with build output, and removes the stage.

Writing `manifest.json` to the scene is the side effect that matters: `OCCTSwiftViewport`'s `ScriptWatcher` watches that file, so the promotion's manifest swap triggers the live 3D reload. The script's own `emit()` now writes the stage's manifest, which no watcher sees.

## Concurrent calls

Every Swift server on the machine shares one workspace, and the MCP SDK runs each request in its own task, so the write of `main.swift`, the build and the copy are one critical section: a `flock` on `.occtmcp-build.lock` in the workspace, held against other calls in the process and against other processes (SecondMouseAU/OCCTMCP#347). A call waits for it by suspending, and gives up if the request is cancelled. The lock is not held while the program runs, so a script that never ends holds up no other call, and a later build does not change a program that is already running. A server older than this fix takes no lock, so it can still change `main.swift` under a newer one.

The Node server's runs use `occtkit`'s own workspace, one per user account. From OCCTSwiftScripts 1.7.3 `occtkit run` queues on a lock of its own there (SecondMouseAU/OCCTSwiftScripts#154). The Node server keeps its lock around each run (`src/script-lock.ts`, SecondMouseAU/OCCTMCP#343), which also covers reading the scene and the manifest and protects an older `occtkit`. Waiting for the Node server's lock is outside both of the time limits below; waiting for `occtkit`'s, which only a run started by something else can cause, is inside them.

The Swift server puts no time limit on a script. The Node server builds the script workspace first, once per process and under a 10 minute limit, and then gives each script run 2 minutes (the `--serve` request, and again the one-shot run it falls back to). A first call on a clean machine therefore takes as long as the build (SecondMouseAU/OCCTMCP#339). A run past either limit is killed with everything it started, and the fallback, the answer and the lock wait until it is gone (if something cannot be killed, the call says so after 30 seconds, without the fallback, and the lock is kept); a guard process does the same for the run of a server that is killed (SecondMouseAU/OCCTMCP#350, [node-server.md](node-server.md)).
