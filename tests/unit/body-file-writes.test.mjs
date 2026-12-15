/**
 * A tool that writes to a path its caller named must not write onto a body's file without the checks
 * an in-place edit makes (SecondMouseAU/OCCTMCP#377): graph_compact and graph_dedup replace the file
 * as such an edit does, and export_scene does not write over it at all. Every such tool writes to a
 * file of its own beside the path and moves it into place at the end (SecondMouseAU/OCCTMCP#384).
 *
 * The fake "occtkit" stands in for the graph verbs and for `run`. A graph verb, or a run, waits at a
 * gate while the gate holds a file named `hold`, so that the test can change the scene meanwhile.
 *
 * Run with:  node --test tests/unit/
 */

import { describe, it, before, after, beforeEach, afterEach } from "node:test";
import assert from "node:assert/strict";
import {
  chmodSync,
  existsSync,
  linkSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, join } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";
import { useAccountHome } from "./helpers/account-home.mjs";
import { holdLock } from "./helpers/manifest-lock.mjs";

const FAKE_OCCTKIT_SOURCE = `#!/usr/bin/env node
const { appendFileSync, existsSync, readFileSync, writeFileSync } = require("node:fs");
const { join } = require("node:path");

const [verb, first, second] = process.argv.slice(2);
const gate = process.env.FAKE_OCCTKIT_GATE;

async function main() {
  appendFileSync(join(gate, "runs.log"), verb + "\\n");
  writeFileSync(join(gate, "started-" + process.pid), "");
  for (let waited = 0; existsSync(join(gate, "hold")); waited += 10) {
    if (waited > 20000) process.exit(9);
    await new Promise((done) => setTimeout(done, 10));
  }
  if (verb === "run") {
    const wrote = readFileSync(first, "utf-8").match(/print\\("Wrote (.*)"\\)/);
    if (wrote) writeFileSync(wrote[1], "EXPORTED");
    return;
  }
  if (readFileSync(first, "utf-8") === "BROKEN") {
    process.stderr.write("Error: could not write " + second + "\\n");
    process.exit(1);
  }
  writeFileSync(second, verb + " of " + readFileSync(first, "utf-8"));
  process.stdout.write(JSON.stringify({ nodesBefore: 2, nodesAfter: 1, output: second }));
}
main();
`;

let root;
let gate;
let scene;
let originalPath;
let originalOutputDir;
let restoreAccountHome;
let graph;
let sceneTools;
let ignoresCase;

const text = (r) => r.content[0].text;
const manifestFile = () => join(scene, "manifest.json");
const manifest = () => JSON.parse(readFileSync(manifestFile(), "utf-8"));
const file = (name) => join(scene, name);
const read = (name) => readFileSync(file(name), "utf-8");
const runs = () =>
  existsSync(join(gate, "runs.log")) ? readFileSync(join(gate, "runs.log"), "utf-8").split("\n").filter(Boolean) : [];
/** What a staged result would be left behind as: the directory a call makes beside its path. */
const staged = () => readdirSync(scene).filter((name) => name.endsWith(".partial"));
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

/** Starts the call, makes `change` while its run is under way, then lets the run finish. */
async function during(call, change, started = 1) {
  writeFileSync(join(gate, "hold"), "");
  const pending = call();
  await until(
    () => readdirSync(gate).filter((name) => name.startsWith("started-")).length >= started,
    "the run to start",
  );
  await change();
  rmSync(join(gate, "hold"));
  return text(await pending);
}

const GRAPH_TOOLS = {
  graph_compact: ["graph-compact", (input, output) => graph.graphCompact(input, output)],
  graph_dedup: ["graph-dedup", (input, output) => graph.graphDedup(input, output)],
};

