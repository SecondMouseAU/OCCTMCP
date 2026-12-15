/**
 * The ids a body may have (SecondMouseAU/OCCTMCP#382). An id names the body's file, so one that is a
 * path put a body's file outside the scene directory: `read_brep` with `bodyId: "../x"` moved the
 * verb's file to `<scene>/../x.brep`, and a later `remove_body` deleted it there.
 *
 * Both servers are held to tests/fixtures/body-ids.json; the Swift one by
 * SwiftTests/OCCTMCPCoreTests/BodyIDRuleTests.swift. The fake "occtkit" writes what it is asked for,
 * wherever it is asked to, and leaves a mark, so a call that is not refused shows in the scene, in
 * `ran` and in the sandbox around the scene.
 *
 * Run with:  node --test tests/unit/
 */

import { describe, it, before, after, beforeEach } from "node:test";
import assert from "node:assert/strict";
import {
  chmodSync,
  existsSync,
  mkdirSync,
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
  // As the verbs do: the body is named by the request, and its file is the id and ".brep".
  const id = verb === "import" ? (req.idPrefix ?? "imported") + "_0" : req.id;
  writeFileSync(join(req.emitManifest, id + ".brep"), "made");
  const bodies = [{ id, file: id + ".brep", format: "brep" }];
  writeFileSync(join(req.emitManifest, "manifest.json"), JSON.stringify({ version: 1, timestamp: "t", bodies }));
  report = verb === "import" ? { addedBodyIds: [id], assembly: null, warnings: [] } : { bodyId: id };
} else if (verb === "pattern") {
  mkdirSync(req.outputDir, { recursive: true });
  const path = join(req.outputDir, "instance-0.brep");
  writeFileSync(path, "made");
  report = { outputPaths: [path] };
} else if (verb === "reconstruct") {
  const shape = join(req.outputDir, req.outputName + ".brep");
  writeFileSync(shape, "made");
  report = { shape, fulfilled: [req.features[0].id], skipped: [] };
} else {
  writeFileSync(req.outputPath, "made");
}
process.stdout.write(JSON.stringify(report));
`;

const fixture = JSON.parse(readFileSync(new URL("../fixtures/body-ids.json", import.meta.url), "utf-8"));
const expand = (entry) =>
  typeof entry === "string"
    ? { id: entry }
    : entry.repeat !== undefined
      ? { id: entry.repeat.repeat(entry.times), reason: entry.reason }
      : entry;
const accepted = fixture.accepted.map((entry) => expand(entry).id);
const refused = fixture.refused.map(expand);

const RULES =
  `An id names the body's file, so it must not be blank, start with a dot, contain "/", "\\" or ":", ` +
  "contain a control character, or be longer than 200 bytes.";
const REPLACE_OR_ADD =
  "To replace the source body, leave `outputBodyId` out. To keep it and add the result as a new body, give it an id.";

let sandbox;
let binDir;
let sources;
let scene;
let ran;
let originalPath;
let originalOutputDir;
let originalTmpdir;
let verb;
let api;
let sceneTools;
let rule;

const text = (r) => r.content[0].text;
const manifest = () => JSON.parse(readFileSync(join(scene, "manifest.json"), "utf-8"));
const ids = () => manifest().bodies.map((b) => b.id);
/** Every file of the scene, the manifest included, with what each holds. */
const contents = () =>
  Object.fromEntries(
    readdirSync(scene)
      .filter((name) => name !== "manifest.lock")
      .sort()
      .map((name) => [name, readFileSync(join(scene, name), "utf-8")]),
  );
/** What is in the sandbox besides the scene, the staging directories and the sources. */
const strays = () =>
  readdirSync(sandbox).filter((name) => !["scene", "tmp", "sources", "bin"].includes(name)).sort();
const source = (name) => join(sources, name);
const verbsRun = () => (existsSync(ran) ? readFileSync(ran, "utf-8") : "");

before(async () => {
  sandbox = mkdtempSync(join(tmpdir(), "occtmcp-ids-"));
  binDir = join(sandbox, "bin");
  sources = join(sandbox, "sources");
  for (const dir of [binDir, sources, join(sandbox, "tmp")]) mkdirSync(dir);
  for (const name of ["plate.brep", ".plate.brep", "scan.stl", "scan.obj"]) writeFileSync(source(name), "SOURCE");
  writeFileSync(join(binDir, "occtkit"), FAKE_OCCTKIT_SOURCE);
  chmodSync(join(binDir, "occtkit"), 0o755);
  originalPath = process.env.PATH;
  originalOutputDir = process.env.OCCTMCP_OUTPUT_DIR;
  originalTmpdir = process.env.TMPDIR;
  process.env.PATH = binDir + delimiter + originalPath;
  // Staging directories, and what an id reaches from one, are inside the sandbox.
  process.env.TMPDIR = join(sandbox, "tmp");
  ran = join(binDir, "ran.log");
  process.env.FAKE_OCCTKIT_RAN = ran;
  verb = await import("../../dist/verb-tools.js");
  api = await import("../../dist/api-tools.js");
  sceneTools = await import("../../dist/scene-tools.js");
  rule = await import("../../dist/id-arguments.js");
});

