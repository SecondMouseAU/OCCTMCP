# Test fixtures

`apply-feature-fields.json` is every field `FeatureReconstructor` reads for each `apply_feature`
`kind`, with a value it takes and the names of the optional ones. The Swift tests hold it to the
kernel's decoder and `tests/unit/apply-feature.test.mjs` holds the Node server's check to it
(SecondMouseAU/OCCTMCP#357).

`body-ids.json` is the ids a body may and may not have, with the reason each refused id is given. Both
servers are held to it: `SwiftTests/OCCTMCPCoreTests/BodyIDRuleTests.swift` and
`tests/unit/body-ids.test.mjs` (SecondMouseAU/OCCTMCP#382). Add an id to it when a rule changes, and
change `IDArguments.swift` and `src/id-arguments.ts` together.

`scene-delete-notes.json` is the sentence a tool adds to its answer for a file of a removed body that
stayed (outside the scene directory, a file the scene keeps, or a delete the system refused), with the
two reasons the servers give themselves. Both servers are held to it:
`SwiftTests/OCCTMCPCoreTests/OutsideSceneDeleteTests.swift` and
`tests/unit/body-file-outside-scene.test.mjs` (SecondMouseAU/OCCTMCP#391). Change `SceneFiles.swift`
and `src/scene-files.ts` together.

`removed-body-sidecars.json` is what `remove_body` and `clear_scene` leave in `zones.json`,
`provenance.json` and `annotations.json`: the sidecars before, after removing one body and after
clearing the scene, and which anchors name which body. Both servers are held to it:
`SwiftTests/OCCTMCPCoreTests/RemovedBodySidecarTests.swift` and
`tests/unit/removed-body-sidecars.test.mjs` (SecondMouseAU/OCCTMCP#393, SecondMouseAU/OCCTMCP#395).
Change `SceneSidecars.swift` and `src/scene-sidecars.ts` together, with this file.

`cylinder.brep` is the starter body of the Node end-to-end suite
(`tests/integration/canonical-chain.test.mjs`): a cylinder of radius 10 and height 20, along Z with
its base at the origin, as OCCT BREP text (three faces). The suite copies it into a
fresh scene directory as the body `cyl`. `tests/integration/import-file.test.mjs` imports it too.

The suite prefers a `body-0.brep` in the owner's iCloud Drive when there is one, which a developer
machine may have. A CI runner has none, so this file is what the nightly `integration` job runs on
(SecondMouseAU/OCCTMCP#302).

## Rebuilding it

Save this as `cylinder.swift`:

```swift
// The starter body for tests/integration: a cylinder of radius 10 and height 20, along Z with its
// base at the origin.

import OCCTSwift
import ScriptHarness

let ctx = ScriptContext()

guard let cylinder = Shape.cylinder(radius: 10, height: 20) else { fatalError("cylinder") }
try ctx.add(cylinder, id: "cyl", name: "Cylinder")
try ctx.emit(description: "Integration-test starter: a cylinder, radius 10, height 20")
```

Build and run it as the `Script` target of an OCCTSwiftScripts checkout, at the revision
`scripts/pinned-revision.py occtswiftscripts` prints (the one the workflow builds `occtkit` from):

```bash
cp cylinder.swift Sources/Script/main.swift
swift build -c release --product Script
OCCTSWIFT_OUTPUT_DIR=$PWD/out .build/release/Script
cp out/body-0.brep /path/to/OCCTMCP/tests/fixtures/cylinder.brep
```

`occtkit run cylinder.swift` compiles the same file in a cached workspace under the home directory
and was not used here.

The writer stamps nothing (no time, no random field), so two runs gave the same bytes. The file in
this directory was written by OCCTSwift 4.0.0 (OCCT 8.0.2). A later kernel may write other digits
for the same cylinder; that is not a reason to distrust the file, because the suite asserts what a
cylinder is (a positive volume, three or more faces, a valid shape) and not its bytes.