before(async () => {
  originalPath = process.env.PATH;
  originalOutputDir = process.env.OCCTMCP_OUTPUT_DIR;
  root = mkdtempSync(join(tmpdir(), "occtmcp-body-writes-"));
  restoreAccountHome = useAccountHome(root); // where the lock around `occtkit run` goes
  const bin = join(root, "bin");
  mkdirSync(bin);
  writeFileSync(join(bin, "occtkit"), FAKE_OCCTKIT_SOURCE);
  chmodSync(join(bin, "occtkit"), 0o755);
  process.env.PATH = bin + delimiter + originalPath;
  writeFileSync(join(root, "Probe"), "");
  ignoresCase = existsSync(join(root, "probe"));
  graph = await import("../../dist/graph-tools.js");
  sceneTools = await import("../../dist/scene-tools.js");
});

beforeEach(() => {
  scene = mkdtempSync(join(root, "scene-"));
  gate = mkdtempSync(join(root, "gate-"));
  const bodies = ["alpha", "beta"].map((id) => ({ id, file: `${id}.brep`, format: "brep" }));
  for (const b of bodies) writeFileSync(file(b.file), b.id.toUpperCase());
  writeFileSync(manifestFile(), JSON.stringify({ version: 1, timestamp: "t", bodies }));
  process.env.OCCTMCP_OUTPUT_DIR = scene;
  process.env.FAKE_OCCTKIT_GATE = gate;
  sceneTools.clearHistory();
});

afterEach(() => {
  for (const dir of [scene, gate]) rmSync(dir, { recursive: true, force: true });
});

after(() => {
  restoreAccountHome();
  process.env.PATH = originalPath;
  delete process.env.FAKE_OCCTKIT_GATE;
  if (originalOutputDir === undefined) delete process.env.OCCTMCP_OUTPUT_DIR;
  else process.env.OCCTMCP_OUTPUT_DIR = originalOutputDir;
  rmSync(root, { recursive: true, force: true });
});