beforeEach(() => {
  rmSync(ran, { force: true });
  rmSync(join(sandbox, "scene"), { recursive: true, force: true });
  for (const name of strays()) rmSync(join(sandbox, name), { recursive: true, force: true });
  scene = join(sandbox, "scene");
  mkdirSync(scene);
  const bodies = ["src", "other"].map((id) => ({ id, file: `${id}.brep`, format: "brep" }));
  for (const body of bodies) writeFileSync(join(scene, body.file), body.id);
  writeFileSync(join(scene, "manifest.json"), JSON.stringify({ version: 1, timestamp: "t", bodies }));
  process.env.OCCTMCP_OUTPUT_DIR = scene;
  sceneTools.clearHistory();
});

after(() => {
  process.env.PATH = originalPath;
  delete process.env.FAKE_OCCTKIT_RAN;
  for (const [name, value] of [
    ["OCCTMCP_OUTPUT_DIR", originalOutputDir],
    ["TMPDIR", originalTmpdir],
  ]) {
    if (value === undefined) delete process.env[name];
    else process.env[name] = value;
  }
  rmSync(sandbox, { recursive: true, force: true });
});

/** Each tool that takes an id for a body it makes, with the call that sends one. */
const TOOLS = {
  read_brep: {
    argument: "bodyId",
    instead: "Give the body an id, or leave `bodyId` out.",
    call: (id) => verb.readBrep(source("plate.brep"), id),
    made: (id) => [id],
  },
  import_file: {
    argument: "idPrefix",
    instead: "Give a prefix, or leave `idPrefix` out.",
    call: (id) => verb.importFile(source("scan.stl"), undefined, id),
    made: (id) => [id],
  },
  "import_file of a BREP": {
    tool: "import_file",
    argument: "idPrefix",
    instead: "Give a prefix, or leave `idPrefix` out.",
    call: (id) => verb.importFile(source("plate.brep"), undefined, id),
    made: (id) => [id],
  },
  transform_body: {
    argument: "outputBodyId",
    instead: REPLACE_OR_ADD,
    call: (id) => verb.transformBody("src", [1, 0, 0], undefined, undefined, undefined, undefined, id),
    made: (id) => [id],
  },
  heal_shape: {
    argument: "outputBodyId",
    instead: REPLACE_OR_ADD,
    call: (id) => verb.healShape("src", undefined, id),
    made: (id) => [id],
  },
  apply_feature: {
    argument: "outputBodyId",
    instead: REPLACE_OR_ADD,
    call: (id) => api.applyFeature("src", { kind: "fillet", radius: 1 }, id),
    made: (id) => [id],
  },
  boolean_op: {
    argument: "outputBodyId",
    instead: "Give the result an id, or leave `outputBodyId` out for `<op>-<aBodyId>-<bBodyId>`.",
    call: (id) => verb.booleanOp("union", "src", "other", id),
    made: (id) => [id],
  },
  mirror_or_pattern: {
    argument: "outputBodyId",
    instead: "Give the result an id, or leave `outputBodyId` out for `<kind>-<bodyId>`.",
    call: (id) => verb.mirrorOrPattern("src", "mirror", { planeNormal: [1, 0, 0] }, id),
    made: (id) => [`${id}-0`],
  },
  "mirror_or_pattern with its older argument": {
    tool: "mirror_or_pattern",
    argument: "outputBodyId",
    instead: "Give the result an id, or leave `outputBodyId` out for `<kind>-<bodyId>`.",
    call: (id) => verb.mirrorOrPattern("src", "mirror", { planeNormal: [1, 0, 0] }, undefined, id),
    made: (id) => [`${id}-0`],
  },
  rename_body: {
    argument: "newBodyId",
    instead: "Give the body's new id.",
    call: (id) => sceneTools.renameBody("src", id),
    made: (id) => [id],
  },
};

describe("the rule: which ids a body may have (#382)", () => {
  for (const id of accepted) {
    it(`accepts ${JSON.stringify(id.length > 40 ? `${id.slice(0, 8)}... (${id.length} characters)` : id)}`, () => {
      assert.equal(rule.unusableIdReason(id), undefined);
    });
  }
  for (const { id, reason } of refused) {
    it(`refuses ${JSON.stringify(id.length > 40 ? `${id.slice(0, 8)}... (${id.length} characters)` : id)}: ${reason}`, () => {
      assert.equal(rule.unusableIdReason(id), reason);
    });
  }
});

