/**
 * What remove_body, clear_scene, boolean_op with removeInputs and rename_body leave in zones.json,
 * provenance.json and annotations.json (SecondMouseAU/OCCTMCP#393, #395, #399, #400), what rename_body
 * leaves in the manifest's graphs (#402), and what the cleanup leaves of a body that holds a freed id
 * again by the time it runs (#404). What a script's run leaves is execute-script-sidecars.test.mjs.
 *
 * The Node server never writes those files otherwise, but a scene directory can be shared with a
 * Swift server, so the tools drop the records of what is gone and move those of a body that is
 * renamed, by the rules both servers are held to in tests/fixtures/removed-body-sidecars.json (the
 * Swift ones are RemovedBodySidecarTests.swift, RenamedBodySidecarTests.swift and
 * BooleanAndScriptSidecarTests.swift), under the same locks, and leave a file they cannot read as it
 * is.
 *
 * Run with:  node --test tests/unit/
 */

import { describe, it, before, after, beforeEach } from "node:test";
import assert from "node:assert/strict";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, join } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";
import { holdLock } from "./helpers/manifest-lock.mjs";

const fixture = JSON.parse(readFileSync(new URL("../fixtures/removed-body-sidecars.json", import.meta.url), "utf-8"));
const NAMES = ["provenance", "zones", "annotations"];

/**
 * An `occtkit` that stands in for the verb `boolean_op` runs. It writes the result, unless the first
 * input holds `FAIL` (the verb fails) or `CHANGE` (another call changes that input while the verb
 * runs, so the scene refuses the write).
 */
const FAKE_OCCTKIT_SOURCE = `#!/usr/bin/env node
const { readFileSync, writeFileSync } = require("node:fs");
const [verb, requestPath] = process.argv.slice(2);
const req = JSON.parse(readFileSync(requestPath, "utf-8"));
const a = readFileSync(req.a, "utf-8");
if (a === "FAIL") {
  process.stderr.write("the verb failed");
  process.exit(3);
}
if (a === "CHANGE") writeFileSync(req.a, "CHANGED");
writeFileSync(req.outputPath, verb + " of " + a + readFileSync(req.b, "utf-8"));
process.stdout.write(JSON.stringify({ outputPath: req.outputPath }));
`;

let root;
let scene;
let originalPath;
let originalOutputDir;
let sceneTools;
let verbTools;
let sidecars;

const path = (name) => join(scene, `${name}.json`);
const bytes = (name) => readFileSync(path(name));
const read = (name) => JSON.parse(readFileSync(path(name), "utf-8"));
const text = (r) => r.content[0].text;
/** The sidecars and sidecar locks in the scene directory. */
const sidecarFiles = () => readdirSync(scene).filter((f) => NAMES.some((n) => f === `${n}.json` || f === `${n}.lock`));
const ids = () => JSON.parse(readFileSync(join(scene, "manifest.json"), "utf-8")).bodies.map((b) => b.id);
/** What the refusal for `name` says, as the fixture words it, with any reason. */
const refusal = (name) =>
  new RegExp(
    fixture.messages[name]
      .split(/(\{path\}|\{reason\})/)
      .map((part) =>
        part === "{path}" ? path(name).replace(/[.*+?^${}()|[\]\\]/g, "\\$&") : part === "{reason}" ? ".+" : part.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")
      )
      .join("")
  );

/**
 * The sidecars as the fixture has them. Written compact, so that a file the tool rewrites, which it
 * writes indented, is not the bytes that were there.
 */
function writeSidecars(which = NAMES) {
  for (const name of which) writeFileSync(path(name), JSON.stringify(fixture.before[name]));
}

before(async () => {
  originalPath = process.env.PATH;
  originalOutputDir = process.env.OCCTMCP_OUTPUT_DIR;
  root = mkdtempSync(join(tmpdir(), "occtmcp-sidecars-bin-"));
  mkdirSync(join(root, "bin"));
  writeFileSync(join(root, "bin", "occtkit"), FAKE_OCCTKIT_SOURCE);
  chmodSync(join(root, "bin", "occtkit"), 0o755);
  process.env.PATH = join(root, "bin") + delimiter + originalPath;
  scene = mkdtempSync(join(tmpdir(), "occtmcp-sidecars-init-"));
  process.env.OCCTMCP_OUTPUT_DIR = scene;
  sceneTools = await import("../../dist/scene-tools.js");
  verbTools = await import("../../dist/verb-tools.js");
  sidecars = await import("../../dist/scene-sidecars.js");
});

beforeEach(() => {
  rmSync(scene, { recursive: true, force: true });
  scene = mkdtempSync(join(tmpdir(), "occtmcp-sidecars-"));
  process.env.OCCTMCP_OUTPUT_DIR = scene;
  const bodies = fixture.bodies.map((id) => ({ id, file: `${id}.brep`, format: "brep" }));
  for (const b of bodies) writeFileSync(join(scene, b.file), b.id);
  writeFileSync(join(scene, "manifest.json"), JSON.stringify({ version: 1, timestamp: "t", bodies }));
  sceneTools.clearHistory();
});

after(() => {
  process.env.PATH = originalPath;
  if (originalOutputDir === undefined) delete process.env.OCCTMCP_OUTPUT_DIR;
  else process.env.OCCTMCP_OUTPUT_DIR = originalOutputDir;
  rmSync(scene, { recursive: true, force: true });
  rmSync(root, { recursive: true, force: true });
});

