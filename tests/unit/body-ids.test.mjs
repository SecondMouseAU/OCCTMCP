/**
 * The ids a body may have (SecondMouseAU/OCCTMCP#382). An id names the body's file, so one that is a
 * path put a body's file outside the scene directory: `read_brep` with `bodyId: "../x"` moved the
 * verb's file to `<scene>/../x.brep`, and a later `remove_body` deleted it there.
 *
 * The same rule holds the id a tool makes when it is given none, and ids that are canonically equal
 * are one id (SecondMouseAU/OCCTMCP#392).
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
/** An id, or a file name, of the `derived` list: a string, or `repeat` and `times` and a `suffix`. */
const expandText = (entry) =>
  typeof entry === "string" ? entry : entry.repeat.repeat(entry.times) + (entry.suffix ?? "");
const expandDerived = (entry) => ({
  ...entry,
  ids: entry.ids?.map(expandText),
  file: entry.file === undefined ? undefined : expandText(entry.file),
});
const derivedAccepted = fixture.derived.accepted.map(expandDerived);
const derivedRefused = fixture.derived.refused.map(expandDerived);

const RULES =
  `An id names the body's file, so it must not be blank, start with a dot, contain "/", "\\" or ":", ` +
  "contain a control character, or be longer than 200 bytes.";
const REPLACE_OR_ADD =
  "To replace the source body, leave `outputBodyId` out. To keep it and add the result as a new body, give it an id.";

/** What a call is told when the id it made for itself cannot be used (#392). */
const derivedRefusal = (tool, reason) =>
  ({
    boolean_op:
      "boolean_op: `outputBodyId` was left out, and the id made for the result instead, `<op>-<aBodyId>-<bBodyId>`, " +
      `cannot be used as an id: ${reason}. ${RULES} Give the result an id with \`outputBodyId\`. Nothing was written.`,
    mirror_or_pattern:
      "mirror_or_pattern: `outputBodyId` was left out, and the id made for the result instead, `<kind>-<bodyId>`, " +
      `cannot be used as an id: ${reason}. ${RULES} Give the result an id with \`outputBodyId\`. Nothing was written.`,
    read_brep:
      "read_brep: `bodyId` was left out, and the id made for the body instead, the file's name without its extension, " +
      `cannot be used as an id: ${reason}. ${RULES} Give the body an id with \`bodyId\`. Nothing was written.`,
  })[tool];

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
let names;
let sceneFiles;
let callerOutput;
let importIds;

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
  names = await import("../../dist/names.js");
  sceneFiles = await import("../../dist/scene-files.js");
  callerOutput = await import("../../dist/caller-output.js");
  importIds = await import("../../dist/import-ids.js");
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
    assert.equal(text(await verb.readBrep(hidden)), derivedRefusal("read_brep", "it starts with a dot"));
    assert.equal(verbsRun(), "", "occtkit was run");
    // With an id of its own, the file's name does not matter.
    await verb.readBrep(hidden, "plate");
    assert.deepEqual(ids(), ["src", "other", "plate"]);
  });
});

// ── a derived id (#392) ─────────────────────────────────────────────────────────────────────────

/** The scene holds one body for each id, each in a file of its own: an id is no file's name here. */
function useScene(bodyIds) {
  for (const name of readdirSync(scene)) rmSync(join(scene, name), { recursive: true, force: true });
  const bodies = bodyIds.map((id, n) => ({ id, file: `body-${n}.brep`, format: "brep" }));
  for (const body of bodies) writeFileSync(join(scene, body.file), body.id);
  writeFileSync(join(scene, "manifest.json"), JSON.stringify({ version: 1, timestamp: "t", bodies }));
  sceneTools.clearHistory();
}

const PATTERN = {
  mirror: { planeNormal: [1, 0, 0] },
  linear: { direction: [1, 0, 0], spacing: 1, count: 1 },
  circular: { axisOrigin: [0, 0, 0], axisDirection: [0, 0, 1], totalCount: 1 },
};

/** The call that leaves the id out, and the id it then makes. */
function derivedCall(entry) {
  switch (entry.tool) {
    case "boolean_op":
      return {
        call: () => verb.booleanOp(entry.op, entry.ids[0], entry.ids[1]),
        sceneIds: entry.ids,
        made: `${entry.op}-${entry.ids[0]}-${entry.ids[1]}`,
      };
    case "mirror_or_pattern":
      return {
        call: () => verb.mirrorOrPattern(entry.ids[0], entry.kind, PATTERN[entry.kind]),
        sceneIds: entry.ids,
        made: `${entry.kind}-${entry.ids[0]}-0`,
      };
    default:
      return {
        call: () => verb.readBrep(source(entry.file)),
        sceneIds: ["src", "other"],
        made: entry.file.slice(0, -".brep".length),
      };
  }
}

