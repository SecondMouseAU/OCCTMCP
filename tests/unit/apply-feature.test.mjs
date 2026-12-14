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
} else if (feature.kind === "boolean" && !["union", "subtract", "intersect"].includes(feature.op)) {
  failure = { reason: "unsupported", detail: "unknown JSON kind: boolean(op:" + feature.op + ")" };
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
    assert.deepEqual(readdirSync(scene).sort(), ["alpha.brep", "manifest.json", "manifest.lock"]);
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
    assert.equal(readdirSync(scene).filter((name) => name !== "manifest.lock").length, 3);
  });

  it("refuses an output id the scene already has", async () => {
    await applyFeature("alpha", { kind: "fillet", radius: 1 }, "made");
    const before = files();
    const r = await applyFeature("alpha", { kind: "fillet", radius: 1 }, "made");
    assert.match(reply(r), /Output body id "made" already exists\./);
    assert.deepEqual(files(), before);
  });
});

describe("apply_feature refuses an array of the wrong length or type (#354)", () => {
  const valid = {
    hole: { kind: "hole", axis_point: [0, 0, 0], axis_direction: [0, 0, 1], diameter: 4 },
    extrude: {
      kind: "extrude",
      profile_points_2d: [[0, 0], [5, 0], [5, 5]],
      plane_origin: [0, 0, 0],
      plane_normal: [0, 0, 1],
      length: 5,
    },
    revolve: {
      kind: "revolve",
      profile_points_2d: [[1, 0], [5, 0], [5, 5]],
      axis_origin: [0, 0, 0],
      axis_direction: [0, 0, 1],
    },
  };
  const bad = [
    ["hole", "axis_point", [0, 0], "`feature.axis_point` must be an array of three numbers, got an array of 2 values."],
    ["hole", "axis_point", [0, 0, 0, 0], "got an array of 4 values."],
    ["hole", "axis_direction", [1], "`feature.axis_direction` must be an array of three numbers, got an array of 1 value."],
    ["hole", "axis_point", [0, "0", 0], "got an array holding a string."],
    ["extrude", "plane_origin", [], "`feature.plane_origin` must be"],
    ["extrude", "plane_normal", "z", "got a string."],
    ["extrude", "profile_points_2d", [[0, 0], [5], [5, 5]], "`feature.profile_points_2d[1]` must be a point [x, y]"],
    ["extrude", "profile_points_2d", [[0, 0], null], "`feature.profile_points_2d[1]` must be a point [x, y], got null."],
    ["extrude", "profile_points_2d", [[0, 0, 9]], "`feature.profile_points_2d[0]` must be"],
    ["extrude", "profile_points_2d", 7, "`feature.profile_points_2d` must be an array of [x, y] points, got a number."],
    ["revolve", "axis_origin", {}, "got an object."],
    ["revolve", "axis_direction", [0, 0], "`feature.axis_direction` must be"],
    ["revolve", "profile_points_2d", [[]], "`feature.profile_points_2d[0]` must be"],
  ];

  for (const [kind, key, value, message] of bad) {
    it(`refuses ${kind} ${key} ${JSON.stringify(value)} and writes nothing`, async () => {
      const before = files();
      const r = reply(await applyFeature("alpha", { ...valid[kind], [key]: value }));
      assert.ok(r.startsWith("apply_feature: ") && r.includes(message), r);
      assert.deepEqual(files(), before);
    });
  }

  for (const feature of Object.values(valid)) {
    it(`sends on a ${feature.kind} whose arrays are the right length`, async () => {
      assert.match(reply(await applyFeature("alpha", feature)), /Applied feature/);
    });
  }

  it("does not check an array the kind does not read", async () => {
    const r = await applyFeature("alpha", { kind: "fillet", radius: 1, axis_point: [] });
    assert.match(reply(r), /Applied feature/);
  });
});

describe("apply_feature names a missing or wrongly typed field (#357)", () => {
  // The same file the Swift tests hold to the kernel's decoder.
  const kinds = Object.entries(
    JSON.parse(readFileSync(new URL("../fixtures/apply-feature-fields.json", import.meta.url), "utf-8"))
  );
  const without = (object, keys) =>
    Object.fromEntries(Object.entries(object).filter(([key]) => !keys.includes(key)));

  const refuses = async (feature, message) => {
    const before = files();
    assert.equal(reply(await applyFeature("alpha", feature)), message);
    assert.deepEqual(files(), before);
    assert.match(reply(await compareVersions(1)), /only 0 snapshots/);
  };

  it("covers every field of every kind", () => {
    assert.equal(kinds.length, 7);
    const required = kinds.flatMap(([, f]) => Object.keys(without(f.feature, f.optional)));
    assert.equal(required.length, 17);
  });

  for (const [kind, { feature, optional }] of kinds) {
    for (const key of Object.keys(without(feature, optional))) {
      it(`refuses ${kind} without ${key}, or with it null`, async () => {
        const message = `apply_feature: \`feature.${key}\` is required for kind "${kind}".`;
        await refuses({ kind, ...without(feature, [key]) }, message);
        await refuses({ kind, ...feature, [key]: null }, message);
      });
    }

    for (const [key, value] of Object.entries(feature)) {
      if (Array.isArray(value)) continue;
      it(`refuses ${kind} ${key} of the wrong type`, async () => {
        const [wrong, expected] =
          typeof value === "number" ? ["2", "a number, got a string"] : [2, "a string, got a number"];
        await refuses(
          { kind, ...feature, [key]: wrong },
          `apply_feature: \`feature.${key}\` must be ${expected}.`
        );
      });
    }

    it(`sends on a full ${kind}, with and without its optional fields`, async () => {
      const bare = without(feature, optional);
      const nulled = { ...bare, ...Object.fromEntries(optional.map((key) => [key, null])) };
      for (const sent of [feature, bare, nulled]) {
        assert.match(reply(await applyFeature("alpha", { kind, ...sent })), /Applied feature/);
      }
    });
  }

  const named = [
    [true, "radius", "must be a number, got a boolean."],
    [[2], "radius", "must be a number, got an array."],
    [{}, "radius", "must be a number, got an object."],
    [5, "id", "must be a string, got a number."],
  ];
  for (const [value, key, message] of named) {
    it(`names what was sent as ${key}: ${JSON.stringify(value)}`, async () => {
      await refuses(
        { kind: "fillet", radius: 2, [key]: value },
        `apply_feature: \`feature.${key}\` ${message}`
      );
    });
  }

  it("names the first field the reconstructor reads when several are missing", async () => {
    await refuses({ kind: "hole" }, 'apply_feature: `feature.axis_point` is required for kind "hole".');
  });

  it("leaves an unknown kind or op to the reconstructor, whatever is missing", async () => {
    const before = files();
    assert.match(reply(await applyFeature("alpha", { kind: "drill" })), /^Unknown feature kind "drill"/);
    assert.match(
      reply(await applyFeature("alpha", { kind: "boolean", op: "xor" })),
      /did not apply the boolean: unknown JSON kind: boolean\(op:xor\)/
    );
    assert.deepEqual(files(), before);
  });
});
