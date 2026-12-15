/**
 * A tool that runs occtkit and then writes the scene must make its change to the scene as it is when
 * it writes, not write back the manifest it read before the run (SecondMouseAU/OCCTMCP#355).
 *
 * The fake "occtkit" reads its input as the real one does, then waits at a gate until the test has
 * changed the scene, and only then writes its result.
 *
 * Run with:  node --test tests/unit/
 */

import { describe, it, before, after, beforeEach } from "node:test";
import assert from "node:assert/strict";
import {
  chmodSync,
  existsSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, join } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";
import { holdLock } from "./helpers/manifest-lock.mjs";

const FAKE_OCCTKIT_SOURCE = `#!/usr/bin/env node
const { existsSync, readFileSync, writeFileSync } = require("node:fs");
const { join } = require("node:path");

const [verb, requestPath] = process.argv.slice(2);
const req = JSON.parse(readFileSync(requestPath, "utf-8"));
const gate = process.env.FAKE_OCCTKIT_GATE;
const read = (path) => readFileSync(path, "utf-8");

async function main() {
  const source = verb === "boolean" ? read(req.a) + "+" + read(req.b) : read(req.inputBrep);
  writeFileSync(join(gate, "started-" + process.pid), "");
  for (let waited = 0; !existsSync(join(gate, "release")); waited += 10) {
    if (waited > 20000) process.exit(9);
    await new Promise((done) => setTimeout(done, 10));
  }
  const result = verb + " of " + source;
  let report = { outputPath: req.outputPath };
  if (verb === "pattern") {
    const outputPaths = Array.from({ length: req.count ?? 1 }, (_, i) =>
      join(req.outputDir, "instance-" + i + ".brep"));
    for (const path of outputPaths) writeFileSync(path, result);
    report = { outputPaths };
  } else if (verb === "reconstruct") {
    const shape = join(req.outputDir, req.outputName + ".brep");
    writeFileSync(shape, result);
    report = { shape, fulfilled: [req.features[0].id], skipped: [] };
  } else {
    writeFileSync(req.outputPath, result);
  }
  process.stdout.write(JSON.stringify(report));
  writeFileSync(join(gate, "done-" + process.pid), "");
}
main();
`;

let binDir;
let gate;
let scene;
let originalPath;
let originalOutputDir;
let verb;
let api;
let sceneTools;
let serverTools;

const text = (r) => r.content[0].text;
const manifestFile = () => join(scene, "manifest.json");
const manifest = () => JSON.parse(readFileSync(manifestFile(), "utf-8"));
const ids = () => manifest().bodies.map((b) => b.id);
const content = (file) => readFileSync(join(scene, file), "utf-8");
/** The scene's files but the manifest and its lock, with what each holds. */
const files = () =>
  Object.fromEntries(
    readdirSync(scene)
      .filter((name) => name !== "manifest.json" && name !== "manifest.lock")
      .sort()
      .map((name) => [name, content(name)]),
  );
/** A change made by something that is not this server. */
function edit(change) {
  const m = manifest();
  change(m);
  writeFileSync(manifestFile(), JSON.stringify(m));
}

async function until(condition, what) {
  for (let waited = 0; !condition(); waited += 10) {
    if (waited > 10_000) throw new Error(`timed out waiting for ${what}`);
    await sleep(10);
  }
}

const marked = (prefix) => readdirSync(gate).filter((name) => name.startsWith(prefix)).length;

/** Starts the calls, makes `change` while every one of them is in its run, then lets them finish. */
async function during(calls, change) {
  const pending = calls.map((call) => call());
  await until(() => marked("started-") === calls.length, "the runs to start");
  await change?.();
  writeFileSync(join(gate, "release"), "");
  return (await Promise.all(pending)).map(text);
}

