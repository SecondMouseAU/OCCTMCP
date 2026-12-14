/**
 * apply_feature must say when it did not apply the feature, and leave the body and the scene alone
 * (SecondMouseAU/OCCTMCP#351).
 *
 * The stand-in "occtkit" behaves as `reconstruct` does: it always writes the body to the name it is
 * given, and records a feature it could not apply in `skipped` only when the feature has an id,
 * which is why apply_feature gives every feature one.
 *
 * Run with:  node --test tests/unit/
 */

import { describe, it, before, after, beforeEach } from "node:test";
import assert from "node:assert/strict";
import {
  mkdtempSync,
  mkdirSync,
  rmSync,
  writeFileSync,
  chmodSync,
  readFileSync,
  readdirSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join, delimiter } from "node:path";

const FAKE_OCCTKIT_SOURCE = `#!/usr/bin/env node
const { readFileSync, writeFileSync } = require("fs");
const { join } = require("path");

const req = JSON.parse(readFileSync(process.argv[3], "utf-8"));
const [feature] = req.features;
const known = ["hole", "fillet", "chamfer", "extrude", "revolve", "thread", "boolean"];
const output = join(req.outputDir, req.outputName + ".brep");

const fulfilled = [];
const skipped = [];
let body = "APPLIED";
let failure;
if (!known.includes(feature.kind)) {
  failure = { reason: "unsupported", detail: "unknown JSON kind: " + feature.kind };
} else if (feature.radius > 10) {
  failure = { reason: "occt_failure", detail: "uniform fillet failed" };
}
if (failure) {
  body = "UNCHANGED, rewritten";
  if (feature.id !== undefined) skipped.push({ id: feature.id, stage: "finishing", ...failure });
} else if (feature.id !== undefined) {
  fulfilled.push(feature.id);
}
writeFileSync(output, body);
process.stdout.write(
  JSON.stringify({ shape: output, fulfilled, skipped, annotations: [], warnings: [] })
);
`;

let binDir;
let originalPath;
let originalOutputDir;
let scene;
let applyFeature;
let compareVersions;
let clearHistory;

const files = () =>
  Object.fromEntries(readdirSync(scene).map((n) => [n, readFileSync(join(scene, n), "utf-8")]));
const reply = (r) => r.content[0].text;

before(async () => {
  originalPath = process.env.PATH;
  originalOutputDir = process.env.OCCTMCP_OUTPUT_DIR;
  binDir = mkdtempSync(join(tmpdir(), "occtmcp-fake-occtkit-feature-"));
  const shim = join(binDir, "occtkit");
  writeFileSync(shim, FAKE_OCCTKIT_SOURCE);
  chmodSync(shim, 0o755);
  process.env.PATH = binDir + delimiter + originalPath;
  ({ applyFeature } = await import("../../dist/api-tools.js"));
  ({ compareVersions, clearHistory } = await import("../../dist/scene-tools.js"));
});

beforeEach(() => {
  if (scene) rmSync(scene, { recursive: true, force: true });
  scene = mkdtempSync(join(tmpdir(), "occtmcp-feature-scene-"));
  writeFileSync(
    join(scene, "manifest.json"),
    JSON.stringify({
      version: 1,
      timestamp: "2026-01-01T00:00:00Z",
      bodies: [{ id: "alpha", file: "alpha.brep", format: "brep" }],
    })
  );
  writeFileSync(join(scene, "alpha.brep"), "ORIGINAL");
  process.env.OCCTMCP_OUTPUT_DIR = scene;
  clearHistory();
});

after(() => {
  process.env.PATH = originalPath;
  if (originalOutputDir === undefined) delete process.env.OCCTMCP_OUTPUT_DIR;
  else process.env.OCCTMCP_OUTPUT_DIR = originalOutputDir;
  rmSync(binDir, { recursive: true, force: true });
  rmSync(scene, { recursive: true, force: true });
});

describe("apply_feature reports what it did not apply (#351)", () => {
  const refused = [
    [{ kind: "drill" }, /^Unknown feature kind "drill"\. `feature\.kind` takes one of "hole"/],
    [{ kind: "fillet", radius: 100 }, /did not apply the fillet: uniform fillet failed/],
  ];

  for (const [feature, message] of refused) {
    for (const id of [undefined, null, "f1"]) {
      for (const out of [undefined, "made"]) {
        it(`refuses ${feature.kind} (id ${id}, output ${out}) and writes nothing`, async () => {
          const before = files();
          const spec = id === undefined ? feature : { ...feature, id };
          assert.match(reply(await applyFeature("alpha", spec, out)), message);
          assert.deepEqual(files(), before);
          assert.match(reply(await compareVersions(1)), /only 0 snapshots/);
        });
      }
    }
  }

  it("asks for a kind, and lists them, when there is none", async () => {
    const before = files();
    assert.match(reply(await applyFeature("alpha", {})), /`feature\.kind` is required: one of "hole"/);
    assert.deepEqual(files(), before);
  });

  it("applies a feature sent without an id, in place, and leaves no staging file", async () => {
    const r = reply(await applyFeature("alpha", { kind: "fillet", radius: 1 }));
    assert.match(r, /Applied feature/);
    assert.match(r, /@feature/);
    assert.deepEqual(readdirSync(scene).sort(), ["alpha.brep", "manifest.json"]);
    assert.equal(files()["alpha.brep"], "APPLIED");
    assert.match(reply(await compareVersions(1)), /"available": 1/);
  });

  it("replaces the body's own file, whatever it is called and wherever it is", async () => {
    mkdirSync(join(scene, "parts"));
    for (const file of ["beta.brp", "parts/gamma.brep"]) {
      writeFileSync(join(scene, file), "ORIGINAL");
      writeFileSync(
        join(scene, "manifest.json"),
        JSON.stringify({ version: 1, timestamp: "t", bodies: [{ id: "b", file, format: "brep" }] })
      );
      await applyFeature("b", { kind: "fillet", radius: 1 });
      assert.equal(readFileSync(join(scene, file), "utf-8"), "APPLIED", file);
    }
  });

  it("applies to a new body and leaves the source as it was", async () => {
    await applyFeature("alpha", { kind: "fillet", radius: 1 }, "made");
    const now = files();
    assert.equal(now["alpha.brep"], "ORIGINAL");
    const manifest = JSON.parse(now["manifest.json"]);
    const made = manifest.bodies.find((b) => b.id === "made");
    assert.equal(now[made.file], "APPLIED");
    assert.equal(readdirSync(scene).length, 3);
  });

  it("refuses an output id the scene already has", async () => {
    await applyFeature("alpha", { kind: "fillet", radius: 1 }, "made");
    const before = files();
    const r = await applyFeature("alpha", { kind: "fillet", radius: 1 }, "made");
    assert.match(reply(r), /Output body id "made" already exists\./);
    assert.deepEqual(files(), before);
  });
});