describe("remove_body drops what the body leaves in the sidecars (#393, #395)", () => {
  it("drops its provenance record, its zones and the dimensions anchored on it, and nothing else", async () => {
    writeSidecars();
    const reply = text(await sceneTools.removeBody("beta"));
    assert.equal(reply, 'Removed body "beta" (file: beta.brep). Remaining: 2.');
    assert.deepEqual(ids(), ["alpha", "gamma"]);
    for (const name of NAMES) assert.deepEqual(read(name), fixture.afterRemovingBeta[name], name);
  });

  for (const name of NAMES) {
    it(`takes ${name}.json's lock for the change, and the file as it is when it has it`, async () => {
      writeSidecars();
      const release = await holdLock(join(scene, `${name}.lock`));
      let call;
      try {
        call = sceneTools.removeBody("beta");
        await sleep(500);
        assert.deepEqual(read(name), fixture.before[name], "changed while another writer held the lock");
        // What the other writer adds before it lets go.
        const theirs = structuredClone(fixture.before[name]);
        if (name === "provenance") theirs.theirs = theirs.beta;
        else if (name === "zones") theirs.zones.push({ ...theirs.zones[0], zoneId: "zone:beta#9", bodyId: "theirs" });
        else theirs.dimensions.push({ id: "dim_theirs", kind: "linear", anchors: { from: "sel:theirs#body" } });
        writeFileSync(path(name), JSON.stringify(theirs));
      } finally {
        await release();
      }
      assert.equal(text(await call), 'Removed body "beta" (file: beta.brep). Remaining: 2.');
      const after = read(name);
      const kept = {
        provenance: () => assert.ok(after.theirs && !after.beta, "their record is kept, beta's is dropped"),
        zones: () => assert.deepEqual(after.zones.map((z) => z.zoneId), ["zone:alpha#0", "zone:gamma#0", "zone:beta#9"]),
        annotations: () =>
          assert.deepEqual(after.dimensions.map((d) => d.id), ["dim_alpha", "dim_gamma", "dim_angle", "dim_theirs"]),
      };
      kept[name]();
    });
  }

  it("takes another spelling of the body's id as the body, in every sidecar (SecondMouseAU/OCCTMCP#392)", async () => {
    // `café` as one code point is the id; the call and nothing else spells it as `e` and an accent. The
    // Swift server's dictionary and `hasPrefix` take the two as one id, and so does this one.
    const nfc = "caf\u00e9";
    const nfd = "cafe\u0301";
    writeFileSync(join(scene, `${nfc}.brep`), nfc);
    const manifest = JSON.parse(readFileSync(join(scene, "manifest.json"), "utf-8"));
    manifest.bodies.push({ id: nfc, file: `${nfc}.brep`, format: "brep" });
    writeFileSync(join(scene, "manifest.json"), JSON.stringify(manifest));
    const zone = structuredClone(fixture.before.zones.zones[0]);
    writeFileSync(
      path("provenance"),
      JSON.stringify({ [nfc]: { sourceBodyId: "alpha", transform: { kind: "translate", offset: [1, 0, 0] } } })
    );
    writeFileSync(path("zones"), JSON.stringify({ version: 1, zones: [{ ...zone, zoneId: `zone:${nfc}#0`, bodyId: nfc }] }));
    writeFileSync(
      path("annotations"),
      JSON.stringify({
        version: 1,
        dimensions: [{ id: "dim_cafe", kind: "linear", anchors: { from: `sel:${nfc}#body`, to: `pick:${nfc}#1a2b3c4d` } }],
        primitives: [],
      })
    );
    const reply = text(await sceneTools.removeBody(nfd));
    assert.match(reply, /^Removed body "cafe\u0301" /);
    assert.deepEqual(read("provenance"), {});
    assert.deepEqual(read("zones").zones, []);
    assert.deepEqual(read("annotations").dimensions, []);
  });

  it("writes nothing when the body has no record", async () => {
    writeSidecars();
    const manifest = JSON.parse(readFileSync(join(scene, "manifest.json"), "utf-8"));
    manifest.bodies.push({ id: "delta", file: "delta.brep", format: "brep" });
    writeFileSync(join(scene, "manifest.json"), JSON.stringify(manifest));
    writeFileSync(join(scene, "delta.brep"), "delta");
    const before = NAMES.map(bytes);
    assert.equal(text(await sceneTools.removeBody("delta")), 'Removed body "delta" (file: delta.brep). Remaining: 3.');
    assert.deepEqual(NAMES.map(bytes), before, "a sidecar was rewritten for nothing");
  });

  it("makes no sidecar and no lock file where there is none", async () => {
    assert.equal(text(await sceneTools.removeBody("beta")), 'Removed body "beta" (file: beta.brep). Remaining: 2.');
    assert.deepEqual(sidecarFiles(), []);
  });

  for (const name of NAMES) {
    for (const [what, content] of [
      ["half a file", "{ half"],
      ["an empty file", ""],
      ["an array", "[]"],
      ["a number", "7"],
    ]) {
      it(`leaves a ${name}.json that is ${what} as it is, says so, and still changes the other two`, async () => {
        writeSidecars();
        writeFileSync(path(name), content);
        const reply = text(await sceneTools.removeBody("beta"));
        assert.deepEqual(ids(), ["alpha", "gamma"], "the body is removed all the same");
        assert.match(reply, /^Removed body "beta" \(file: beta\.brep\)\. Remaining: 2\. Warning: failed to update /);
        assert.match(reply, refusal(name));
        assert.equal(readFileSync(path(name), "utf-8"), content, "the file changed");
        for (const other of NAMES.filter((n) => n !== name)) {
          assert.deepEqual(read(other), fixture.afterRemovingBeta[other], `${other} was not cleaned`);
        }
      });
    }
  }

  // JSON that the Swift decoders refuse. The Node tools write back what they read, so they could
  // change such a file without losing a record, and still leave it as the Swift server does.
  for (const { sidecar: name, what, document } of fixture.unreadable) {
    it(`leaves a ${name}.json with ${what} as it is, says so, and still changes the other two`, async () => {
      writeSidecars();
      const odd = JSON.stringify(document);
      writeFileSync(path(name), odd);
      const reply = text(await sceneTools.removeBody("beta"));
      assert.deepEqual(ids(), ["alpha", "gamma"], "the body is removed all the same");
      assert.match(reply, new RegExp(`Warning: failed to update ${name}\\.json: `));
      assert.match(reply, refusal(name));
      assert.equal(readFileSync(path(name), "utf-8"), odd, "the file changed");
      for (const other of NAMES.filter((n) => n !== name)) {
        assert.deepEqual(read(other), fixture.afterRemovingBeta[other], `${other} was not cleaned`);
      }
    });
  }
});