const TOOLS = {
  transform_body: (out) =>
    verb.transformBody("alpha", [1, 0, 0], undefined, undefined, undefined, undefined, out),
  heal_shape: (out) => verb.healShape("alpha", undefined, out),
  apply_feature: (out) => api.applyFeature("alpha", { kind: "fillet", radius: 1 }, out),
  boolean_op: (out) => verb.booleanOp("union", "alpha", "beta", out),
  mirror_or_pattern: (out) => verb.mirrorOrPattern("alpha", "mirror", { planeNormal: [1, 0, 0] }, out),
};
/** The id the tool gives its body when asked for `out`. */
const added = (tool, out) => (tool === "mirror_or_pattern" ? `${out}-0` : out);
/** The tools that can replace the body's own file, with the verb each runs. */
const IN_PLACE = { transform_body: "transform", heal_shape: "heal", apply_feature: "reconstruct" };

before(async () => {
  originalPath = process.env.PATH;
  originalOutputDir = process.env.OCCTMCP_OUTPUT_DIR;
  binDir = mkdtempSync(join(tmpdir(), "occtmcp-fake-occtkit-during-"));
  const shim = join(binDir, "occtkit");
  writeFileSync(shim, FAKE_OCCTKIT_SOURCE);
  chmodSync(shim, 0o755);
  process.env.PATH = binDir + delimiter + originalPath;
  verb = await import("../../dist/verb-tools.js");
  api = await import("../../dist/api-tools.js");
  sceneTools = await import("../../dist/scene-tools.js");
  serverTools = await import("../../dist/tools.js");
});

beforeEach(() => {
  for (const dir of [scene, gate]) if (dir) rmSync(dir, { recursive: true, force: true });
  scene = mkdtempSync(join(tmpdir(), "occtmcp-during-scene-"));
  gate = mkdtempSync(join(tmpdir(), "occtmcp-during-gate-"));
  const bodies = ["alpha", "beta", "gamma"].map((id) => ({ id, file: `${id}.brep`, format: "brep" }));
  for (const b of bodies) writeFileSync(join(scene, b.file), b.id.toUpperCase());
  writeFileSync(manifestFile(), JSON.stringify({ version: 1, timestamp: "t", bodies }));
  process.env.OCCTMCP_OUTPUT_DIR = scene;
  process.env.FAKE_OCCTKIT_GATE = gate;
  sceneTools.clearHistory();
});

after(() => {
  process.env.PATH = originalPath;
  delete process.env.FAKE_OCCTKIT_GATE;
  if (originalOutputDir === undefined) delete process.env.OCCTMCP_OUTPUT_DIR;
  else process.env.OCCTMCP_OUTPUT_DIR = originalOutputDir;
  for (const dir of [binDir, scene, gate]) rmSync(dir, { recursive: true, force: true });
});