describe("every tool that takes an id refuses the ids the rule refuses, before anything is written (#382)", () => {
  for (const [name, { tool = name, argument, instead, call }] of Object.entries(TOOLS)) {
    it(`${name}`, async () => {
      const before = contents();
      for (const { id, reason } of refused) {
        const expected =
          id === ""
            ? `${tool}: \`${argument}\` must not be empty. ${instead}`
            : `${tool}: \`${argument}\` cannot be used as an id: ${reason}. ${RULES}`;
        assert.equal(text(await call(id)), expected, JSON.stringify(id.slice(0, 20)));
      }
      assert.equal(verbsRun(), "", "occtkit was run");
      assert.deepEqual(contents(), before);
      assert.deepEqual(strays(), [], "something was written beside the scene");
      assert.equal(sceneTools.__test.history.length, 0);
    });
  }
});

describe("every tool that takes an id takes the ids the rule accepts (#382)", () => {
  for (const [name, { call, made }] of Object.entries(TOOLS)) {
    if (name === "rename_body") continue;
    it(`${name}`, async () => {
      for (const id of accepted) {
        const reply = text(await call(id));
        assert.doesNotMatch(reply, /cannot be used as an id|must not be empty/, JSON.stringify(id.slice(0, 20)));
        for (const made_ of made(id)) {
          assert.ok(ids().includes(made_), `${name} ${JSON.stringify(id.slice(0, 20))}: ${reply}`);
        }
      }
      assert.deepEqual(strays(), []);
    });
  }

  it("rename_body", async () => {
    for (const id of accepted) {
      assert.equal(text(await sceneTools.renameBody("src", id)), `Renamed "src" → "${id}".`);
      assert.ok(ids().includes(id));
      await sceneTools.renameBody(id, "src");
    }
  });
});

describe("an id that is a path no longer puts a file outside the scene (#382)", () => {
  it("read_brep with `../x` leaves a file beside the scene alone", async () => {
    // Before, load-brep wrote it where the id said and the server moved it to `<scene>/../x.brep`.
    writeFileSync(join(sandbox, "x.brep"), "OUTSIDE");
    const reply = text(await verb.readBrep(source("plate.brep"), "../x"));

    assert.match(reply, /^read_brep: `bodyId` cannot be used as an id: it starts with a dot\./);
    assert.equal(readFileSync(join(sandbox, "x.brep"), "utf-8"), "OUTSIDE");
    assert.deepEqual(ids(), ["src", "other"]);
  });

  it("import_file with an idPrefix that is a path leaves a file beside the scene alone", async () => {
    for (const file of ["scan.stl", "plate.brep"]) {
      for (const idPrefix of ["../x", "sub/../../x"]) {
        const reply = text(await verb.importFile(source(file), undefined, idPrefix));
        assert.match(reply, /^import_file: `idPrefix` cannot be used as an id: /, `${file} ${idPrefix}`);
      }
    }
    assert.deepEqual(strays(), []);
    assert.deepEqual(ids(), ["src", "other"]);
  });

  it("an id that climbs out from the middle of a file name is refused too", async () => {
    // `xform-` + `/../../x` is `<scene>/../x-<uuid>.brep` once the path is resolved.
    for (const id of ["/../../x", "a/../../x"]) {
      const calls = [
        verb.transformBody("src", [1, 0, 0], undefined, undefined, undefined, undefined, id),
        verb.healShape("src", undefined, id),
        api.applyFeature("src", { kind: "fillet", radius: 1 }, id),
        verb.booleanOp("union", "src", "other", id),
        verb.mirrorOrPattern("src", "mirror", { planeNormal: [1, 0, 0] }, id),
      ];
      for (const reply of await Promise.all(calls)) {
        assert.match(text(reply), /cannot be used as an id: it contains "\/"/, id);
      }
    }
    assert.deepEqual(strays(), []);
    assert.deepEqual(readdirSync(scene).sort(), ["manifest.json", "other.brep", "src.brep"]);
  });

  it("a BREP whose name starts with a dot is refused with the same text as the Swift server's", async () => {
    const hidden = source(".plate.brep");
    assert.equal(
      text(await verb.readBrep(hidden)),
      `Invalid body id ".plate": it starts with a dot. ${RULES}`,
    );
    assert.equal(verbsRun(), "", "occtkit was run");
    // With an id of its own, the file's name does not matter.
    await verb.readBrep(hidden, "plate");
    assert.deepEqual(ids(), ["src", "other", "plate"]);
  });
});