describe("clear_scene drops what the bodies leave in the sidecars (#393, #395)", () => {
  for (const keepHistory of [false, true]) {
    it(`deletes provenance.json, empties the zones and the dimensions, and keeps the primitives (keepHistory ${keepHistory})`, async () => {
      writeSidecars();
      const reply = text(await sceneTools.clearScene(keepHistory));
      assert.equal(reply, `Cleared 3 bodies from scene.${keepHistory ? "" : " History reset."}`);
      assert.deepEqual(ids(), []);
      assert.equal(existsSync(path("provenance")), fixture.afterClearing.provenance !== null);
      for (const name of ["zones", "annotations"]) assert.deepEqual(read(name), fixture.afterClearing[name], name);
    });
  }

  for (const name of NAMES) {
    it(`leaves a ${name}.json it cannot read as it is, and says so`, async () => {
      writeSidecars();
      writeFileSync(path(name), "{ half");
      const reply = text(await sceneTools.clearScene(false));
      assert.deepEqual(ids(), []);
      assert.match(reply, new RegExp(`^Cleared 3 bodies from scene\\. History reset\\. Warning: failed to clear ${name}\\.json: `));
      assert.match(reply, refusal(name));
      assert.equal(readFileSync(path(name), "utf-8"), "{ half");
      for (const other of NAMES.filter((n) => n !== name)) {
        if (fixture.afterClearing[other] === null) assert.equal(existsSync(path(other)), false, other);
        else assert.deepEqual(read(other), fixture.afterClearing[other], other);
      }
    });
  }

  for (const { sidecar: name, what, document } of fixture.unreadable) {
    it(`leaves a ${name}.json with ${what} as it is, and says so`, async () => {
      writeSidecars();
      const odd = JSON.stringify(document);
      writeFileSync(path(name), odd);
      const reply = text(await sceneTools.clearScene(false));
      assert.deepEqual(ids(), []);
      assert.match(reply, new RegExp(`Warning: failed to clear ${name}\\.json: `));
      assert.match(reply, refusal(name));
      assert.equal(readFileSync(path(name), "utf-8"), odd, "the file changed");
    });
  }

  it("makes no sidecar and no lock file where there is none", async () => {
    await sceneTools.clearScene(false);
    assert.deepEqual(sidecarFiles(), []);
  });
});

/**
 * What the sidecars of `names` still hold, as the fixture's `kept` lists it: provenance keys, zone ids,
 * dimension ids, primitive ids. A file that is not there holds none (null for provenance).
 */
function held(names = NAMES) {
  const now = {};
  if (names.includes("provenance")) now.provenance = existsSync(path("provenance")) ? Object.keys(read("provenance")) : null;
  if (names.includes("zones")) now.zones = read("zones").zones.map((z) => z.zoneId);
  if (names.includes("annotations")) {
    const annotations = read("annotations");
    now.dimensions = annotations.dimensions.map((d) => d.id);
    now.primitives = annotations.primitives.map((p) => p.id);
  }
  return now;
}

const sorted = (list) => (list === null ? null : [...list].sort());

/** Asserts that the sidecars of `names` hold what `kept` lists. */
function assertKept(kept, names = NAMES) {
  const now = held(names);
  for (const key of Object.keys(now)) assert.deepEqual(sorted(now[key]), sorted(kept[key]), key);
}

