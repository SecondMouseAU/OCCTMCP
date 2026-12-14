/**
 * transform_body arguments that leave it nothing to do (SecondMouseAU/OCCTMCP#361) or that
 * contradict each other (SecondMouseAU/OCCTMCP#366).
 *
 * The fake "occtkit" writes its output, so a call that is not refused leaves a file behind.
 *
 * Run with:  node --test tests/unit/
 */

import { it, before, after } from "node:test";
import assert from "node:assert/strict";
import { chmodSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, join } from "node:path";

const FAKE_OCCTKIT_SOURCE = `#!/usr/bin/env node
const { readFileSync, writeFileSync } = require("node:fs");
const req = JSON.parse(readFileSync(process.argv[3], "utf-8"));
writeFileSync(req.outputPath, "moved");
process.stdout.write(JSON.stringify({ outputPath: req.outputPath }));
`;

let binDir;
let scene;
let originalPath;
let originalOutputDir;
let verbTools;

before(async () => {
  binDir = mkdtempSync(join(tmpdir(), "occtmcp-fake-bin-"));
  scene = mkdtempSync(join(tmpdir(), "occtmcp-scene-"));
  writeFileSync(join(binDir, "occtkit"), FAKE_OCCTKIT_SOURCE);
  chmodSync(join(binDir, "occtkit"), 0o755);
  originalPath = process.env.PATH;
  originalOutputDir = process.env.OCCTMCP_OUTPUT_DIR;
  process.env.PATH = binDir + delimiter + originalPath;
  process.env.OCCTMCP_OUTPUT_DIR = scene;
  verbTools = await import("../../dist/verb-tools.js");
});

after(() => {
  process.env.PATH = originalPath;
  if (originalOutputDir === undefined) delete process.env.OCCTMCP_OUTPUT_DIR;
  else process.env.OCCTMCP_OUTPUT_DIR = originalOutputDir;
  rmSync(binDir, { recursive: true, force: true });
  rmSync(scene, { recursive: true, force: true });
});

/** A scene holding one body, `a`, and the manifest written for it. */
function writeScene() {
  writeFileSync(join(scene, "a.brep"), "a");
  const manifest = JSON.stringify({
    version: 1,
    timestamp: "2026-12-15T00:00:00Z",
    bodies: [{ id: "a", file: "a.brep", format: "brep" }],
  });
  writeFileSync(join(scene, "manifest.json"), manifest);
  return manifest;
}

it("transform_body: inPlace false with no outputBodyId is refused and writes nothing", async () => {
  const manifest = writeScene();

  for (const outputBodyId of [undefined, ""]) {
    const reply = await verbTools.transformBody(
      "a", [1, 0, 0], undefined, undefined, undefined, false, outputBodyId);
    assert.match(reply.content[0].text, /`outputBodyId` is required/);
  }

  assert.deepEqual(readdirSync(scene).sort(), ["a.brep", "manifest.json"]);
  assert.equal(readFileSync(join(scene, "manifest.json"), "utf-8"), manifest);
});

it("transform_body: inPlace true with an outputBodyId is refused and writes nothing", async () => {
  const manifest = writeScene();

  for (const outputBodyId of ["b", "a"]) {
    const reply = await verbTools.transformBody(
      "a", [1, 0, 0], undefined, undefined, undefined, true, outputBodyId);
    assert.match(reply.content[0].text, /do not go together/);
    assert.match(reply.content[0].text, /leave `outputBodyId` out/);
    assert.match(reply.content[0].text, /leave `inPlace` out/);
  }

  assert.deepEqual(readdirSync(scene).sort(), ["a.brep", "manifest.json"]);
  assert.equal(readFileSync(join(scene, "a.brep"), "utf-8"), "a");
  assert.equal(readFileSync(join(scene, "manifest.json"), "utf-8"), manifest);
});
