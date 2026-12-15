/**
 * What remove_body and clear_scene leave in zones.json, provenance.json and annotations.json
 * (SecondMouseAU/OCCTMCP#393, #395).
 *
 * The Node server never writes those files, but a scene directory can be shared with a Swift server,
 * so the two tools drop the records of what is gone, by the rule both servers are held to in
 * tests/fixtures/removed-body-sidecars.json (the Swift one is RemovedBodySidecarTests.swift), under
 * the same locks, and leave a file they cannot read as it is.
 *
 * Run with:  node --test tests/unit/
 */

import { describe, it, before, after, beforeEach } from "node:test";
import assert from "node:assert/strict";
import { existsSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";
import { holdLock } from "./helpers/manifest-lock.mjs";

const fixture = JSON.parse(readFileSync(new URL("../fixtures/removed-body-sidecars.json", import.meta.url), "utf-8"));
const NAMES = ["provenance", "zones", "annotations"];

let scene;
let originalOutputDir;
let sceneTools;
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
  originalOutputDir = process.env.OCCTMCP_OUTPUT_DIR;
  scene = mkdtempSync(join(tmpdir(), "occtmcp-sidecars-init-"));
  process.env.OCCTMCP_OUTPUT_DIR = scene;
  sceneTools = await import("../../dist/scene-tools.js");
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
  if (originalOutputDir === undefined) delete process.env.OCCTMCP_OUTPUT_DIR;
  else process.env.OCCTMCP_OUTPUT_DIR = originalOutputDir;
  rmSync(scene, { recursive: true, force: true });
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

describe("which anchor names which body (#393, #395)", () => {
  for (const { anchor, bodyId, names } of fixture.anchors) {
    it(`${anchor} ${names ? "names" : "does not name"} "${bodyId}"`, () => {
      assert.equal(sidecars.anchorNamesBody(anchor, bodyId), names);
    });
  }
});
