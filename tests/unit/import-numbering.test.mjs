/**
 * A second `import_file` of the same thing adds a second set of bodies (SecondMouseAU/OCCTMCP#378).
 *
 * The fake "occtkit" names bodies as the real verbs do, whatever the scene already holds: `import`
 * calls its body `<idPrefix>_0`, `idPrefix` being "imported" when none is sent, and walks a STEP
 * assembly as `<idPrefix>_0`, `_1` and so on, one number per node with or without a shape;
 * `load-brep` calls its one body `id`, or the file's name up to its first dot. It waits while
 * `FAKE_OCCTKIT_GATE` names a directory with no "release" in it, and prints messages around its
 * report as OCCT does when `FAKE_OCCTKIT_NOISE` is 1.
 *
 * Run with:  node --test tests/unit/
 */

import { describe, it, before, after, beforeEach } from "node:test";
import assert from "node:assert/strict";
import {
  chmodSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, join } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";

const FAKE_OCCTKIT_SOURCE = `#!/usr/bin/env node
const { existsSync, readFileSync, writeFileSync } = require("node:fs");
const { basename, join } = require("node:path");

const [verb, requestPath] = process.argv.slice(2);
const req = JSON.parse(readFileSync(requestPath, "utf-8"));
const source = readFileSync(req.inputPath ?? req.inputBrep, "utf-8");
const bodies = [];
const write = (id, extra = {}) => {
  writeFileSync(join(req.emitManifest, id + ".brep"), source + " as " + id);
  bodies.push({ id, file: id + ".brep", format: "brep", ...extra });
};

async function main() {
  let report;
  if (verb === "load-brep") {
    const id = req.id ?? basename(req.inputBrep).split(".")[0];
    write(id);
    report = { bodyId: id, isValid: true, faceCount: 6 };
  } else {
    const prefix = req.idPrefix ?? "imported";
    let assembly = null;
    if (req.preserveAssembly) {
      const leaf = (n) => ({ id: prefix + "_" + n, name: "part" + n, children: [] });
      write(prefix + "_1", { name: "part1" });
      write(prefix + "_2", { name: "part2" });
      const root = { id: prefix + "_0", name: "root", children: [leaf(1), leaf(2)] };
      assembly = { rootId: prefix + "_root", components: [root] };
    } else {
      write(prefix + "_0");
    }
    report = { addedBodyIds: bodies.map((b) => b.id), assembly, warnings: [] };
  }
  writeFileSync(
    join(req.emitManifest, "manifest.json"),
    JSON.stringify({ version: 1, timestamp: "t", bodies }),
  );
  const gate = process.env.FAKE_OCCTKIT_GATE;
  if (gate) {
    writeFileSync(join(gate, "started-" + process.pid), "");
    for (let waited = 0; !existsSync(join(gate, "release")); waited += 10) {
      if (waited > 20000) process.exit(9);
      await new Promise((done) => setTimeout(done, 10));
    }
  }
  const noise = process.env.FAKE_OCCTKIT_NOISE === "1";
  // OCCT's own messages: coloured, on stdout, and free to hold braces.
  if (noise) process.stdout.write("\\x1b[32;1mMessage: read {tetrahedron} {}\\x1b[0m\\n");
  process.stdout.write(JSON.stringify(report, null, 2) + "\\n");
  if (noise) process.stdout.write("\\x1b[32;1mMessage: done {tetrahedron}\\x1b[0m\\n");
}
main();
`;

let binDir;
let sources;
let scene;
let originalPath;
let originalOutputDir;
let verb;
let sceneTools;

const text = (r) => r.content[0].text;
const manifest = () => JSON.parse(readFileSync(join(scene, "manifest.json"), "utf-8"));
const ids = () => manifest().bodies.map((b) => b.id);
const content = (file) => readFileSync(join(scene, file), "utf-8");
const bodyFiles = () =>
  readdirSync(scene).filter((name) => name.endsWith(".brep")).sort();
/** The report the verb printed, after the tool's summary line. */
const report = (reply) => JSON.parse(reply.slice(reply.indexOf("\n\n") + 2));
/** A file to import, holding its own name. */
function source(name) {
  const path = join(sources, name);
  writeFileSync(path, name);
  return path;
}