describe("a scene change made during a tool's run (#355)", () => {
  for (const [tool, run] of Object.entries(TOOLS)) {
    it(`${tool} keeps it, and compare_versions reports only the tool's own change`, async () => {
      await during([() => run("made")], async () => {
        await sceneTools.renameBody("gamma", "delta");
        edit((m) => m.bodies.push({ id: "outside", file: "outside.brep" }));
      });
      assert.deepEqual(ids(), ["alpha", "beta", "delta", "outside", added(tool, "made")]);
      const diff = JSON.parse(text(await sceneTools.compareVersions(1)));
      assert.deepEqual([diff.added, diff.removed], [[added(tool, "made")], []]);
    });

    it(`${tool} says its source has gone, and leaves nothing behind`, async () => {
      let left;
      const [reply] = await during([() => run("made")], async () => {
        await sceneTools.removeBody("alpha");
        left = files();
      });
      assert.equal(reply, "Body not found: alpha");
      assert.deepEqual(ids(), ["beta", "gamma"]);
      assert.deepEqual(files(), left);
      assert.equal(sceneTools.__test.history.length, 1, "only remove_body's snapshot");
    });

    it(`${tool} does not add an id taken during its run`, async () => {
      let left;
      const [reply] = await during([() => run("made")], async () => {
        await sceneTools.renameBody("gamma", added(tool, "made"));
        left = files();
      });
      assert.equal(reply, `A body with id "${added(tool, "made")}" already exists.`);
      assert.deepEqual(ids(), ["alpha", "beta", added(tool, "made")]);
      assert.deepEqual(files(), left);
    });

    it(`two overlapping ${tool} calls for one id add one body`, async () => {
      const replies = await during([() => run("made"), () => run("made")]);
      const refused = `A body with id "${added(tool, "made")}" already exists.`;
      assert.equal(replies.filter((r) => r === refused).length, 1, replies.join("\n---\n"));
      assert.deepEqual(ids(), ["alpha", "beta", "gamma", added(tool, "made")]);
      assert.equal(Object.keys(files()).length, 4, "the refused call's file is gone");
    });

    it(`two overlapping ${tool} calls for two ids add both`, async () => {
      await during([() => run("one"), () => run("two")]);
      assert.deepEqual(ids().sort(), ["alpha", "beta", "gamma", added(tool, "one"), added(tool, "two")].sort());
    });
  }

  it("answers that there is no scene when the manifest has gone", async () => {
    const [reply] = await during([() => TOOLS.transform_body("made")], () => rmSync(manifestFile()));
    assert.equal(reply, "No scene loaded. Run execute_script first.");
    assert.equal(existsSync(manifestFile()), false);
    assert.equal(Object.keys(files()).length, 3);
  });

  it("does not overwrite a manifest it cannot read", async () => {
    const [reply] = await during([() => TOOLS.transform_body("made")], () =>
      writeFileSync(manifestFile(), "{ half"),
    );
    assert.match(reply, /exists but could not be parsed .* It was not modified\.$/);
    assert.equal(readFileSync(manifestFile(), "utf-8"), "{ half");
  });
});

describe("what a new body takes from its source (#355, #395)", () => {
  // Roughness and metallic are part of the appearance too: the Swift server's `BodyDescriptor.derived`
  // copies them with the colour (#386), and this server did not (#395).
  const restyle = () => sceneTools.setAppearance("alpha", [0, 0, 1], undefined, 0.25, 0.75, "bracket");
  const NAMES = { boolean_op: "union bracket", mirror_or_pattern: "bracket (mirror 0)" };
  const appearance = (body) => [body.color, body.name, body.roughness, body.metallic];

  for (const [tool, run] of Object.entries(TOOLS)) {
    it(`${tool} gives it the colour, name, roughness and metallic the source has when it is written`, async () => {
      await during([() => run("made")], restyle);
      const body = manifest().bodies.find((b) => b.id === added(tool, "made"));
      assert.deepEqual(appearance(body), [[0, 0, 1, 1], NAMES[tool] ?? "bracket", 0.25, 0.75]);
    });

    it(`${tool} leaves roughness and metallic out of a body whose source has none`, async () => {
      await during([() => run("made")]);
      const body = manifest().bodies.find((b) => b.id === added(tool, "made"));
      assert.equal("roughness" in body, false);
      assert.equal("metallic" in body, false);
    });
  }

  it("boolean_op does so for a source it removes", async () => {
    await during([() => verb.booleanOp("union", "alpha", "beta", "made", true)], restyle);
    const body = manifest().bodies.find((b) => b.id === "made");
    assert.deepEqual(appearance(body), [[0, 0, 1, 1], "union bracket", 0.25, 0.75]);
  });
});