describe("boolean_op with removeInputs drops what the removed inputs leave (#399)", () => {
  for (const { what, outputBodyId, kept } of fixture.removingInputs) {
    it(what, async () => {
      writeSidecars();
      const reply = text(await verbTools.booleanOp("union", "alpha", "beta", outputBodyId, true));
      assert.match(reply, /^Boolean union\(alpha, beta\) → "[^"]+" \([^)]+\); inputs removed\./);
      assert.doesNotMatch(reply, /Warning/);
      assert.deepEqual(ids(), ["gamma", outputBodyId]);
      assertKept(kept);
    });
  }

  for (const removeInputs of [false, undefined]) {
    it(`leaves every record when the inputs stay (removeInputs ${removeInputs})`, async () => {
      writeSidecars();
      const before = NAMES.map(bytes);
      const reply = text(await verbTools.booleanOp("union", "alpha", "beta", "delta", removeInputs));
      assert.match(reply, /^Boolean union\(alpha, beta\) → "delta" /);
      assert.deepEqual(ids(), ["alpha", "beta", "gamma", "delta"]);
      assert.deepEqual(NAMES.map(bytes), before, "a sidecar was rewritten");
    });
  }

  it("leaves the records alone when the verb fails", async () => {
    writeSidecars();
    writeFileSync(join(scene, "alpha.brep"), "FAIL");
    const before = NAMES.map(bytes);
    const reply = text(await verbTools.booleanOp("union", "alpha", "beta", "delta", true));
    assert.match(reply, /^occtkit boolean failed\./);
    assert.deepEqual(ids(), ["alpha", "beta", "gamma"]);
    assert.deepEqual(NAMES.map(bytes), before, "a sidecar was rewritten by a call that failed");
  });

  it("leaves the records alone when the scene refuses the write", async () => {
    writeSidecars();
    // The verb changes the first input while it runs, so the write is refused and the inputs stay.
    writeFileSync(join(scene, "alpha.brep"), "CHANGE");
    const before = NAMES.map(bytes);
    const reply = text(await verbTools.booleanOp("union", "alpha", "beta", "delta", true));
    assert.match(reply, /changed while the tool ran/);
    assert.deepEqual(ids(), ["alpha", "beta", "gamma"]);
    assert.deepEqual(NAMES.map(bytes), before, "a sidecar was rewritten by a call that was refused");
  });

  it("makes no sidecar and no lock file where there is none", async () => {
    const reply = text(await verbTools.booleanOp("union", "alpha", "beta", "delta", true));
    assert.doesNotMatch(reply, /Warning/);
    assert.deepEqual(ids(), ["gamma", "delta"]);
    assert.deepEqual(sidecarFiles(), []);
  });

  for (const name of NAMES) {
    it(`leaves a ${name}.json it cannot read as it is, says so, and still changes the other two`, async () => {
      writeSidecars();
      writeFileSync(path(name), "{ half");
      const reply = text(await verbTools.booleanOp("union", "alpha", "beta", "delta", true));
      assert.deepEqual(ids(), ["gamma", "delta"], "the inputs are removed all the same");
      assert.match(reply, new RegExp(`inputs removed\\. Warning: failed to update ${name}\\.json: `));
      assert.match(reply, refusal(name));
      assert.equal(readFileSync(path(name), "utf-8"), "{ half", "the file changed");
      assertKept(fixture.removingInputs[0].kept, NAMES.filter((n) => n !== name));
    });
  }

  for (const name of NAMES) {
    it(`takes ${name}.json's lock for the change`, async () => {
      writeSidecars();
      const release = await holdLock(join(scene, `${name}.lock`));
      let call;
      try {
        call = verbTools.booleanOp("union", "alpha", "beta", "delta", true);
        await sleep(500);
        assert.deepEqual(read(name), fixture.before[name], "changed while another writer held the lock");
      } finally {
        await release();
      }
      assert.doesNotMatch(text(await call), /Warning/);
      assert.deepEqual(ids(), ["gamma", "delta"]);
      assertKept(fixture.removingInputs[0].kept);
    });
  }
});

