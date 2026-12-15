/**
 * Every tool that writes `manifest.json` does so under `manifest.lock`, on the scene as it is then
 * (SecondMouseAU/OCCTMCP#363). The tools that run `occtkit` and replace or add one body are in
 * scene-changes-during-run.test.mjs.
 *
 * `occtkit` is stood in for at `limitedExec.execFile`, so that two runs can be made to end in the
 * same turn of the event loop, which overlaps what follows them without a chance to miss.
 *
 * Run with:  node --test tests/unit/
 */

import { describe, it, before, after, beforeEach, afterEach } from "node:test";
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
import { createRequire, syncBuiltinESMExports } from "node:module";
import { tmpdir } from "node:os";
import { delimiter, join } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";
import { holdLock } from "./helpers/manifest-lock.mjs";

const fsPromises = createRequire(import.meta.url)("node:fs/promises");

let root;
let scene;
let originalPath;
let originalOutputDir;
let limitedExec;
let execFile;
let verb;
let sceneTools;

/** How many runs must be under way before any of them ends. */
let together;
/** What happens to the scene while a run is under way. */
let meanwhile;
/** The bodies an import emits, by the id it was asked for. */
let emitted;
let waiting = [];

const manifestFile = () => join(scene, "manifest.json");
const manifest = () => JSON.parse(readFileSync(manifestFile(), "utf-8"));
const ids = () => manifest().bodies.map((b) => b.id);
const text = (r) => r.content[0].text;
/** The scene's files but the manifest and its lock, with what each holds. */
const files = () =>
  Object.fromEntries(
    readdirSync(scene)
      .filter((name) => name !== "manifest.json" && name !== "manifest.lock")
      .sort()
      .map((name) => [name, readFileSync(join(scene, name), "utf-8")]),
  );
/** A change made by something that is not this server. */
function edit(change) {
  const m = manifest();
  change(m);
  writeFileSync(manifestFile(), JSON.stringify(m));
}
const source = (name = "source.brep") => join(root, name);

async function standIn(_command, args) {
  const [name, requestPath] = args.slice(-2);
  const req = JSON.parse(readFileSync(requestPath, "utf-8"));
  if (name === "boolean") {
    writeFileSync(req.outputPath, "boolean");
  } else {
    const id = req.id ?? `${req.idPrefix}_0`;
    if (id === "fails") throw new Error("simulated occtkit failure");
    const bodies = emitted(id);
    for (const b of bodies) {
      if (b.id !== "lost") writeFileSync(join(req.emitManifest, b.file), `${name} ${b.id}`);
    }
    writeFileSync(
      join(req.emitManifest, "manifest.json"),
      JSON.stringify({ version: 1, timestamp: "t", bodies }),
    );
  }
  await meanwhile?.();
  await new Promise((resolve) => {
    waiting.push(resolve);
    if (waiting.length >= together) for (const go of waiting.splice(0)) go();
  });
  return { stdout: `${name} ran`, stderr: "" };
}

/** The six writers of #363, each with the ids it leaves of a scene that also holds `outside`. */
const WRITERS = {
  read_brep: [() => verb.readBrep(source(), "made"), ["alpha", "beta", "outside", "made"]],
  import_file: [
    () => verb.importFile(source("source.step"), undefined, "made"),
    ["alpha", "beta", "outside", "made"],
  ],
  remove_body: [() => sceneTools.removeBody("alpha"), ["beta", "outside"]],
  clear_scene: [() => sceneTools.clearScene(false), []],
  rename_body: [() => sceneTools.renameBody("alpha", "delta"), ["delta", "beta", "outside"]],
  set_appearance: [() => sceneTools.setAppearance("alpha", [0, 0, 1]), ["alpha", "beta", "outside"]],
};

before(async () => {
  originalPath = process.env.PATH;
  originalOutputDir = process.env.OCCTMCP_OUTPUT_DIR;
  root = mkdtempSync(join(tmpdir(), "occtmcp-writers-"));
  // Only found, never run: the stand-in answers for it.
  writeFileSync(join(root, "occtkit"), "#!/bin/sh\nexit 1\n");
  chmodSync(join(root, "occtkit"), 0o755);
  writeFileSync(source(), "SOURCE");
  writeFileSync(source("source.step"), "SOURCE");
  process.env.PATH = root + delimiter + originalPath;
  ({ limitedExec } = await import("../../dist/limited-exec.js"));
  execFile = limitedExec.execFile;
  limitedExec.execFile = standIn;
  verb = await import("../../dist/verb-tools.js");
  sceneTools = await import("../../dist/scene-tools.js");
});

beforeEach(() => {
  scene = mkdtempSync(join(root, "scene-"));
  const bodies = ["alpha", "beta"].map((id) => ({ id, file: `${id}.brep`, format: "brep" }));
  for (const b of bodies) writeFileSync(join(scene, b.file), b.id.toUpperCase());
  writeFileSync(manifestFile(), JSON.stringify({ version: 1, timestamp: "t", bodies }));
  process.env.OCCTMCP_OUTPUT_DIR = scene;
  together = 1;
  meanwhile = undefined;
  emitted = (id) => [{ id, file: `${id}.brep`, format: "brep" }];
  sceneTools.clearHistory();
});