for (const [tool, [verb, run]] of Object.entries(GRAPH_TOOLS)) {
  describe(`${tool} onto a body's file (#377)`, () => {
    it("replaces it whole, writes the manifest, and names the path it was given", async () => {
      linkSync(file("alpha.brep"), join(scene, "alpha.kept"));
      const reply = await run(file("alpha.brep"), file("alpha.brep"));
      assert.equal(JSON.parse(text(reply)).output, file("alpha.brep"));
      assert.equal(read("alpha.brep"), `${verb} of ALPHA`);
      assert.equal(read("alpha.kept"), "ALPHA", "the old file was written into");
      assert.notEqual(manifest().timestamp, "t", "nothing tells a viewer to reload");
      assert.equal(sceneTools.__test.history.length, 1);
      assert.deepEqual(staged(), []);
    });

    it("leaves a file another writer changed during the run", async () => {
      const reply = await during(
        () => run(file("beta.brep"), file("alpha.brep")),
        () => writeFileSync(file("alpha.brep"), "THEIRS"),
      );
      assert.equal(reply, 'Body "alpha" changed while the tool ran. Nothing was written: run it again.');
      assert.equal(read("alpha.brep"), "THEIRS");
      assert.equal(manifest().timestamp, "t");
      assert.deepEqual(staged(), []);
    });

    it("does not write the file of a body removed during the run", async () => {
      const reply = await during(
        () => run(file("beta.brep"), file("alpha.brep")),
        () => edit((m) => m.bodies.splice(0, 1)),
      );
      assert.equal(reply, "Body not found: alpha");
      assert.equal(read("alpha.brep"), "ALPHA");
      assert.deepEqual(staged(), []);
    });

    it("waits for another server's manifest.lock", async () => {
      const release = await holdLock(file("manifest.lock"));
      let pending;
      try {
        pending = run(file("beta.brep"), file("alpha.brep"));
        await until(() => runs().length === 1, "the run");
        await sleep(300);
        assert.equal(read("alpha.brep"), "ALPHA", "written while the lock was held");
        writeFileSync(file("alpha.brep"), "THEIRS");
      } finally {
        await release();
      }
      assert.match(text(await pending), /^Body "alpha" changed while the tool ran\./);
      assert.equal(read("alpha.brep"), "THEIRS");
    });

    it("refuses a body that is not BREP, and runs nothing", async () => {
      edit((m) => (m.bodies[0].format = "stl"));
      const reply = text(await run(file("beta.brep"), file("alpha.brep")));
      assert.match(reply, /^Body "alpha" has format "stl"\. This tool edits brep bodies only/);
      assert.equal(read("alpha.brep"), "ALPHA");
      assert.deepEqual(runs(), []);
    });

    it("refuses a body file that is not there", async () => {
      rmSync(file("alpha.brep"));
      const reply = text(await run(file("beta.brep"), file("alpha.brep")));
      assert.match(reply, /^Failed to read BREP at .*alpha\.brep: /);
      assert.equal(existsSync(file("alpha.brep")), false);
      assert.deepEqual(runs(), []);
    });

    it("takes a symlink to a body's file for that file", async () => {
      const other = join(root, "link.brep");
      symlinkSync(file("alpha.brep"), other);
      try {
        const reply = await during(
          () => run(file("beta.brep"), other),
          () => writeFileSync(file("alpha.brep"), "THEIRS"),
        );
        assert.match(reply, /^Body "alpha" changed while the tool ran\./);
        assert.equal(read("alpha.brep"), "THEIRS");
        assert.ok(lstatSync(other).isSymbolicLink());
      } finally {
        rmSync(other);
      }
    });

    it("follows a symlink to another file in the scene, and keeps the link", async () => {
      writeFileSync(file("real-target.brep"), "OTHER");
      symlinkSync(file("real-target.brep"), file("to-other.brep"));
      await run(file("beta.brep"), file("to-other.brep"));
      assert.ok(lstatSync(file("to-other.brep")).isSymbolicLink());
      assert.equal(read("real-target.brep"), `${verb} of BETA`);
    });

    it("leaves the body's file alone when given a second name of it outside the scene", async () => {
      const hard = join(root, `hard-${tool}.brep`);
      linkSync(file("alpha.brep"), hard);
      const before = read("alpha.brep");
      try {
        await run(file("beta.brep"), hard);
        assert.equal(read("alpha.brep"), before);
        assert.equal(readFileSync(hard, "utf-8"), `${verb} of BETA`);
      } finally {
        rmSync(hard, { force: true });
      }
    });

    it("keeps a symlinked body file a symlink", async () => {
      writeFileSync(file("real.brep"), "ALPHA");
      rmSync(file("alpha.brep"));
      symlinkSync(file("real.brep"), file("alpha.brep"));
      await run(file("beta.brep"), file("alpha.brep"));
      assert.ok(lstatSync(file("alpha.brep")).isSymbolicLink());
      assert.equal(read("real.brep"), `${verb} of BETA`);
    });

    it("takes a body's file named in another case for that file, where the volume does", async (t) => {
      if (!ignoresCase) return t.skip("the volume tells names apart by case");
      const reply = await during(
        () => run(file("beta.brep"), file("ALPHA.brep")),
        () => writeFileSync(file("alpha.brep"), "THEIRS"),
      );
      assert.match(reply, /^Body "alpha" changed while the tool ran\./);
      assert.equal(read("alpha.brep"), "THEIRS");
    });

    it("does not write over a file that became a body's during the run", async () => {
      const reply = await during(
        () => run(file("alpha.brep"), file("made.brep")),
        () => {
          writeFileSync(file("made.brep"), "THEIRS");
          edit((m) => m.bodies.push({ id: "made", file: "made.brep", format: "brep" }));
        },
      );
      assert.match(reply, /became the file of body "made" while the tool ran\. Nothing was written: run it again\.$/);
      assert.equal(read("made.brep"), "THEIRS");
      assert.deepEqual(staged(), []);
    });

    it("writes a new file in the scene, and leaves the manifest alone", async () => {
      const before = readFileSync(manifestFile(), "utf-8");
      const reply = JSON.parse(text(await run(file("alpha.brep"), file("made.brep"))));
      assert.equal(reply.output, file("made.brep"));
      assert.equal(read("made.brep"), `${verb} of ALPHA`);
      assert.equal(readFileSync(manifestFile(), "utf-8"), before);
      assert.deepEqual(staged(), []);
    });

    it("writes outside the scene as before, though the manifest cannot be parsed", async () => {
      writeFileSync(manifestFile(), "{ half");
      const out = join(root, `${tool}.brep`);
      await run(file("alpha.brep"), out);
      assert.equal(readFileSync(out, "utf-8"), `${verb} of ALPHA`);
    });

    it("writes nothing in the scene while the manifest cannot be parsed", async () => {
      writeFileSync(manifestFile(), "{ half");
      const reply = text(await run(file("beta.brep"), file("alpha.brep")));
      assert.match(reply, /^Manifest .* exists but could not be parsed .* It was not modified\.$/);
      assert.equal(read("alpha.brep"), "ALPHA");
      assert.deepEqual(runs(), []);
    });

    it("names the path it was given when the verb fails", async () => {
      writeFileSync(file("beta.brep"), "BROKEN");
      const reply = text(await run(file("beta.brep"), file("alpha.brep")));
      assert.match(reply, new RegExp(`^occtkit ${verb} failed\\.`));
      assert.ok(reply.includes(`could not write ${file("alpha.brep")}`), reply);
      assert.ok(!reply.includes(".partial"), reply);
      assert.equal(read("alpha.brep"), "ALPHA");
    });
  });
}