describe("rename_body moves what the body has in the sidecars (#400)", () => {
  const { bodyId, newBodyId, after: renamed, staleUnderTheNewId: stale } = fixture.renaming;
  const reply = `Renamed "${bodyId}" → "${newBodyId}".`;

  it("moves its record, its zones and its anchors, and the source of the records made from it", async () => {
    writeSidecars();
    assert.equal(text(await sceneTools.renameBody(bodyId, newBodyId)), reply);
    assert.deepEqual(ids(), ["alpha", newBodyId, "gamma"]);
    for (const name of NAMES) assert.deepEqual(read(name), renamed[name], name);
  });

  it("drops what a body that is gone left under the new id, so the moved records are the body's alone", async () => {
    writeSidecars();
    const provenance = read("provenance");
    Object.assign(provenance, stale.provenance);
    writeFileSync(path("provenance"), JSON.stringify(provenance));
    const zones = read("zones");
    zones.zones.push(...stale.zones);
    writeFileSync(path("zones"), JSON.stringify(zones));
    const annotations = read("annotations");
    annotations.dimensions.push(...stale.dimensions);
    writeFileSync(path("annotations"), JSON.stringify(annotations));
    assert.equal(text(await sceneTools.renameBody(bodyId, newBodyId)), reply);
    for (const name of NAMES) assert.deepEqual(read(name), renamed[name], name);
  });

  it("gives a body with no record none, and writes nothing", async () => {
    writeSidecars();
    const manifest = JSON.parse(readFileSync(join(scene, "manifest.json"), "utf-8"));
    manifest.bodies.push({ id: "ghost", file: "ghost.brep", format: "brep" });
    writeFileSync(join(scene, "manifest.json"), JSON.stringify(manifest));
    const before = NAMES.map(bytes);
    assert.equal(text(await sceneTools.renameBody("ghost", "spirit")), 'Renamed "ghost" → "spirit".');
    assert.deepEqual(ids(), ["alpha", "beta", "gamma", "spirit"]);
    assert.deepEqual(NAMES.map(bytes), before, "a sidecar was rewritten for nothing");
  });

  it("makes no sidecar and no lock file where there is none", async () => {
    assert.equal(text(await sceneTools.renameBody(bodyId, newBodyId)), reply);
    assert.deepEqual(sidecarFiles(), []);
  });

  it("leaves the sidecars alone when the rename is refused", async () => {
    writeSidecars();
    const before = NAMES.map(bytes);
    assert.match(text(await sceneTools.renameBody(bodyId, "alpha")), /^Cannot rename: a body with id "alpha" already exists\./);
    assert.equal(text(await sceneTools.renameBody("nobody", newBodyId)), "Body not found: nobody");
    assert.match(text(await sceneTools.renameBody(bodyId, "")), /^rename_body: /);
    assert.deepEqual(ids(), ["alpha", "beta", "gamma"]);
    assert.deepEqual(NAMES.map(bytes), before, "a sidecar was rewritten by a call that was refused");
  });

  for (const name of NAMES) {
    it(`takes ${name}.json's lock for the change, and changes the file as it is when it has it`, async () => {
      writeSidecars();
      const release = await holdLock(join(scene, `${name}.lock`));
      let call;
      try {
        call = sceneTools.renameBody(bodyId, newBodyId);
        await sleep(500);
        assert.deepEqual(read(name), fixture.before[name], "changed while another writer held the lock");
        // What the other writer adds before it lets go: a zone, a dimension and a record of beta's.
        const theirs = structuredClone(fixture.before[name]);
        if (name === "provenance") theirs.theirs = { sourceBodyId: "beta", transform: { kind: "translate", offset: [1, 0, 0] } };
        else if (name === "zones") theirs.zones.push({ ...theirs.zones[0], zoneId: "zone:beta#9", bodyId: "beta", index: 9 });
        else theirs.dimensions.push({ id: "dim_theirs", kind: "linear", anchors: { from: "sel:beta#body" } });
        writeFileSync(path(name), JSON.stringify(theirs));
      } finally {
        await release();
      }
      assert.equal(text(await call), reply);
      const now = read(name);
      const check = {
        provenance: () => assert.equal(now.theirs.sourceBodyId, newBodyId),
        zones: () => {
          const ours = now.zones.find((z) => z.index === 9);
          assert.deepEqual([ours.zoneId, ours.bodyId], [`zone:${newBodyId}#9`, newBodyId]);
        },
        annotations: () =>
          assert.equal(now.dimensions.find((d) => d.id === "dim_theirs").anchors.from, `sel:${newBodyId}#body`),
      };
      check[name]();
    });
  }

  it("takes another spelling of the body's id as the body, in every sidecar (SecondMouseAU/OCCTMCP#392)", async () => {
    const nfc = "café";
    const nfd = "café";
    writeFileSync(join(scene, `${nfc}.brep`), nfc);
    const manifest = JSON.parse(readFileSync(join(scene, "manifest.json"), "utf-8"));
    manifest.bodies.push({ id: nfc, file: `${nfc}.brep`, format: "brep" });
    writeFileSync(join(scene, "manifest.json"), JSON.stringify(manifest));
    const zone = structuredClone(fixture.before.zones.zones[0]);
    writeFileSync(
      path("provenance"),
      JSON.stringify({
        [nfc]: { sourceBodyId: "alpha", transform: { kind: "translate", offset: [1, 0, 0] } },
        made: { sourceBodyId: nfc, transform: { kind: "translate", offset: [2, 0, 0] } },
      })
    );
    writeFileSync(path("zones"), JSON.stringify({ version: 1, zones: [{ ...zone, zoneId: `zone:${nfc}#0`, bodyId: nfc }] }));
    writeFileSync(
      path("annotations"),
      JSON.stringify({
        version: 1,
        dimensions: [{ id: "dim_cafe", kind: "linear", anchors: { from: `sel:${nfc}#body`, to: `pick:${nfc}#1a2b3c4d` } }],
        primitives: [],
      })
    );
    // The call spells the id one way, the files another, and the manifest a third (as the scene was written).
    assert.equal(text(await sceneTools.renameBody(nfd, "tea")), `Renamed "${nfd}" → "tea".`);
    assert.deepEqual(Object.keys(read("provenance")).sort(), ["made", "tea"]);
    assert.equal(read("provenance").made.sourceBodyId, "tea");
    assert.deepEqual(read("zones").zones.map((z) => [z.zoneId, z.bodyId]), [["zone:tea#0", "tea"]]);
    assert.deepEqual(read("annotations").dimensions[0].anchors, { from: "sel:tea#body", to: "pick:tea#1a2b3c4d" });
  });

  it("keeps a zone id of another shape, and moves the body", async () => {
    writeSidecars();
    const zones = read("zones");
    zones.zones[1].zoneId = "by-hand";
    writeFileSync(path("zones"), JSON.stringify(zones));
    await sceneTools.renameBody(bodyId, newBodyId);
    const now = read("zones").zones;
    assert.deepEqual(now.map((z) => [z.zoneId, z.bodyId]), [
      ["zone:alpha#0", "alpha"],
      ["by-hand", newBodyId],
      ["zone:delta#1", newBodyId],
      ["zone:gamma#0", "gamma"],
    ]);
  });

  for (const name of NAMES) {
    for (const [what, content] of [
      ["half a file", "{ half"],
      ["an empty file", ""],
      ["an array", "[]"],
    ]) {
      it(`leaves a ${name}.json that is ${what} as it is, says so, and still changes the other two`, async () => {
        writeSidecars();
        writeFileSync(path(name), content);
        const answer = text(await sceneTools.renameBody(bodyId, newBodyId));
        assert.deepEqual(ids(), ["alpha", newBodyId, "gamma"], "the body is renamed all the same");
        assert.ok(answer.startsWith(`${reply} Warning: failed to update ${name}.json: `), answer);
        assert.match(answer, refusal(name));
        assert.equal(readFileSync(path(name), "utf-8"), content, "the file changed");
        for (const other of NAMES.filter((n) => n !== name)) assert.deepEqual(read(other), renamed[other], `${other} was not changed`);
      });
    }
  }

  for (const { sidecar: name, what, document } of fixture.unreadable) {
    it(`leaves a ${name}.json with ${what} as it is, says so, and still changes the other two`, async () => {
      writeSidecars();
      const odd = JSON.stringify(document);
      writeFileSync(path(name), odd);
      const answer = text(await sceneTools.renameBody(bodyId, newBodyId));
      assert.deepEqual(ids(), ["alpha", newBodyId, "gamma"], "the body is renamed all the same");
      assert.match(answer, new RegExp(`Warning: failed to update ${name}\\.json: `));
      assert.match(answer, refusal(name));
      assert.equal(readFileSync(path(name), "utf-8"), odd, "the file changed");
      for (const other of NAMES.filter((n) => n !== name)) assert.deepEqual(read(other), renamed[other], `${other} was not changed`);
    });
  }
});