afterEach(() => {
  rmSync(scene, { recursive: true, force: true });
});

after(() => {
  limitedExec.execFile = execFile;
  process.env.PATH = originalPath;
  if (originalOutputDir === undefined) delete process.env.OCCTMCP_OUTPUT_DIR;
  else process.env.OCCTMCP_OUTPUT_DIR = originalOutputDir;
  rmSync(root, { recursive: true, force: true });
});

describe("overlapping imports (#363)", () => {
  const pairs = {
    "two read_brep calls": [WRITERS.read_brep[0], () => verb.readBrep(source(), "other"), "other"],
    "read_brep and import_file": [
      WRITERS.read_brep[0],
      () => verb.importFile(source("source.step"), undefined, "other"),
      "other",
    ],
  };

  for (const [name, [first, second, secondId]] of Object.entries(pairs)) {
    it(`${name} add both bodies`, async () => {
      together = 2;
      const replies = (await Promise.all([first(), second()])).map(text);
      for (const reply of replies) assert.match(reply, /^Imported 1 bodies/);
      assert.deepEqual(ids().sort(), ["alpha", "beta", "made", secondId].sort());
      assert.deepEqual(Object.keys(files()), manifest().bodies.map((b) => b.file).sort());
    });
  }

  it("two read_brep calls for one id add one body and refuse the other, as the Swift server does", async () => {
    together = 2;
    const replies = (await Promise.all([WRITERS.read_brep[0](), WRITERS.read_brep[0]()])).map(text);
    assert.equal(replies.filter((r) => r === 'Body id "made" already exists. Pass a different bodyId.').length, 1, replies.join("\n---\n"));
    assert.equal(replies.filter((r) => r.startsWith("Imported 1 bodies")).length, 1, replies.join("\n---\n"));
    assert.deepEqual(ids(), ["alpha", "beta", "made"]);
    assert.deepEqual(Object.keys(files()), ["alpha.brep", "beta.brep", "made.brep"]);
  });

  it("two calls into a directory that is not there yet add both bodies", async () => {
    process.env.OCCTMCP_OUTPUT_DIR = join(scene, "new", "output");
    together = 2;
    await Promise.all([verb.readBrep(source(), "one"), verb.readBrep(source(), "two")]);
    const made = JSON.parse(readFileSync(join(process.env.OCCTMCP_OUTPUT_DIR, "manifest.json"), "utf-8"));
    assert.deepEqual(made.bodies.map((b) => b.id).sort(), ["one", "two"]);
    for (const b of made.bodies) assert.ok(existsSync(join(process.env.OCCTMCP_OUTPUT_DIR, b.file)), b.file);
  });

  it("does not take a file name that a body of the scene has, whatever its case", async () => {
    edit((m) => m.bodies.push({ id: "gone", file: "MADE.brep" }));
    await WRITERS.read_brep[0]();
    const made = manifest().bodies.find((b) => b.id === "made");
    assert.match(made.file, /^made-[0-9a-f]{8}\.brep$/);
    assert.equal(files()[made.file], "load-brep made");
  });

  it("leaves no file behind when it fails part way", async () => {
    emitted = () => ["made", "lost"].map((id) => ({ id, file: `${id}.brep` }));
    const before = [readFileSync(manifestFile(), "utf-8"), files()];
    await assert.rejects(WRITERS.read_brep[0](), /ENOENT/);
    assert.deepEqual([readFileSync(manifestFile(), "utf-8"), files()], before);
  });

  it("is compared with the scene it was added to, not the one before its run", async () => {
    meanwhile = () => sceneTools.renameBody("beta", "delta");
    await WRITERS.read_brep[0]();
    const diff = JSON.parse(text(await sceneTools.compareVersions(1)));
    assert.deepEqual([diff.added, diff.removed], [["made"], []]);
  });
});

describe("each scene writer and another server's manifest.lock (#363)", () => {
  for (const [tool, [run, left]] of Object.entries(WRITERS)) {
    it(`${tool} waits for it, and makes its change to the scene as it is then`, async () => {
      const release = await holdLock(join(scene, "manifest.lock"));
      const before = [readFileSync(manifestFile(), "utf-8"), files()];
      let pending;
      try {
        pending = run();
        await sleep(300);
        assert.deepEqual([readFileSync(manifestFile(), "utf-8"), files()], before, "while the lock was held");
        writeFileSync(join(scene, "outside.brep"), "OUTSIDE");
        edit((m) => m.bodies.push({ id: "outside", file: "outside.brep" }));
      } finally {
        await release();
      }
      await pending;
      assert.deepEqual(ids(), left);
      // Each body has its file, and no other file is left.
      assert.deepEqual(Object.keys(files()), manifest().bodies.map((b) => b.file).sort());
    });
  }
});