before(async () => {
  binDir = mkdtempSync(join(tmpdir(), "occtmcp-numbering-bin-"));
  sources = mkdtempSync(join(tmpdir(), "occtmcp-numbering-sources-"));
  writeFileSync(join(binDir, "occtkit"), FAKE_OCCTKIT_SOURCE);
  chmodSync(join(binDir, "occtkit"), 0o755);
  originalPath = process.env.PATH;
  originalOutputDir = process.env.OCCTMCP_OUTPUT_DIR;
  process.env.PATH = binDir + delimiter + originalPath;
  verb = await import("../../dist/verb-tools.js");
  sceneTools = await import("../../dist/scene-tools.js");
});

beforeEach(() => {
  if (scene) rmSync(scene, { recursive: true, force: true });
  scene = mkdtempSync(join(tmpdir(), "occtmcp-numbering-scene-"));
  process.env.OCCTMCP_OUTPUT_DIR = scene;
  sceneTools.clearHistory();
});

after(() => {
  process.env.PATH = originalPath;
  if (originalOutputDir === undefined) delete process.env.OCCTMCP_OUTPUT_DIR;
  else process.env.OCCTMCP_OUTPUT_DIR = originalOutputDir;
  for (const dir of [binDir, sources, scene]) rmSync(dir, { recursive: true, force: true });
});