describe("rename_body gives the graphs made from the body its new id (#402)", () => {
  const { bodyId, newBodyId, graphs } = fixture.renaming;
  const manifest = () => JSON.parse(readFileSync(join(scene, "manifest.json"), "utf-8"));
  const withGraphs = (list) => writeFileSync(join(scene, "manifest.json"), JSON.stringify({ ...manifest(), graphs: list }));

  it("in the write that renames the body, and leaves the other graphs as they were", async () => {
    withGraphs(graphs.before);
    assert.equal(text(await sceneTools.renameBody(bodyId, newBodyId)), `Renamed "${bodyId}" → "${newBodyId}".`);
    assert.deepEqual(ids(), ["alpha", newBodyId, "gamma"]);
    assert.deepEqual(manifest().graphs, graphs.after);
  });

  it("takes another spelling of the body's id as the body (SecondMouseAU/OCCTMCP#392)", async () => {
    const composed = "caf\u00e9";
    const decomposed = "cafe\u0301";
    const scene0 = manifest();
    scene0.bodies[1].id = composed;
    writeFileSync(join(scene, "manifest.json"), JSON.stringify(scene0));
    withGraphs([{ id: "g", file: "g.json", sourceBodyId: decomposed }]);
    await sceneTools.renameBody(composed, newBodyId);
    assert.deepEqual(manifest().graphs, [{ id: "g", file: "g.json", sourceBodyId: newBodyId }]);
  });

  it("leaves the graphs alone when the rename is refused", async () => {
    withGraphs(graphs.before);
    await sceneTools.renameBody(bodyId, "alpha");
    await sceneTools.renameBody("nobody", newBodyId);
    assert.deepEqual(manifest().graphs, graphs.before);
  });

  it("adds no graphs to a manifest that has none", async () => {
    await sceneTools.renameBody(bodyId, newBodyId);
    assert.equal("graphs" in manifest(), false);
  });
});