describe("a refused call changes nothing (#363)", () => {
  const refusals = {
    "remove_body of an unknown id": [() => sceneTools.removeBody("nope"), "Body not found: nope"],
    "rename_body of an unknown id": [() => sceneTools.renameBody("nope", "delta"), "Body not found: nope"],
    "rename_body to a taken id": [
      () => sceneTools.renameBody("alpha", "beta"),
      'Cannot rename: a body with id "beta" already exists.',
    ],
    "set_appearance with two colour values": [
      () => sceneTools.setAppearance("alpha", [1, 0]),
      "color must be [r,g,b] or [r,g,b,a]; got length 2.",
    ],
    "set_appearance with no field": [
      () => sceneTools.setAppearance("alpha"),
      "No appearance fields provided. Pass at least one of: color, opacity, roughness, metallic, name.",
    ],
    "read_brep whose run fails": [
      () => verb.readBrep(source(), "fails"),
      "occtkit load-brep failed.\n\nsimulated occtkit failure\n",
    ],
  };

  for (const [name, [run, reply]] of Object.entries(refusals)) {
    it(`${name} writes nothing and adds no snapshot`, async () => {
      const before = [readFileSync(manifestFile(), "utf-8"), files()];
      assert.equal(text(await run()), reply);
      assert.deepEqual([readFileSync(manifestFile(), "utf-8"), files()], before);
      assert.equal(sceneTools.__test.history.length, 0);
    });
  }

  for (const [tool, [run]] of Object.entries(WRITERS)) {
    it(`${tool} does not write over a manifest it cannot read`, async () => {
      writeFileSync(manifestFile(), "{ half");
      const before = files();
      assert.match(text(await run()), /exists but could not be parsed .* It was not modified\.$/);
      assert.equal(readFileSync(manifestFile(), "utf-8"), "{ half");
      assert.deepEqual(files(), before);
    });
  }
});

describe("a scene holding a body with no file, as another program can write one (#363)", () => {
  for (const [tool, [run]] of Object.entries(WRITERS)) {
    it(`${tool} still makes its change and records the scene it was made to`, async () => {
      edit((m) => m.bodies.push({ id: "bare" }));
      const before = readFileSync(manifestFile(), "utf-8");
      await run();
      assert.notEqual(readFileSync(manifestFile(), "utf-8"), before);
      // clear_scene resets the history unless it is told to keep it.
      assert.equal(sceneTools.__test.history.length, tool === "clear_scene" ? 0 : 1);
    });
  }
});

describe("what a removal deletes (#363)", () => {
  const removals = {
    remove_body: () => sceneTools.removeBody("alpha"),
    clear_scene: () => sceneTools.clearScene(false),
    "boolean_op removing its inputs": () => verb.booleanOp("union", "alpha", "beta", "made", true),
  };

  for (const name of ["remove_body", "boolean_op removing its inputs"]) {
    it(`${name} keeps a file that another body still names`, async () => {
      edit((m) => m.bodies.push({ id: "twin", file: "alpha.brep" }));
      await removals[name]();
      assert.ok(!ids().includes("alpha"));
      assert.equal(files()["alpha.brep"], "ALPHA");
    });
  }

  // The manifest's directory is made read-only, so that its replacement cannot be written, while the
  // body's file is in one that would still let it be deleted.
  for (const [name, run] of Object.entries(removals)) {
    it(`${name} deletes nothing when the manifest cannot be written`, { skip: process.getuid?.() === 0 }, async () => {
      mkdirSync(join(scene, "sub"));
      writeFileSync(join(scene, "sub", "alpha.brep"), "ALPHA");
      edit((m) => (m.bodies[0].file = "sub/alpha.brep"));
      writeFileSync(join(scene, "manifest.lock"), "");
      const before = readFileSync(manifestFile(), "utf-8");
      const readOnly = () => chmodSync(scene, 0o500);
      // boolean_op's run writes its result into the directory first.
      if (name.startsWith("boolean_op")) meanwhile = readOnly;
      else readOnly();
      try {
        await assert.rejects(run(), /EACCES|EPERM/);
      } finally {
        chmodSync(scene, 0o700);
      }
      assert.equal(readFileSync(manifestFile(), "utf-8"), before);
      assert.equal(readFileSync(join(scene, "sub", "alpha.brep"), "utf-8"), "ALPHA");
    });
  }

  // A file deleted later could by then be another writer's: the Swift server writes over a file that
  // no body names.
  for (const [name, run] of Object.entries(removals)) {
    it(`${name} has deleted the file by the time it lets the lock go`, async () => {
      /** Whether the removed body's file was there each time the manifest lock was let go. */
      const there = [];
      const real = fsPromises.open;
      fsPromises.open = async (path, ...rest) => {
        const handle = await real(path, ...rest);
        if (String(path).endsWith("manifest.lock")) {
          const close = handle.close;
          handle.close = () => {
            there.push(existsSync(join(scene, "alpha.brep")));
            return close.call(handle);
          };
        }
        return handle;
      };
      // So that the server's own `import { open }` takes the stand-in.
      syncBuiltinESMExports();
      try {
        await run();
      } finally {
        fsPromises.open = real;
        syncBuiltinESMExports();
      }
      assert.deepEqual(there, [false]);
    });
  }
});