describe("a tool that replaces the body's own file (#355)", () => {
  for (const [tool, ran] of Object.entries(IN_PLACE)) {
    it(`${tool} replaces it, keeping what changed meanwhile`, async () => {
      const [reply] = await during([() => TOOLS[tool]()], () => sceneTools.renameBody("gamma", "delta"));
      assert.deepEqual(ids(), ["alpha", "beta", "delta"]);
      assert.deepEqual(files(), { "alpha.brep": `${ran} of ALPHA`, "beta.brep": "BETA", "gamma.brep": "GAMMA" });
      assert.doesNotMatch(reply, /\/\.(transform|heal|apply)ing-/, "the staged file's name");
      assert.match(reply, /\(in place\) alpha\.brep/);
    });

    it(`${tool} goes by the volume when another writer only spelled the body's file name the other way (#392)`, async () => {
      // `café.brep` and `cafe` + a combining accent are one file on APFS and two on ext4. The edit goes
      // into the file the body names now if it is the one it was made from, and is refused if not.
      const named = "caf\u00e9.brep";
      const respelled = "cafe\u0301.brep";
      edit((m) => (m.bodies[0].file = named));
      writeFileSync(join(scene, named), "ALPHA");
      const oneFile = existsSync(join(scene, respelled));
      const [reply] = await during([() => TOOLS[tool]()], () => edit((m) => (m.bodies[0].file = respelled)));
      if (oneFile) {
        assert.match(reply, /\(in place\)/, reply);
        assert.equal(content(named), `${ran} of ALPHA`);
      } else {
        assert.match(reply, /changed while the tool ran/, reply);
        assert.equal(content(named), "ALPHA", "nothing was written");
      }
    });

    it(`${tool} leaves no file behind when its source has gone`, async () => {
      let left;
      const [reply] = await during([() => TOOLS[tool]()], async () => {
        await sceneTools.removeBody("alpha");
        left = files();
      });
      assert.equal(reply, "Body not found: alpha");
      assert.deepEqual(files(), left);
    });

    it(`${tool} does not write over a body file rewritten during its run`, async () => {
      const [reply] = await during([() => TOOLS[tool]()], () =>
        writeFileSync(join(scene, "alpha.brep"), "REWRITTEN"),
      );
      assert.equal(reply, 'Body "alpha" changed while the tool ran. Nothing was written: run it again.');
      assert.deepEqual(files(), { "alpha.brep": "REWRITTEN", "beta.brep": "BETA", "gamma.brep": "GAMMA" });
    });

    it(`two overlapping ${tool} calls on one body: one is told its change was not made`, async () => {
      const replies = await during([() => TOOLS[tool](), () => TOOLS[tool]()]);
      assert.equal(replies.filter((r) => r.includes("changed while the tool ran")).length, 1, replies.join("\n---\n"));
      assert.equal(content("alpha.brep"), `${ran} of ALPHA`);
      assert.equal(Object.keys(files()).length, 3);
    });
  }

  it("does not follow a body that now names another file", async () => {
    const [reply] = await during([() => TOOLS.transform_body()], () => {
      writeFileSync(join(scene, "other.brep"), "OTHER");
      edit((m) => (m.bodies[0].file = "other.brep"));
    });
    assert.match(reply, /changed while the tool ran/);
    assert.equal(content("other.brep"), "OTHER");
    assert.equal(content("alpha.brep"), "ALPHA");
  });
});

describe("boolean_op and its inputs (#355)", () => {
  const union = (out, removeInputs) => () => verb.booleanOp("union", "alpha", "beta", out, removeInputs);

  for (const removeInputs of [false, true]) {
    it(`says the second input has gone (removeInputs ${removeInputs})`, async () => {
      let left;
      const [reply] = await during([union("made", removeInputs)], async () => {
        await sceneTools.removeBody("beta");
        left = files();
      });
      assert.equal(reply, "Body not found: beta");
      assert.deepEqual(ids(), ["alpha", "gamma"]);
      assert.deepEqual(files(), left);
    });
  }

  it("removes its inputs and their files, keeping what changed meanwhile", async () => {
    await during([union("made", true)], () => sceneTools.renameBody("gamma", "delta"));
    assert.deepEqual(ids(), ["delta", "made"]);
    assert.equal(Object.keys(files()).length, 2);
    assert.equal(content(manifest().bodies[1].file), "boolean of ALPHA+BETA");
  });

  it("does not remove an input rewritten during its run", async () => {
    const [reply] = await during([union("made", true)], () =>
      writeFileSync(join(scene, "beta.brep"), "REWRITTEN"),
    );
    assert.equal(reply, 'Body "beta" changed while the tool ran. Nothing was written: run it again.');
    assert.deepEqual(ids(), ["alpha", "beta", "gamma"]);
    assert.deepEqual(files(), { "alpha.brep": "ALPHA", "beta.brep": "REWRITTEN", "gamma.brep": "GAMMA" });
  });

  it("gives the result an input's id when that input is removed", async () => {
    await during([union("alpha", true)]);
    assert.deepEqual(ids(), ["gamma", "alpha"]);
    assert.equal(content(manifest().bodies[1].file), "boolean of ALPHA+BETA");
    assert.equal(Object.keys(files()).length, 2);
  });

  it("refuses an input's id at once when the inputs are kept", async () => {
    writeFileSync(join(gate, "release"), "");
    const reply = text(await union("alpha", false)());
    assert.equal(reply, 'Output body id "alpha" already exists. Pass a different outputBodyId.');
    assert.equal(marked("started-"), 0, "occtkit was not run");
    assert.deepEqual(ids(), ["alpha", "beta", "gamma"]);
  });
});