describe("export_scene onto a body's file (#377)", () => {
  const refused = (id) =>
    `export_scene: outputPath is the file of body "${id}". A tool never writes over a file of the scene: ` +
    "give another outputPath. Nothing was written.";

  /** The scene is as it was, and no script was run. */
  function untouched() {
    assert.equal(read("alpha.brep"), "ALPHA");
    assert.equal(read("beta.brep"), "BETA");
    assert.deepEqual(runs(), []);
  }

  for (const [name, format, ids] of [
    ["the only body exported", "brep", ["alpha"]],
    ["a body that is not exported", "step", ["beta"]],
    ["one of several", "stl", undefined],
  ]) {
    it(`is refused for ${name}, as ${format}`, async () => {
      assert.equal(text(await sceneTools.exportScene(format, file("alpha.brep"), ids)), refused("alpha"));
      untouched();
    });
  }

  it("is refused through a symlink or a second name of the file", async () => {
    for (const [name, make] of [["sym.brep", symlinkSync], ["hard.brep", linkSync]]) {
      const other = join(root, name);
      make(file("alpha.brep"), other);
      try {
        assert.equal(text(await sceneTools.exportScene("brep", other, ["beta"])), refused("alpha"), name);
      } finally {
        rmSync(other);
      }
    }
    untouched();
  });

  it("is refused for another case of the name, where the volume ignores case", async (t) => {
    if (!ignoresCase) return t.skip("the volume tells names apart by case");
    assert.equal(text(await sceneTools.exportScene("brep", file("Alpha.BREP"))), refused("alpha"));
    untouched();
  });

  it("is refused for a relative path to a body's file", async () => {
    const cwd = process.cwd();
    process.chdir(scene);
    try {
      assert.equal(text(await sceneTools.exportScene("brep", "alpha.brep")), refused("alpha"));
    } finally {
      process.chdir(cwd);
    }
    untouched();
  });

  it("looks again when it moves the export into place", async () => {
    const out = file("made.brep");
    const reply = await during(
      () => sceneTools.exportScene("brep", out),
      // The run under way is the workspace's build, which comes before the export's turn.
      () => {
        writeFileSync(out, "THEIRS");
        edit((m) => m.bodies.push({ id: "made", file: "made.brep", format: "brep" }));
      },
    );
    assert.equal(
      reply,
      `${out} became the file of body "made" while the tool ran. Nothing was written: run it again.`,
    );
    assert.equal(read("made.brep"), "THEIRS");
    assert.deepEqual(staged(), []);
  });

  it("still writes another file in the scene", async () => {
    const reply = text(await sceneTools.exportScene("step", file("out.step")));
    assert.match(reply, /^Exported 2 bodies/);
    assert.equal(read("out.step"), "EXPORTED");
  });
});