const shown = (text) => JSON.stringify(text.length > 40 ? `${text.slice(0, 8)}... (${text.length} characters)` : text);
const describeDerived = (entry) =>
  `${entry.tool} ${shown(entry.ids?.join(" + ") ?? entry.file)}${entry.op ? ` ${entry.op}` : ""}${entry.kind ? ` ${entry.kind}` : ""}`;

describe("an id a tool makes is held to the rule an id it is given is (#392)", () => {
  it("lists a refused case for every tool that makes one", () => {
    for (const tool of ["boolean_op", "mirror_or_pattern", "read_brep"]) {
      assert.ok(derivedRefused.some((entry) => entry.tool === tool), tool);
      assert.ok(derivedAccepted.some((entry) => entry.tool === tool), tool);
    }
  });

  for (const entry of derivedRefused) {
    it(`refuses ${describeDerived(entry)}: ${entry.reason}, before anything is run or written`, async () => {
      const { call, sceneIds } = derivedCall(entry);
      useScene(sceneIds);
      if (entry.file !== undefined) writeFileSync(source(entry.file), "SOURCE");
      const before = contents();
      assert.equal(text(await call()), derivedRefusal(entry.tool, entry.reason));
      assert.equal(verbsRun(), "", "occtkit was run");
      assert.deepEqual(contents(), before);
      assert.deepEqual(strays(), [], "something was written beside the scene");
      assert.equal(sceneTools.__test.history.length, 0);
    });
  }

  for (const entry of derivedAccepted) {
    it(`takes ${describeDerived(entry)}`, async () => {
      const { call, sceneIds, made } = derivedCall(entry);
      useScene(sceneIds);
      writeFileSync(source(entry.file ?? "unused"), "SOURCE");
      const reply = text(await call());
      assert.doesNotMatch(reply, /cannot be used as an id/);
      assert.ok(ids().includes(made), `${made.slice(0, 20)}: ${reply}`);
      assert.deepEqual(strays(), []);
    });
  }

  it("is checked with the arguments, before a body that is not there is looked for", async () => {
    useScene([]);
    const tooLong = "a".repeat(120);
    assert.equal(
      text(await verb.booleanOp("union", tooLong, tooLong)),
      derivedRefusal("boolean_op", "it is longer than 200 bytes"),
    );
    assert.equal(
      text(await verb.mirrorOrPattern("a".repeat(195), "mirror", PATTERN.mirror)),
      derivedRefusal("mirror_or_pattern", "it is longer than 200 bytes"),
    );
  });

  it("is not asked of an id the caller gave: a given id of 200 bytes still makes its instances", async () => {
    useScene(["src"]);
    const id = "a".repeat(200);
    const reply = text(await verb.mirrorOrPattern("src", "mirror", PATTERN.mirror, id));
    assert.doesNotMatch(reply, /cannot be used as an id/);
    assert.deepEqual(ids(), ["src", `${id}-0`]);
  });
});

// ── an id that is already taken, before the work (#392) ─────────────────────────────────────────

describe("a taken id is found before the verb is run (#392)", () => {
  it("read_brep refuses an id the scene has, given or made from the file's name", async () => {
    useScene(["src", "plate"]);
    for (const bodyId of ["plate", undefined]) {
      assert.equal(
        text(await verb.readBrep(source("plate.brep"), bodyId)),
        'Body id "plate" already exists. Pass a different bodyId.',
      );
    }
    assert.equal(verbsRun(), "", "occtkit was run");
    assert.deepEqual(ids(), ["src", "plate"]);
    assert.deepEqual(strays(), []);
  });

  it("read_brep still stops at a manifest it cannot read, before the verb", async () => {
    writeFileSync(join(scene, "manifest.json"), "{ not json");
    const reply = text(await verb.readBrep(source("plate.brep")));
    assert.match(reply, /^Manifest .* exists but could not be parsed .* It was not modified\.$/);
    assert.equal(verbsRun(), "", "occtkit was run");
  });
});

// ── canonically equal ids are one id (#392) ─────────────────────────────────────────────────────