describe("mirror_or_pattern adds all of its bodies or none (#355)", () => {
  it("refuses a prefix already used before running anything", async () => {
    edit((m) => m.bodies.push({ id: "mirror-alpha-0", file: "gamma.brep" }));
    writeFileSync(join(gate, "release"), "");
    const reply = text(await verb.mirrorOrPattern("alpha", "mirror", { planeNormal: [1, 0, 0] }));
    assert.equal(reply, 'Output body id "mirror-alpha-0" already exists. Pass a different outputBodyId.');
    assert.equal(marked("started-"), 0, "occtkit was not run");
  });

  it("refuses any instance id already used, not only the first, before running anything (#392)", async () => {
    const patterns = [
      ["linear", { direction: [1, 0, 0], spacing: 1, count: 3 }, "linear-alpha-2"],
      ["circular", { axisOrigin: [0, 0, 0], axisDirection: [0, 0, 1], totalCount: 4 }, "circular-alpha-3"],
    ];
    for (const [kind, params, taken] of patterns) {
      edit((m) => m.bodies.push({ id: taken, file: "gamma.brep" }));
      writeFileSync(join(gate, "release"), "");
      const reply = text(await verb.mirrorOrPattern("alpha", kind, params));
      assert.equal(reply, `Output body id "${taken}" already exists. Pass a different outputBodyId.`);
      assert.equal(marked("started-"), 0, `occtkit was run for ${kind}`);
      edit((m) => m.bodies.pop());
    }
  });

  it("refuses the lowest instance id already used, and an id of another number is no matter (#392)", async () => {
    const linear = { direction: [1, 0, 0], spacing: 1, count: 3 };
    // `-3` and `-03` and `-x` are not among the three the pattern makes, `-1` and `-2` are.
    edit((m) => m.bodies.push(...["linear-alpha-3", "linear-alpha-03", "linear-alpha-x", "linear-alpha-2", "linear-alpha-1"].map((id) => ({ id, file: "gamma.brep" }))));
    writeFileSync(join(gate, "release"), "");
    assert.equal(
      text(await verb.mirrorOrPattern("alpha", "linear", linear)),
      'Output body id "linear-alpha-1" already exists. Pass a different outputBodyId.',
    );
    assert.equal(marked("started-"), 0, "occtkit was run");
    edit((m) => (m.bodies = m.bodies.filter((b) => !["linear-alpha-1", "linear-alpha-2"].includes(b.id))));
    // Now only ids outside `-0` to `-2` are in the scene: the pattern runs.
    const reply = text(await verb.mirrorOrPattern("alpha", "linear", linear));
    assert.match(reply, /^Pattern linear on "alpha" → 3 bodies: linear-alpha-0, linear-alpha-1, linear-alpha-2/);
  });

  it("adds none when one of the ids was taken during the run", async () => {
    let left;
    const linear = () => verb.mirrorOrPattern("alpha", "linear", { direction: [1, 0, 0], spacing: 1, count: 3 });
    const [reply] = await during([linear], async () => {
      await sceneTools.renameBody("gamma", "linear-alpha-1");
      left = files();
    });
    assert.equal(reply, 'A body with id "linear-alpha-1" already exists.');
    assert.deepEqual(ids(), ["alpha", "beta", "linear-alpha-1"]);
    assert.deepEqual(files(), left);
  });
});

