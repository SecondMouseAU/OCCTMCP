/**
 * Arguments that must not silently win (SecondMouseAU/OCCTMCP#373): an empty id for the body a tool
 * is to make, and `inspect_assembly` given both `bodyId` and `inputPath`. The expected texts are
 * the Swift server's (SwiftTests/OCCTMCPCoreTests/SilentArgumentTests.swift).
 *
 * The fake "occtkit" writes what it is asked for and leaves a mark, so a call that is not refused
 * shows in the scene and in `ran`.
 *
 * Run with:  node --test tests/unit/
 */

import { describe, it, before, after, beforeEach } from "node:test";
import assert from "node:assert/strict";
import {
  chmodSync,
  existsSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, join } from "node:path";

const FAKE_OCCTKIT_SOURCE = `#!/usr/bin/env node
const { readFileSync, writeFileSync, mkdirSync, appendFileSync } = require("node:fs");
const { join } = require("node:path");

const [verb, requestPath] = process.argv.slice(2);
const req = JSON.parse(readFileSync(requestPath, "utf-8"));
appendFileSync(process.env.FAKE_OCCTKIT_RAN, verb + "\\n");
let report = {};
if (verb === "load-brep" || verb === "import") {
  const id = req.id ?? (verb === "import" ? (req.idPrefix ?? "imported") + "_0" : "source");
  writeFileSync(join(req.emitManifest, id + ".brep"), "made");
  const bodies = [{ id, file: id + ".brep", format: "brep" }];
  writeFileSync(join(req.emitManifest, "manifest.json"), JSON.stringify({ version: 1, timestamp: "t", bodies }));
} else if (verb === "pattern") {
  mkdirSync(req.outputDir, { recursive: true });
  const path = join(req.outputDir, "instance-0.brep");
  writeFileSync(path, "made");
  report = { outputPaths: [path] };
} else if (verb === "reconstruct") {
  const shape = join(req.outputDir, req.outputName + ".brep");
  writeFileSync(shape, "made");
  report = { shape, fulfilled: [req.features[0].id], skipped: [] };
} else if (verb !== "inspect-assembly") {
  writeFileSync(req.outputPath, "made");
}
process.stdout.write(JSON.stringify(report));
`;

let binDir;
let sources;
let scene;
let ran;
let originalPath;
let originalOutputDir;
let verb;
let api;
let sceneTools;

const text = (r) => r.content[0].text;
const manifestFile = () => join(scene, "manifest.json");
/** Every file of the scene, the manifest included, with what each holds. */
const contents = () =>
  Object.fromEntries(
    readdirSync(scene)
      .filter((name) => name !== "manifest.lock")
      .sort()
      .map((name) => [name, readFileSync(join(scene, name), "utf-8")]),
  );
const source = (name) => join(sources, name);
const verbsRun = () => (existsSync(ran) ? readFileSync(ran, "utf-8") : "");

before(async () => {
  binDir = mkdtempSync(join(tmpdir(), "occtmcp-silent-bin-"));
  sources = mkdtempSync(join(tmpdir(), "occtmcp-silent-sources-"));
  for (const name of ["source.brep", "source.step"]) writeFileSync(source(name), "SOURCE");
  writeFileSync(join(binDir, "occtkit"), FAKE_OCCTKIT_SOURCE);
  chmodSync(join(binDir, "occtkit"), 0o755);
  originalPath = process.env.PATH;
  originalOutputDir = process.env.OCCTMCP_OUTPUT_DIR;
  process.env.PATH = binDir + delimiter + originalPath;
  ran = join(binDir, "ran.log");
  process.env.FAKE_OCCTKIT_RAN = ran;
  verb = await import("../../dist/verb-tools.js");
  api = await import("../../dist/api-tools.js");
  sceneTools = await import("../../dist/scene-tools.js");
});

beforeEach(() => {
  if (scene) rmSync(scene, { recursive: true, force: true });
  rmSync(ran, { force: true });
  scene = mkdtempSync(join(tmpdir(), "occtmcp-silent-scene-"));
  const bodies = ["a", "b"].map((id) => ({ id, file: `${id}.brep`, format: "brep" }));
  for (const body of bodies) writeFileSync(join(scene, body.file), body.id);
  writeFileSync(manifestFile(), JSON.stringify({ version: 1, timestamp: "t", bodies }));
  process.env.OCCTMCP_OUTPUT_DIR = scene;
  sceneTools.clearHistory();
});

after(() => {
  process.env.PATH = originalPath;
  delete process.env.FAKE_OCCTKIT_RAN;
  if (originalOutputDir === undefined) delete process.env.OCCTMCP_OUTPUT_DIR;
  else process.env.OCCTMCP_OUTPUT_DIR = originalOutputDir;
  for (const dir of [binDir, sources, scene]) rmSync(dir, { recursive: true, force: true });
});

const REPLACE_OR_ADD =
  "To replace the source body, leave `outputBodyId` out. To keep it and add the result as a new body, give it an id.";