const spelled = (text) => JSON.stringify(text).replace(/[^\x20-\x7e]/g, (c) => `\\u${c.charCodeAt(0).toString(16).padStart(4, "0")}`);
/** Every pair of spellings of one id, in both orders: the id in the scene, then the id a call sends. */
const sameSpellings = fixture.canonical.same.flatMap(([a, b]) => [
  [a, b],
  [b, a],
]);

describe("ids that are canonically equal are one id, as in the Swift server (#392)", () => {
  it("the shared list keeps its pairs", () => {
    assert.ok(fixture.canonical.same.length >= 5 && fixture.canonical.different.length >= 5);
    for (const [a, b] of fixture.canonical.same) assert.notEqual(a, b, "a pair of one spelling proves nothing");
  });

  for (const [a, b] of fixture.canonical.same) {
    it(`${spelled(a)} and ${spelled(b)} are one id and one name`, () => {
      assert.ok(names.sameId(a, b) && names.sameId(b, a));
      assert.ok(names.hasId([{ id: "x" }, { id: a }], b));
      assert.equal(names.findById([{ id: "x" }, { id: a, file: "found" }], b)?.file, "found");
      assert.ok(names.sameName(`${a}.brep`, `${b}.brep`));
      assert.ok(names.sameFile(`${a}.BREP`, `${b}.brep`));
    });
  }

  for (const [a, b] of fixture.canonical.different) {
    it(`${spelled(a)} and ${spelled(b)} are two ids`, () => {
      assert.ok(!names.sameId(a, b) && !names.sameId(b, a));
      assert.ok(!names.hasId([{ id: a }], b));
      assert.ok(!names.sameName(`${a}.brep`, `${b}.brep`));
    });
  }

  it("a file name ignores case as well, an id does not", () => {
    assert.ok(names.sameFile("CafÉ.brep", "café.BREP"));
    assert.ok(!names.sameId("CafÉ", "café"));
    assert.ok(!names.sameName("CafÉ.brep", "café.brep"));
  });

  it("a file name is lowercased a code point at a time, as the Swift server does", () => {
    // `toLowerCase()` of a whole word ends it with the final sigma, `ς`; Swift's `lowercased()` does not.
    assert.equal(names.fileKey("\u0391\u03a3-1.brep"), "\u03b1\u03c3-1.brep");
    assert.ok(names.sameFile("\u0391\u03a3-1.brep", "\u03b1\u03c3-1.brep"));
    assert.ok(!names.sameFile("\u0391\u03a3-1.brep", "\u03b1\u03c2-1.brep"));
    assert.equal(names.fileKey("\u0130"), "i\u0307");
  });

  it("an argument sent under both of its names agrees when the two are one id", () => {
    for (const [a, b] of fixture.canonical.same) {
      const agreed = rule.oneSpelling("mirror_or_pattern", "outputBodyId", a, "outputBodyIdPrefix", b);
      assert.deepEqual(agreed, { value: a }, `${spelled(a)} and ${spelled(b)}`);
    }
    for (const [a, b] of fixture.canonical.different) {
      const refused = rule.oneSpelling("mirror_or_pattern", "outputBodyId", a, "outputBodyIdPrefix", b);
      assert.match(refused.refusal, /are two names for one argument, and the two differ/);
    }
  });

  it("an id that is not there is no id", () => {
    assert.ok(!names.sameId(undefined, undefined));
    assert.ok(!names.hasId([{}], "a"));
  });

  /** What each tool says to an id of the scene sent as the other spelling, before anything is run. */
  const TAKEN = {
    transform_body: {
      call: (id) => verb.transformBody("src", [1, 0, 0], undefined, undefined, undefined, undefined, id),
      reply: (id) => `Output body id "${id}" already exists.`,
    },
    heal_shape: {
      call: (id) => verb.healShape("src", undefined, id),
      reply: (id) => `Output body id "${id}" already exists.`,
    },
    apply_feature: {
      call: (id) => api.applyFeature("src", { kind: "fillet", radius: 1 }, id),
      reply: (id) => `Output body id "${id}" already exists.`,
    },
    boolean_op: {
      call: (id) => verb.booleanOp("union", "src", "other", id),
      reply: (id) => `Output body id "${id}" already exists. Pass a different outputBodyId.`,
    },
    rename_body: {
      call: (id) => sceneTools.renameBody("src", id),
      reply: (id) => `Cannot rename: a body with id "${id}" already exists.`,
    },
    read_brep: {
      call: (id) => verb.readBrep(source("plate.brep"), id),
      reply: (id) => `Body id "${id}" already exists. Pass a different bodyId.`,
    },
  };

  for (const [name, { call, reply }] of Object.entries(TAKEN)) {
    it(`${name} refuses an id the scene has in the other spelling`, async () => {
      for (const [inScene, sent] of sameSpellings) {
        useScene(["src", "other", inScene]);
        rmSync(ran, { force: true });
        const before = contents();
        assert.equal(text(await call(sent)), reply(sent), `${spelled(inScene)} then ${spelled(sent)}`);
        assert.equal(verbsRun(), "", "occtkit was run");
        assert.deepEqual(contents(), before);
      }
    });
  }

  it("mirror_or_pattern refuses a prefix whose first instance the scene has, in the other spelling", async () => {
    for (const [inScene, sent] of sameSpellings) {
      useScene(["src", `${inScene}-0`]);
      rmSync(ran, { force: true });
      assert.equal(
        text(await verb.mirrorOrPattern("src", "mirror", PATTERN.mirror, sent)),
        `Output body id "${sent}-0" already exists. Pass a different outputBodyId.`,
      );
      assert.equal(verbsRun(), "", "occtkit was run");
    }
  });

  it("finds a body by the other spelling of its id, and does not rewrite the id the manifest has", async () => {
    for (const [inScene, sent] of sameSpellings) {
      useScene(["src", inScene]);
      const reply = text(await verb.transformBody(sent, [1, 0, 0], undefined, undefined, undefined, undefined, "made"));
      assert.match(reply, /^Transformed /, `${spelled(inScene)} sent as ${spelled(sent)}: ${reply}`);
      assert.deepEqual(ids(), ["src", inScene, "made"]);
      // The spelling is the scene's, byte for byte.
      assert.equal(Buffer.from(ids()[1]).equals(Buffer.from(inScene)), true);
    }
  });

  it("renames a body found by the other spelling, and keeps the new id as it was sent", async () => {
    for (const [inScene, sent] of sameSpellings) {
      useScene(["src", inScene]);
      assert.equal(text(await sceneTools.renameBody(sent, sent)), `Cannot rename: a body with id "${sent}" already exists.`);
      assert.equal(text(await sceneTools.renameBody(sent, "plain")), `Renamed "${sent}" → "plain".`);
      assert.deepEqual(ids(), ["src", "plain"]);
      assert.equal(text(await sceneTools.renameBody("plain", sent)), `Renamed "plain" → "${sent}".`);
      assert.equal(Buffer.from(ids()[1]).equals(Buffer.from(sent)), true);
    }
  });

  it("heal_shape with the other spelling of the source's id is an edit in place", async () => {
    for (const [inScene, sent] of sameSpellings) {
      useScene(["src", inScene]);
      const reply = text(await verb.healShape(inScene, undefined, sent));
      assert.match(reply, /\(in place\)/, `${spelled(inScene)} then ${spelled(sent)}: ${reply}`);
      assert.deepEqual(ids(), ["src", inScene]);
    }
  });

  it("apply_feature with the other spelling of the source's id is an edit in place", async () => {
    for (const [inScene, sent] of sameSpellings) {
      useScene(["src", inScene]);
      const reply = text(await api.applyFeature(inScene, { kind: "fillet", radius: 1 }, sent));
      assert.match(reply, /\(in place\)/, `${spelled(inScene)} then ${spelled(sent)}: ${reply}`);
      assert.deepEqual(ids(), ["src", inScene]);
    }
  });

  it("boolean_op with removeInputs gives the result the id of an input sent in the other spelling", async () => {
    for (const [inScene, sent] of sameSpellings) {
      useScene(["src", inScene]);
      const reply = text(await verb.booleanOp("union", inScene, "src", sent, true));
      assert.match(reply, /inputs removed/, `${spelled(inScene)} then ${spelled(sent)}: ${reply}`);
      assert.deepEqual(ids(), [sent]);
    }
  });

  it("import_file numbers a prefix the scene has in the other spelling, by id and by file name", async () => {
    for (const [inScene, sent] of sameSpellings) {
      // By id.
      useScene(["src", inScene]);
      await verb.importFile(source("scan.stl"), undefined, sent);
      assert.deepEqual(ids(), ["src", inScene, `${sent}_1`], `by id: ${spelled(inScene)} then ${spelled(sent)}`);
      // By the file a body already has: the name of an id is the name of a file.
      useScene(["src", "other"]);
      const manifestNow = JSON.parse(readFileSync(join(scene, "manifest.json"), "utf-8"));
      // The extension in capitals: a name is taken without regard to case.
      manifestNow.bodies[1].file = `${inScene}.BREP`;
      writeFileSync(join(scene, `${inScene}.BREP`), "other");
      writeFileSync(join(scene, "manifest.json"), JSON.stringify(manifestNow));
      await verb.importFile(source("scan.stl"), undefined, sent);
      assert.deepEqual(ids(), ["src", "other", `${sent}_1`], `by file: ${spelled(inScene)} then ${spelled(sent)}`);
    }
  });

  it("an import of a STEP assembly moves its numbers past an id the scene has in the other spelling", () => {
    // `shiftedNumbers` is handed the scene's ids; one spelled the other way is the same id.
    // Not through a tool: the tool's fake verb writes no assembly.
    const moved = (sceneId, stagedId) => importIds.shiftedNumbers(new Set([sceneId]), [stagedId], "{}")(stagedId);
    for (const [inScene, sent] of sameSpellings) {
      assert.equal(moved(`${inScene}_0`, `${sent}_0`), `${sent}_1`);
    }
  });

  it("compare_versions does not report an id as added and removed because it is spelled the other way", async () => {
    for (const [first, second] of sameSpellings) {
      useScene(["src", first]);
      await sceneTools.setAppearance("src", undefined, undefined, 0.5);
      // A script writes the manifest again, spelling the id the other way.
      const written = JSON.parse(readFileSync(join(scene, "manifest.json"), "utf-8"));
      written.bodies[1].id = second;
      writeFileSync(join(scene, "manifest.json"), JSON.stringify(written));
      const diff = JSON.parse(text(await sceneTools.compareVersions(1)));
      assert.deepEqual([diff.added, diff.removed], [[], []], `${spelled(first)} then ${spelled(second)}`);
      assert.ok(diff.unchanged.some((id) => names.sameId(id, first)));
    }
  });

  it("a caller's output path is still the file of a body whose id is spelled the other way", async () => {
    // The claim was made on the body with `first`; the manifest it is moved in under has `second`.
    for (const [first, second] of sameSpellings) {
      useScene([]);
      const file = join(scene, "edited.brep");
      writeFileSync(file, "BODY");
      writeFileSync(
        join(scene, "manifest.json"),
        JSON.stringify({ version: 1, timestamp: "t", bodies: [{ id: first, file: "edited.brep", format: "brep" }] }),
      );
      const claim = await callerOutput.claimOutput("t", "outputPath", file, { editsBody: true });
      assert.equal(typeof claim, "object", `${spelled(first)}: ${claim}`);
      writeFileSync(claim.stage(), "EDITED");
      claim.moveIn({ bodies: [{ id: second, file: "edited.brep" }] });
      assert.equal(readFileSync(file, "utf-8"), "EDITED", `${spelled(first)} then ${spelled(second)}`);
      claim.discard();
    }
  });
});