describe("the manifest write (#355)", () => {
  it("waits for another server's manifest.lock", async () => {
    const release = await holdLock(join(scene, "manifest.lock"));
    let pending;
    try {
      writeFileSync(join(gate, "release"), "");
      pending = TOOLS.transform_body("made");
      await until(() => marked("done-") === 1, "the run to finish");
      await sleep(300);
      assert.deepEqual(ids(), ["alpha", "beta", "gamma"], "written while the lock was held");
    } finally {
      await release();
    }
    await pending;
    assert.deepEqual(ids(), ["alpha", "beta", "gamma", "made"]);
  });

  it("gives up on a lock held too long", async () => {
    const { updateManifest } = await import("../../dist/manifest-store.js");
    const release = await holdLock(join(scene, "manifest.lock"));
    try {
      let changed = false;
      const refusal = await updateManifest(() => (changed = true), { lockWaitMs: 100 });
      assert.equal(refusal, `Timed out waiting for the manifest lock ${join(scene, "manifest.lock")}.`);
      assert.equal(changed, false);
    } finally {
      await release();
    }
  });

  it("reads again a manifest another writer is part way through", async () => {
    const { updateManifest } = await import("../../dist/manifest-store.js");
    const whole = readFileSync(manifestFile(), "utf-8");
    writeFileSync(manifestFile(), whole.slice(0, 20));
    // Longer than a few quick retries: a writer can be slow on a busy machine.
    const finished = sleep(300).then(() => writeFileSync(manifestFile(), whole));
    assert.equal(await updateManifest((m) => m.bodies.push({ id: "made", file: "made.brep" })), undefined);
    await finished;
    assert.deepEqual(ids(), ["alpha", "beta", "gamma", "made"]);
  });

  it("still writes where there is no flock(1) to lock with", async () => {
    const { updateManifest } = await import("../../dist/manifest-store.js");
    const platform = Object.getOwnPropertyDescriptor(process, "platform");
    const path = process.env.PATH;
    // Off macOS the lock is taken with flock(1); the gate directory has none.
    Object.defineProperty(process, "platform", { ...platform, value: "linux" });
    process.env.PATH = gate;
    try {
      assert.equal(await updateManifest((m) => m.bodies.push({ id: "made", file: "made.brep" })), undefined);
    } finally {
      process.env.PATH = path;
      Object.defineProperty(process, "platform", platform);
    }
    assert.deepEqual(ids(), ["alpha", "beta", "gamma", "made"]);
  });

  it("replaces the manifest rather than writing into it, and leaves no temporary file", async () => {
    const before = statSync(manifestFile()).ino;
    await during([() => TOOLS.transform_body("made")]);
    assert.notEqual(statSync(manifestFile()).ino, before);
    assert.equal(readdirSync(scene).filter((name) => name.endsWith(".tmp")).length, 0);
  });

  it("keeps manifest.lock out of get_scene's listing", async () => {
    await during([() => TOOLS.transform_body("made")]);
    assert.ok(existsSync(join(scene, "manifest.lock")), "the write left its lock file");
    const listing = text(await serverTools.getScene());
    assert.match(listing, /Output directory contents [^\n]*alpha\.brep/);
    assert.doesNotMatch(listing, /manifest\.lock/);
  });

  for (const sidecar of ["annotations", "zones", "provenance"]) {
    it(`keeps the Swift server's ${sidecar}.lock out of get_scene's listing`, async () => {
      writeFileSync(join(scene, `${sidecar}.lock`), "");
      writeFileSync(join(scene, `${sidecar}.json`), "{}");
      const listing = text(await serverTools.getScene());
      assert.match(listing, new RegExp(`Output directory contents [^\\n]*${sidecar}\\.json`));
      assert.doesNotMatch(listing, new RegExp(`${sidecar}\\.lock`));
    });
  }
});