/** Each call that names an empty id, with the refusal it gets. */
const EMPTY_IDS = {
  "transform_body with inPlace left out": [
    () => verb.transformBody("a", [1, 0, 0], undefined, undefined, undefined, undefined, ""),
    `transform_body: \`outputBodyId\` must not be empty. ${REPLACE_OR_ADD}`,
  ],
  "transform_body with inPlace true": [
    () => verb.transformBody("a", [1, 0, 0], undefined, undefined, undefined, true, ""),
    `transform_body: \`outputBodyId\` must not be empty. ${REPLACE_OR_ADD}`,
  ],
  heal_shape: [
    () => verb.healShape("a", undefined, ""),
    `heal_shape: \`outputBodyId\` must not be empty. ${REPLACE_OR_ADD}`,
  ],
  apply_feature: [
    () => api.applyFeature("a", { kind: "fillet", radius: 1 }, ""),
    `apply_feature: \`outputBodyId\` must not be empty. ${REPLACE_OR_ADD}`,
  ],
  boolean_op: [
    () => verb.booleanOp("union", "a", "b", ""),
    "boolean_op: `outputBodyId` must not be empty. Give the result an id, or leave `outputBodyId` out for `<op>-<aBodyId>-<bBodyId>`.",
  ],
  mirror_or_pattern: [
    () => verb.mirrorOrPattern("a", "mirror", { planeNormal: [1, 0, 0] }, ""),
    "mirror_or_pattern: `outputBodyId` must not be empty. Give the result an id, or leave `outputBodyId` out for `<kind>-<bodyId>`.",
  ],
  "mirror_or_pattern with its older argument": [
    () => verb.mirrorOrPattern("a", "mirror", { planeNormal: [1, 0, 0] }, undefined, ""),
    "mirror_or_pattern: `outputBodyId` must not be empty. Give the result an id, or leave `outputBodyId` out for `<kind>-<bodyId>`.",
  ],
  rename_body: [
    () => sceneTools.renameBody("a", ""),
    "rename_body: `newBodyId` must not be empty. Give the body's new id.",
  ],
  read_brep: [
    () => verb.readBrep(source("source.brep"), ""),
    "read_brep: `bodyId` must not be empty. Give the body an id, or leave `bodyId` out.",
  ],
  "import_file of a BREP": [
    () => verb.importFile(source("source.brep"), undefined, ""),
    "import_file: `idPrefix` must not be empty. Give a prefix, or leave `idPrefix` out.",
  ],
  "import_file of a STEP": [
    () => verb.importFile(source("source.step"), undefined, ""),
    "import_file: `idPrefix` must not be empty. Give a prefix, or leave `idPrefix` out.",
  ],
};

describe("an empty id is refused, not dropped or given to a body (#373)", () => {
  for (const [name, [run, refusal]] of Object.entries(EMPTY_IDS)) {
    it(`${name}: refused, nothing run or written`, async () => {
      const before = contents();
      assert.equal(text(await run()), refusal);
      assert.equal(verbsRun(), "", "occtkit was run");
      assert.deepEqual(contents(), before);
      assert.equal(sceneTools.__test.history.length, 0);
    });
  }

  it("is refused before the scene is read, as in the Swift server", async () => {
    const reply = await verb.transformBody(
      "nope", [1, 0, 0], undefined, undefined, undefined, true, "made");
    assert.match(text(reply), /do not go together/);
  });
});

describe("mirror_or_pattern's two names for one argument (#387)", () => {
  const mirror = (...ids) => verb.mirrorOrPattern("a", "mirror", { planeNormal: [1, 0, 0] }, ...ids);
  const DIFFER =
    "mirror_or_pattern: `outputBodyId` and `outputBodyIdPrefix` are two names for one argument, and the two differ. Send `outputBodyId` only.";

  it("takes either name, and numbers its bodies from the id", async () => {
    assert.match(text(await mirror("one")), /^Pattern mirror on "a" → 1 bodies: one-0\n/);
    assert.match(text(await mirror(undefined, "two")), /^Pattern mirror on "a" → 1 bodies: two-0\n/);
    assert.match(text(await mirror("three", "three")), /^Pattern mirror on "a" → 1 bodies: three-0\n/);
    assert.deepEqual(JSON.parse(readFileSync(manifestFile(), "utf-8")).bodies.map((b) => b.id), [
      "a", "b", "one-0", "two-0", "three-0",
    ]);
  });

  it("refuses two that differ, before anything is run or written", async () => {
    const before = contents();
    assert.equal(text(await mirror("one", "two")), DIFFER);
    // Neither is let through by being empty.
    assert.equal(text(await mirror("", "two")), DIFFER);
    assert.equal(verbsRun(), "", "occtkit was run");
    assert.deepEqual(contents(), before);
  });

  it("names the id by the argument when a prefix is already used", async () => {
    await mirror("one");
    assert.equal(
      text(await mirror(undefined, "one")),
      'Output body id "one-0" already exists. Pass a different outputBodyId.');
  });
});

const BOTH =
  "inspect_assembly: `bodyId` and `inputPath` do not go together. To inspect a scene body's own file, " +
  "leave `inputPath` out. To inspect a file on disk, leave `bodyId` out.";

describe("inspect_assembly takes one of bodyId and inputPath (#373)", () => {
  it("refuses both, whatever they hold, and reads neither", async () => {
    const calls = [
      ["a", source("source.step")],
      ["nope", "/nowhere.step"],
      ["a", ""],
      ["", source("source.step")],
    ];
    for (const [bodyId, inputPath] of calls) {
      assert.equal(text(await verb.inspectAssembly(bodyId, inputPath)), BOTH, `${bodyId} + ${inputPath}`);
    }
    assert.equal(verbsRun(), "", "occtkit was run");
  });

  it("answers an empty one alone as the Swift server does", async () => {
    assert.equal(text(await verb.inspectAssembly(undefined, "")), "File not found: ");
    assert.equal(text(await verb.inspectAssembly("", undefined)), "Body not found: ");
    assert.equal(
      text(await verb.inspectAssembly()),
      "inspect_assembly requires either bodyId or inputPath.");
    assert.equal(verbsRun(), "", "occtkit was run");
  });

  it("still inspects by either one", async () => {
    await verb.inspectAssembly("a", undefined);
    await verb.inspectAssembly(undefined, source("source.step"));
    assert.equal(verbsRun(), "inspect-assembly\ninspect-assembly\n");
  });
});