describe("import_file numbers past the ids the scene has (#378)", () => {
  for (const format of ["stl", "obj", "step", "iges"]) {
    it(`a second ${format} without idPrefix adds a second body, and the report names it`, async () => {
      await verb.importFile(source(`first.${format}`));
      const reply = text(await verb.importFile(source(`second.${format}`)));

      assert.match(reply, /^Imported 1 bodies via import: imported_1\.\n/);
      assert.doesNotMatch(reply, /Skipped/);
      assert.deepEqual(report(reply).addedBodyIds, ["imported_1"]);
      assert.deepEqual(ids(), ["imported_0", "imported_1"]);
      assert.deepEqual(manifest().bodies.map((b) => b.file), ["imported_0.brep", "imported_1.brep"]);
      assert.equal(content("imported_0.brep"), `first.${format} as imported_0`);
      // The second file's geometry, under the number it was given.
      assert.equal(content("imported_1.brep"), `second.${format} as imported_0`);
    });
  }

  it("takes the first number the scene does not have", async () => {
    for (let i = 0; i < 3; i++) await verb.importFile(source("scan.stl"));
    assert.deepEqual(ids(), ["imported_0", "imported_1", "imported_2"]);
    await sceneTools.removeBody("imported_1");
    await verb.importFile(source("scan.stl"));
    assert.deepEqual(ids(), ["imported_0", "imported_2", "imported_1"]);
  });

  it("numbers past a given idPrefix too", async () => {
    await verb.importFile(source("scan.stl"), undefined, "part_7");
    const reply = text(await verb.importFile(source("scan.stl"), undefined, "part_7"));
    assert.deepEqual(report(reply).addedBodyIds, ["part_7_1"]);
    assert.deepEqual(ids(), ["part_7_0", "part_7_1"]);
  });

  it("moves a STEP assembly's numbers up together, in the scene and in its tree", async () => {
    const assembly = () => verb.importFile(source("assy.step"), undefined, undefined, true);
    await assembly();
    const reply = text(await assembly());

    // The nodes are _0 (no shape, so no body), _1 and _2, and the scene has _1 and _2. They move up
    // by 3, the smallest step that puts none of them, the shapeless one included, on a body's id.
    assert.deepEqual(ids(), ["imported_1", "imported_2", "imported_4", "imported_5"]);
    assert.match(reply, /^Imported 2 bodies via import: imported_4, imported_5\.\n/);
    const made = report(reply);
    assert.deepEqual(made.addedBodyIds, ["imported_4", "imported_5"]);
    assert.equal(made.assembly.rootId, "imported_root");
    const [root] = made.assembly.components;
    assert.deepEqual([root.id, ...root.children.map((c) => c.id)], ["imported_3", "imported_4", "imported_5"]);
    assert.deepEqual(manifest().bodies.slice(2).map((b) => b.name), ["part1", "part2"]);
    assert.equal(content("imported_4.brep"), "assy.step as imported_1");
    assert.equal(content("imported_5.brep"), "assy.step as imported_2");
  });

  it("gives no node of a STEP tree the id of another import's body", async () => {
    await verb.importFile(source("mesh.stl"));
    const made = report(text(await verb.importFile(source("assy.step"), undefined, undefined, true)));

    // Only the tree's root, which has no body, would have had the STL body's id.
    const [root] = made.assembly.components;
    assert.deepEqual([root.id, ...root.children.map((c) => c.id)], ["imported_1", "imported_2", "imported_3"]);
    assert.deepEqual(made.addedBodyIds, ["imported_2", "imported_3"]);
    assert.deepEqual(ids(), ["imported_0", "imported_2", "imported_3"]);
  });

  it("reads the report past what OCCT prints on stdout around it", async () => {
    const assembly = () => verb.importFile(source("assy.step"), undefined, undefined, true);
    process.env.FAKE_OCCTKIT_NOISE = "1";
    try {
      await assembly();
      const reply = text(await assembly());

      assert.deepEqual(ids(), ["imported_1", "imported_2", "imported_4", "imported_5"]);
      // The messages stay where they were, and the report between them has the ids the scene got.
      const [, before, json, after] = /\n\n([\s\S]*?)^(\{$[\s\S]*?^\})$\n([\s\S]*)/m.exec(reply);
      assert.match(before, /Message: read \{tetrahedron\} \{\}/);
      assert.match(after, /Message: done \{tetrahedron\}/);
      const made = JSON.parse(json);
      assert.deepEqual(made.addedBodyIds, ["imported_4", "imported_5"]);
      assert.equal(made.assembly.components[0].id, "imported_3");
    } finally {
      delete process.env.FAKE_OCCTKIT_NOISE;
    }
  });

  it("numbers a BREP by the file's name, or by idPrefix", async () => {
    for (const idPrefix of [undefined, "bracket"]) {
      await verb.importFile(source("plate.brep"), undefined, idPrefix);
      await verb.importFile(source("plate.brep"), undefined, idPrefix);
      const reply = text(await verb.importFile(source("plate.brep"), undefined, idPrefix));
      const stem = idPrefix ?? "plate";
      assert.equal(report(reply).bodyId, `${stem}_2`);
    }
    assert.deepEqual(ids(), ["plate", "plate_1", "plate_2", "bracket", "bracket_1", "bracket_2"]);
    assert.deepEqual(bodyFiles(), ids().map((id) => `${id}.brep`).sort());
  });

  it("does not write over a file of that number that the scene does not name", async () => {
    await verb.importFile(source("scan.stl"));
    writeFileSync(join(scene, "imported_1.brep"), "LEFTOVER");
    await verb.importFile(source("scan.stl"));
    const made = manifest().bodies.find((b) => b.id === "imported_1");
    assert.match(made.file, /^imported_1-[0-9a-f]{8}\.brep$/);
    assert.equal(content("imported_1.brep"), "LEFTOVER");
  });

  it("numbers two overlapping imports apart", async () => {
    const gate = mkdtempSync(join(tmpdir(), "occtmcp-numbering-gate-"));
    process.env.FAKE_OCCTKIT_GATE = gate;
    try {
      const pending = [verb.importFile(source("one.stl")), verb.importFile(source("two.stl"))];
      for (let waited = 0; readdirSync(gate).length < 2; waited += 10) {
        assert.ok(waited < 10_000, "the runs did not start");
        await sleep(10);
      }
      writeFileSync(join(gate, "release"), "");
      for (const reply of await Promise.all(pending)) assert.match(text(reply), /^Imported 1 bodies/);
    } finally {
      delete process.env.FAKE_OCCTKIT_GATE;
      rmSync(gate, { recursive: true, force: true });
    }
    assert.deepEqual(ids(), ["imported_0", "imported_1"]);
    assert.deepEqual(
      [content("imported_0.brep"), content("imported_1.brep")].map((c) => c.split(" ")[0]).sort(),
      ["one.stl", "two.stl"]);
  });

  it("adds no body without an id, for a BREP whose name starts with a dot", async () => {
    const hidden = source(".plate.brep");
    for (const reply of [await verb.readBrep(hidden), await verb.importFile(hidden)]) {
      assert.match(text(reply), /starts with a dot, so it gives the body no id/);
    }
    assert.deepEqual(readdirSync(scene), [], "nothing is written");

    await verb.importFile(hidden, undefined, "plate");
    assert.deepEqual(ids(), ["plate"]);
  });

  it("leaves read_brep as it was: an id the scene has is skipped", async () => {
    await verb.readBrep(source("plate.brep"));
    const reply = text(await verb.readBrep(source("plate.brep")));
    assert.match(reply, /^Imported 0 bodies via load-brep: \. Skipped \(id conflict\): plate\./);
    assert.deepEqual(ids(), ["plate"]);
  });
});