describe("the cleanup leaves the records of a body that holds the id again (#404)", () => {
  /** The scene as another call left it between the manifest's lock and the sidecar's. */
  const setScene = (bodyIds) =>
    writeFileSync(
      join(scene, "manifest.json"),
      JSON.stringify({ version: 1, timestamp: "t", bodies: bodyIds.map((id) => ({ id, file: `${id}.brep`, format: "brep" })) })
    );

  for (const { what, dropping, scene: bodyIds, kept } of fixture.held) {
    it(what, async () => {
      writeSidecars();
      setScene(bodyIds);
      assert.equal(await sidecars.dropSidecarRecords(dropping ?? undefined), "");
      assertKept(kept);
    });
  }

  it("writes nothing when every body it was to drop is held again", async () => {
    writeSidecars();
    const before = NAMES.map(bytes);
    assert.equal(await sidecars.dropSidecarRecords(["beta"]), "");
    assert.deepEqual(NAMES.map(bytes), before, "a sidecar was rewritten for nothing");
  });

  it("takes another spelling of an id the scene holds as that body (SecondMouseAU/OCCTMCP#392)", async () => {
    writeSidecars();
    const provenance = read("provenance");
    provenance["cafe\u0301"] = provenance.beta;
    writeFileSync(path("provenance"), JSON.stringify(provenance));
    setScene(["alpha", "caf\u00e9"]);
    assert.equal(await sidecars.dropSidecarRecords(["cafe\u0301", "beta"]), "");
    assert.deepEqual(Object.keys(read("provenance")).sort(), ["alpha-mirror", "cafe\u0301", "gamma"]);
  });

  it("takes a scene with no manifest, or one that cannot be read, as a scene with no body", async () => {
    for (const manifest of [undefined, "{ half", "[]", '{"bodies":7}']) {
      writeSidecars();
      if (manifest === undefined) rmSync(join(scene, "manifest.json"));
      else writeFileSync(join(scene, "manifest.json"), manifest);
      assert.equal(await sidecars.dropSidecarRecords(["beta"]), "");
      for (const name of NAMES) assert.deepEqual(read(name), fixture.afterRemovingBeta[name], `${name} with ${manifest}`);
    }
  });

  for (const name of NAMES) {
    it(`reads the scene once it holds ${name}.json's lock, not before`, async () => {
      writeSidecars();
      setScene(["alpha", "gamma"]);
      const release = await holdLock(join(scene, `${name}.lock`));
      let done = false;
      const dropping = sidecars.dropSidecarRecords(["beta"]).finally(() => (done = true));
      await sleep(300);
      assert.equal(done, false, "the cleanup did not wait for the lock");
      // Another call takes the freed id while the cleanup waits.
      setScene(["alpha", "beta", "gamma"]);
      await release();
      assert.equal(await dropping, "");
      // The files before the locked one were cleaned while the id was free; it and those after were not.
      const index = NAMES.indexOf(name);
      for (const [i, other] of NAMES.entries()) {
        const want = i < index ? fixture.afterRemovingBeta[other] : fixture.before[other];
        assert.deepEqual(read(other), want, other);
      }
    });
  }

  describe("rename_body", () => {
    const { bodyId, newBodyId, after: renamed, notStillRenamed, stillMoved } = fixture.renaming;

    for (const { what, scene: bodyIds } of stillMoved) {
      it(`moves the records all the same when ${what}`, async () => {
        writeSidecars();
        setScene(bodyIds);
        assert.equal(await sidecars.renameSidecarRecords(bodyId, newBodyId), "");
        for (const name of NAMES) assert.deepEqual(read(name), renamed[name], name);
      });
    }

    for (const { what, scene: bodyIds } of notStillRenamed) {
      it(`moves nothing when ${what}`, async () => {
        writeSidecars();
        setScene(bodyIds);
        const before = NAMES.map(bytes);
        assert.equal(await sidecars.renameSidecarRecords(bodyId, newBodyId), "");
        assert.deepEqual(NAMES.map(bytes), before, "a sidecar was rewritten");
      });
    }

    it("still names a file it cannot read when it moves nothing", async () => {
      writeSidecars();
      // JSON, so that it is the reading of its records that refuses it, not the parse.
      writeFileSync(path("zones"), "[]");
      const reply = await sidecars.renameSidecarRecords(bodyId, newBodyId);
      assert.match(reply, /^ Warning: failed to update zones\.json: /);
      assert.match(reply, refusal("zones"));
    });

    for (const name of NAMES) {
      it(`reads the scene once it holds ${name}.json's lock, not before`, async () => {
        writeSidecars();
        setScene(["alpha", newBodyId, "gamma"]);
        const release = await holdLock(join(scene, `${name}.lock`));
        let done = false;
        const renaming = sidecars.renameSidecarRecords(bodyId, newBodyId).finally(() => (done = true));
        await sleep(300);
        assert.equal(done, false, "the rename did not wait for the lock");
        // Another call adds a body under the old id while the rename waits.
        setScene(["alpha", newBodyId, "gamma", bodyId]);
        await release();
        assert.equal(await renaming, "");
        const index = NAMES.indexOf(name);
        for (const [i, other] of NAMES.entries()) {
          assert.deepEqual(read(other), i < index ? renamed[other] : fixture.before[other], other);
        }
      });
    }
  });
});

describe("what an anchor becomes when its body is renamed (#400)", () => {
  for (const { anchor, bodyId, newBodyId, renamed } of fixture.anchorRenames) {
    it(`${anchor} of "${bodyId}" renamed "${newBodyId}" is ${renamed === null ? "left alone" : renamed}`, () => {
      assert.equal(sidecars.renamedAnchor(anchor, bodyId, newBodyId) ?? null, renamed);
    });
  }
});

describe("which anchor names which body (#393, #395)", () => {
  for (const { anchor, bodyId, names } of fixture.anchors) {
    it(`${anchor} ${names ? "names" : "does not name"} "${bodyId}"`, () => {
      assert.equal(sidecars.anchorNamesBody(anchor, bodyId), names);
    });
  }
});

