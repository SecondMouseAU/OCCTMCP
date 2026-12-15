/**
 * `import_file` against a real occtkit: a second import of one file adds a second body
 * (SecondMouseAU/OCCTMCP#378). The unit tests stand in for `occtkit import` and `load-brep`; this
 * holds what they assume about the names those give to the verbs themselves. Neither verb runs a
 * script, so nothing is written outside the temp directories.
 */

import { it, before, after } from "node:test";
import assert from "node:assert/strict";
import { copyFileSync, existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

/** A tetrahedron with 10 long edges on the axes, its faces wound outwards. */
const CORNERS = [[0, 0, 0], [10, 0, 0], [0, 10, 0], [0, 0, 10]];
const FACES = [[0, 2, 1], [0, 1, 3], [0, 3, 2], [1, 2, 3]];

const STL = [
  "solid tetrahedron",
  ...FACES.flatMap((face) => [
    "facet normal 0 0 0",
    "outer loop",
    ...face.map((i) => `vertex ${CORNERS[i].join(" ")}`),
    "endloop",
    "endfacet",
  ]),
  "endsolid tetrahedron",
  "",
].join("\n");

const OBJ = [
  ...CORNERS.map((c) => `v ${c.join(" ")}`),
  ...FACES.map((face) => `f ${face.map((i) => i + 1).join(" ")}`),
  "",
].join("\n");

let dir;
let scene;
let originalOutputDir;
let verb;

before(async () => {
  dir = mkdtempSync(join(tmpdir(), "occtmcp-itest-import-"));
  scene = mkdtempSync(join(tmpdir(), "occtmcp-itest-import-scene-"));
  writeFileSync(join(dir, "tetrahedron.stl"), STL);
  writeFileSync(join(dir, "tetrahedron.obj"), OBJ);
  copyFileSync(join(process.cwd(), "tests/fixtures/cylinder.brep"), join(dir, "cylinder.brep"));
  originalOutputDir = process.env.OCCTMCP_OUTPUT_DIR;
  process.env.OCCTMCP_OUTPUT_DIR = scene;
  verb = await import("../../dist/verb-tools.js");
});

after(() => {
  if (originalOutputDir === undefined) delete process.env.OCCTMCP_OUTPUT_DIR;
  else process.env.OCCTMCP_OUTPUT_DIR = originalOutputDir;
  for (const d of [dir, scene]) rmSync(d, { recursive: true, force: true });
});

it("import_file adds a body every time, under the next free number", async () => {
  const imports = [
    ["tetrahedron.stl", "imported_0"],
    ["tetrahedron.stl", "imported_1"],
    ["tetrahedron.obj", "imported_2"],
    ["cylinder.brep", "cylinder"],
    ["cylinder.brep", "cylinder_1"],
  ];
  for (const [file, id] of imports) {
    // `occtkit import` keeps its validity check for a mesh, which the OBJ's shell does not pass.
    const allowInvalid = file.endsWith(".obj") ? true : undefined;
    const reply = (await verb.importFile(join(dir, file), "auto", undefined, undefined, undefined, allowInvalid))
      .content[0].text;
    assert.match(reply, new RegExp(`^Imported 1 bodies via (import|load-brep): ${id}\\.\n`), `${file}: ${reply}`);
    // The verb's report names the body as the scene does. OCCT prints messages around it for some
    // formats, so it is looked for in the reply rather than parsed as the whole of it.
    assert.match(reply, new RegExp(`("addedBodyIds"\\s*:\\s*\\[|"bodyId"\\s*:)\\s*"${id}"`), `${file}: ${reply}`);
  }

  const { bodies } = JSON.parse(readFileSync(join(scene, "manifest.json"), "utf-8"));
  assert.deepEqual(bodies.map((b) => b.id), imports.map(([, id]) => id));
  assert.equal(new Set(bodies.map((b) => b.file)).size, bodies.length, "each body has its own file");
  for (const body of bodies) assert.ok(existsSync(join(scene, body.file)), body.file);
});