describe("a file name is compared as the volume does (#392)", () => {
  it("a write is refused to the other spelling of the name of a body's file that is not there", () => {
    for (const [first, second] of sameSpellings) {
      const sceneNow = { bodies: [{ id: "x", file: `${first}.brep` }] };
      const claim = sceneFiles.sceneFileAt(sceneNow, join(scene, `${second}.BREP`));
      assert.equal(claim?.kind, "body", `${spelled(first)} then ${spelled(second)}`);
      assert.equal(sceneFiles.bodiesWrittenBy(sceneNow, join(scene, `${second}.brep`)).length, 1);
    }
  });

  it("a file a body reads through its own name is kept when it is dropped under the other spelling", () => {
    // On APFS the two spellings are one file, and the old compare deleted the file a body reads. On a
    // volume that keeps them apart (ext4) they are two files, and the other one is kept too: whether a
    // file is a body's is the volume's business, and one that might be is not removed, as in the Swift
    // server. Both files are written, so the test tells the compare apart on either kind of volume.
    for (const [first, second] of sameSpellings) {
      useScene([]);
      const file = join(scene, `${first}.brep`);
      const other = join(scene, `${second}.brep`);
      writeFileSync(file, "KEPT");
      writeFileSync(other, "KEPT");
      sceneFiles.deleteUnnamed({ bodies: [{ id: "x", file: `${first}.brep` }] }, [`${second}.brep`]);
      assert.equal(existsSync(file), true, `${spelled(first)} then ${spelled(second)}: the body's file`);
      assert.equal(existsSync(other), true, `${spelled(first)} then ${spelled(second)}: the file dropped`);
      rmSync(file, { force: true });
      rmSync(other, { force: true });
    }
  });
});