describe("a dimension on a named picked point follows the body its anchorBodies names (#399)", () => {
  // `café` as one code point, and as `e` with an accent: one id to the Swift server, and to this one.
  const composed = "caf\u00e9";
  const decomposed = "cafe\u0301";
  const setScene = (bodyIds) =>
    writeFileSync(
      join(scene, "manifest.json"),
      JSON.stringify({ version: 1, bodies: bodyIds.map((id) => ({ id, file: `${id}.brep`, format: "brep" })) })
    );
  const named = (bodies, anchors = { from: "sel:gamma#vertex[0]", to: "corner" }) => ({
    id: "dim_named",
    kind: "linear",
    anchors,
    ...(bodies === undefined ? {} : { anchorBodies: bodies }),
  });
  const write = (dimension) =>
    writeFileSync(path("annotations"), JSON.stringify({ version: 1, dimensions: [dimension], primitives: [] }));
  const dimensions = () => read("annotations").dimensions;

  it("drops it with the body, whatever the spelling of the id", async () => {
    write(named({ to: decomposed }));
    assert.equal(await sidecars.dropSidecarRecords([composed]), "");
    assert.deepEqual(dimensions(), []);
  });

  it("keeps it when the body named is another", async () => {
    setScene(["beta", "gamma"]);
    write(named({ to: "beta" }));
    assert.equal(await sidecars.dropSidecarRecords(["alpha"]), "");
    assert.deepEqual(dimensions(), [named({ to: "beta" })]);
  });

  it("gives it the body's new id, whatever the spelling of the old one", async () => {
    write(named({ to: decomposed }));
    assert.equal(await sidecars.renameSidecarRecords(composed, "delta"), "");
    assert.deepEqual(dimensions(), [named({ to: "delta" })]);
  });

  it("leaves the entry of another body as it is when a body is renamed", async () => {
    setScene(["alpha", "delta", "gamma"]);
    write(named({ to: "gamma" }, { from: "sel:beta#vertex[0]", to: "corner" }));
    assert.equal(await sidecars.renameSidecarRecords("beta", "delta"), "");
    assert.deepEqual(dimensions(), [named({ to: "gamma" }, { from: "sel:delta#vertex[0]", to: "corner" })]);
  });

  it("keeps it through a clear when the scene has its bodies again, whatever the spelling", async () => {
    setScene(["gamma", composed]);
    write(named({ to: decomposed }));
    assert.equal(await sidecars.dropSidecarRecords(undefined), "");
    assert.deepEqual(dimensions(), [named({ to: decomposed })]);
  });

  it("drops it in a clear when the body its entry names is not in the scene", async () => {
    setScene(["gamma"]);
    write(named({ to: "beta" }));
    assert.equal(await sidecars.dropSidecarRecords(undefined), "");
    assert.deepEqual(dimensions(), []);
  });

  it("drops it in a clear when an entry is for a role the dimension has no anchor for", async () => {
    // `corner` is on no body the file says, so the dimension is not wholly on bodies of the scene.
    setScene(["gamma", "beta"]);
    write(named({ apex: "beta" }));
    assert.equal(await sidecars.dropSidecarRecords(undefined), "");
    assert.deepEqual(dimensions(), []);
  });

  it("takes no notice of an entry for a role the dimension has no anchor for", async () => {
    setScene(["alpha", "gamma", "delta"]);
    write(named({ apex: "beta" }));
    assert.equal(await sidecars.dropSidecarRecords(["beta"]), "");
    assert.equal(await sidecars.renameSidecarRecords("beta", "delta"), "");
    assert.deepEqual(dimensions(), [named({ apex: "beta" })]);
  });

  // A point picked on `beta` under an id that reads as a point of `alpha`: the entry says where it is.
  const misnamed = (body) => named({ to: body }, { from: "sel:gamma#vertex[0]", to: "pick:alpha#mine" });

  it("goes by the entry, not by what the anchor's id reads as, when a body is dropped", async () => {
    setScene(["gamma"]);
    write(misnamed("beta"));
    assert.equal(await sidecars.dropSidecarRecords(["alpha"]), "");
    assert.deepEqual(dimensions(), [misnamed("beta")]);
    assert.equal(await sidecars.dropSidecarRecords(["beta"]), "");
    assert.deepEqual(dimensions(), []);
  });

  it("goes by the entry, not by what the anchor's id reads as, when a body is renamed", async () => {
    setScene(["gamma", "delta"]);
    write(misnamed("beta"));
    assert.equal(await sidecars.renameSidecarRecords("alpha", "delta"), "");
    assert.deepEqual(dimensions(), [misnamed("beta")]);
    // The id is a name and no more: it is kept, and the entry is what changes.
    assert.equal(await sidecars.renameSidecarRecords("beta", "delta"), "");
    assert.deepEqual(dimensions(), [misnamed("delta")]);
  });

  it("keeps the id of an anchor that has an entry, even one that names the renamed body", async () => {
    const both = (body) => named({ to: body }, { from: "sel:gamma#vertex[0]", to: "pick:beta#1a2b3c4d" });
    setScene(["gamma", "delta"]);
    write(both("beta"));
    assert.equal(await sidecars.renameSidecarRecords("beta", "delta"), "");
    assert.deepEqual(dimensions(), [both("delta")]);
  });

  it("goes by the entry, not by what the anchor's id reads as, in a clear", async () => {
    setScene(["gamma", "alpha"]);
    write(misnamed("beta"));
    assert.equal(await sidecars.dropSidecarRecords(undefined), "");
    assert.deepEqual(dimensions(), []);
  });

  it("does not take an entry called after something every object has for one", async () => {
    setScene(["gamma", "delta"]);
    const inherited = (body) => ({ id: "dim_named", kind: "linear", anchors: { constructor: `sel:${body}#body` } });
    write(inherited("beta"));
    assert.equal(await sidecars.renameSidecarRecords("beta", "delta"), "");
    assert.deepEqual(dimensions(), [inherited("delta")]);
    assert.equal(await sidecars.dropSidecarRecords(["delta"]), "");
    assert.deepEqual(dimensions(), [inherited("delta")]);
    setScene(["gamma"]);
    assert.equal(await sidecars.dropSidecarRecords(["delta"]), "");
    assert.deepEqual(dimensions(), []);
  });

  it("takes a null anchorBodies as none, and leaves the file as it is", async () => {
    setScene(["alpha", "gamma"]);
    write(named(null));
    const before = bytes("annotations");
    assert.equal(await sidecars.dropSidecarRecords(["beta"]), "");
    assert.deepEqual(bytes("annotations"), before);
  });
});
