/**
 * No tool writes over a file of the scene through a path its caller names (SecondMouseAU/OCCTMCP#384).
 *
 * The tools that take such a path are found by walking the registered tools, so that a new one that
 * takes an output path and does not claim it fails here: every path-like input of every tool is
 * listed below as an input, an output, or not a path, and every output is called with each file of
 * the scene, by its name and through a symlink, and must refuse it and change nothing.
 *
 * The fake "occtkit" stands in for the verbs. It logs each call, so that a refusal is shown to come
 * before any work, and makes the file it was asked for. A run that writes an export waits at a gate
 * while the gate holds a file named `hold`, so that the test can change the scene meanwhile.
 *
 * Run with:  node --test tests/unit/
 */

import { describe, it, before, after, beforeEach, afterEach } from "node:test";
import assert from "node:assert/strict";
import {
  chmodSync,
  existsSync,
  linkSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  readlinkSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, dirname, join } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";
import { useAccountHome } from "./helpers/account-home.mjs";

const FAKE_OCCTKIT_SOURCE = `#!/usr/bin/env node
const { appendFileSync, existsSync, readFileSync, writeFileSync } = require("node:fs");
const { join } = require("node:path");

const [verb, first, second] = process.argv.slice(2);
const gate = process.env.FAKE_OCCTKIT_GATE;

async function main() {
  appendFileSync(join(gate, "runs.log"), verb + "\\n");
  if (verb === "run") {
    const script = readFileSync(first, "utf-8");
    const wrote = script.match(/print\\("Wrote (.*)"\\)/);
    // The workspace's build is no export, and does not wait.
    if (!wrote) return;
    writeFileSync(join(gate, "started-" + process.pid), "");
    // A writer makes its file before it is done with it.
    writeFileSync(wrote[1], "PARTIAL");
    for (let waited = 0; existsSync(join(gate, "hold")); waited += 10) {
      if (waited > 20000) process.exit(9);
      await new Promise((done) => setTimeout(done, 10));
    }
    if (existsSync(join(gate, "fail"))) {
      process.stderr.write("Error: could not write " + wrote[1] + "\\n");
      process.exit(1);
    }
    writeFileSync(wrote[1], "EXPORTED");
    // A text glTF has a buffer file beside it, named after it.
    if (wrote[1].endsWith(".gltf")) writeFileSync(wrote[1].replace(/\.gltf$/, ".bin"), "BUFFER");
    return;
  }
  if (verb === "graph-compact" || verb === "graph-dedup") {
    writeFileSync(second, verb + " of " + readFileSync(first, "utf-8"));
    process.stdout.write(JSON.stringify({ output: second }));
    return;
  }
  const request = JSON.parse(readFileSync(first, "utf-8"));
  const output = request.outputPath ?? request.output;
  writeFileSync(output, "MADE BY " + verb);
  process.stdout.write(JSON.stringify({ outputPath: output }));
}
main();
`;

/** Inputs that name a file that is read, and nothing is written to. */
const INPUTS = {
  feature_recognize: ["brep_path"],
  graph_compact: ["brep_path"],
  graph_dedup: ["brep_path"],
  graph_ml: ["brep_path"],
  graph_validate: ["brep_path"],
  import_file: ["inputPath"],
  inspect_assembly: ["inputPath"],
  read_brep: ["inputPath"],
  set_assembly_metadata: ["inputPath"],
};

/** Inputs that look like a path and are the id of a body in the scene. */
const IDENTIFIERS = {
  apply_feature: ["outputBodyId"],
  boolean_op: ["outputBodyId"],
  heal_shape: ["outputBodyId"],
  mirror_or_pattern: ["outputBodyId", "outputBodyIdPrefix"],
  transform_body: ["outputBodyId"],
};

/**
 * Inputs that name a file the tool writes. `args` makes a call with `path` as that input and no
 * other fault; `ext` is an extension the call needs, and then only a link with it is tried;
 * `editsBody` is for a tool that replaces a body's file as an in-place edit does, which is no
 * overwrite; `makesDirectory` is for a tool that makes the directory of a path that is not there.
 */
const OUTPUTS = {
  export_scene: {
    property: "outputPath",
    args: (path) => ({ format: "brep", outputPath: path }),
    makesDirectory: true,
  },
  generate_drawing: {
    property: "outputPath",
    args: (path) => ({ bodyId: "alpha", outputPath: path, spec: {} }),
  },
  generate_mesh: {
    property: "outputPath",
    args: (path) => ({ bodyId: "alpha", outputPath: path }),
    makesDirectory: true,
  },
  graph_compact: {
    property: "output_path",
    args: (path) => ({ brep_path: join(scene, "beta.brep"), output_path: path }),
    editsBody: true,
  },
  graph_dedup: {
    property: "output_path",
    args: (path) => ({ brep_path: join(scene, "beta.brep"), output_path: path }),
    editsBody: true,
  },
  render_preview: {
    property: "outputPath",
    args: (path) => ({ outputPath: path }),
    makesDirectory: true,
  },
  set_assembly_metadata: {
    property: "outputPath",
    args: (path) => ({ inputPath: join(scene, "beta.brep"), outputPath: path, metadata: {} }),
    makesDirectory: true,
  },
  simplify_mesh: {
    property: "outputPath",
    args: (path) => ({ bodyId: "alpha", outputPath: path, targetReduction: 0.5 }),
    ext: ".stl",
    makesDirectory: true,
  },
};

let root;
let gate;
let scene;
let originalPath;
let originalOutputDir;
let restoreAccountHome;
let server;
let catalog;
let sceneTools;
let manifestStore;

const text = (r) => r.content[0].text;
const manifestFile = () => join(scene, "manifest.json");
const manifest = () => JSON.parse(readFileSync(manifestFile(), "utf-8"));
const file = (name) => join(scene, name);
const runs = () =>
  existsSync(join(gate, "runs.log")) ? readFileSync(join(gate, "runs.log"), "utf-8").split("\n").filter(Boolean) : [];
const call = async (name, args) => text(await server._registeredTools[name].handler(args, {}));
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

/** Every file under `dir`, with its contents, so that a change anywhere shows. */
function snapshot(dir = scene, found = {}) {
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const path = join(dir, entry.name);
    if (entry.isDirectory()) snapshot(path, found);
    else if (entry.isSymbolicLink()) found[path] = `-> ${readlinkSync(path)}`;
    else found[path] = readFileSync(path, "utf-8");
  }
  return found;
}

before(async () => {
  originalPath = process.env.PATH;
  originalOutputDir = process.env.OCCTMCP_OUTPUT_DIR;
  root = mkdtempSync(join(tmpdir(), "occtmcp-caller-output-"));
  restoreAccountHome = useAccountHome(root); // where the lock around `occtkit run` goes
  const bin = join(root, "bin");
  mkdirSync(bin);
  writeFileSync(join(bin, "occtkit"), FAKE_OCCTKIT_SOURCE);
  chmodSync(join(bin, "occtkit"), 0o755);
  process.env.PATH = bin + delimiter + originalPath;
  const { createServer } = await import("../../dist/index.js");
  server = createServer();
  catalog = JSON.parse(text(await server._registeredTools.get_api_reference.handler({ category: "mcp_tools" }, {})));
  sceneTools = await import("../../dist/scene-tools.js");
  manifestStore = await import("../../dist/manifest-store.js");
});

beforeEach(() => {
  scene = mkdtempSync(join(root, "scene-"));
  gate = mkdtempSync(join(root, "gate-"));
  const bodies = ["alpha", "beta"].map((id) => ({ id, file: `${id}.brep`, format: "brep" }));
  bodies.push({ id: "mesh", file: "mesh.stl", format: "stl" });
  for (const b of bodies) writeFileSync(file(b.file), b.id.toUpperCase());
  writeFileSync(file("graph-0.json"), "GRAPH");
  writeFileSync(file("graph-0.sqlite"), "GRAPH-SQLITE");
  writeFileSync(
    manifestFile(),
    JSON.stringify({
      version: 1,
      timestamp: "t",
      bodies,
      graphs: [{ id: "g", file: "graph-0.json" }],
    }),
  );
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

/** The files of the scene that a write must not land on, by name. */
const SIDECARS = [
  "manifest.json",
  "manifest.lock",
  "annotations.json",
  "annotations.lock",
  "zones.json",
  "zones.lock",
  "provenance.json",
  "provenance.lock",
  "selection.json",
  "host.lock",
  "host.json",
];

/** The scene with every file there is to protect in it. */
function fillScene() {
  for (const name of SIDECARS) if (name !== "manifest.json") writeFileSync(file(name), `SIDECAR ${name}`);
  mkdirSync(file("highlight_requests"));
  writeFileSync(file("highlight_requests/request.json"), "REQUEST");
}

describe("the tools that take a path (SecondMouseAU/OCCTMCP#384)", () => {
  it("is every path-like input of every tool, each listed as an input, an output or an identifier", () => {
    const unlisted = [];
    for (const tool of catalog.tools) {
      for (const [property, schema] of Object.entries(tool.inputSchema.properties ?? {})) {
        if (!/path|file|dir|output|dest|target|save|write|export/i.test(property)) continue;
        // A number or a flag names no file (`targetReduction`).
        if (["number", "integer", "boolean"].includes(schema.type)) continue;
        const listed =
          INPUTS[tool.name]?.includes(property) ||
          IDENTIFIERS[tool.name]?.includes(property) ||
          OUTPUTS[tool.name]?.property === property;
        if (!listed) unlisted.push(`${tool.name}.${property}`);
      }
    }
    assert.deepEqual(
      unlisted,
      [],
      "an input that names a file the tool writes goes through claimOutput (src/caller-output.ts) " +
        "and is listed in OUTPUTS here; one that is only read is listed in INPUTS",
    );
  });

  it("lists only inputs that the tools have", () => {
    const properties = (name) => Object.keys(catalog.tools.find((t) => t.name === name)?.inputSchema.properties ?? {});
    for (const [table, rows] of [
      ["INPUTS", INPUTS],
      ["IDENTIFIERS", IDENTIFIERS],
      ["OUTPUTS", Object.fromEntries(Object.entries(OUTPUTS).map(([k, v]) => [k, [v.property]]))],
    ]) {
      for (const [name, list] of Object.entries(rows)) {
        for (const property of list) {
          assert.ok(properties(name).includes(property), `${table}: ${name} has no input ${property}`);
        }
      }
    }
  });

  for (const [tool, row] of Object.entries(OUTPUTS)) {
    describe(tool, () => {
      /** The paths a call is made with for `target`: its name, and a symlink to it. */
      function pathsTo(target) {
        const ext = row.ext ?? "";
        const link = join(root, `link-${tool}-${Math.random().toString(36).slice(2)}${ext}`);
        symlinkSync(target, link);
        return [...(row.ext ? [] : [target]), link];
      }

      const targets = () => [
        ...SIDECARS.map((name) => file(name)),
        file("highlight_requests/request.json"),
        file("graph-0.json"),
        file("graph-0.sqlite"),
        ...(row.editsBody ? [] : [file("alpha.brep"), file("mesh.stl")]),
      ];

      it("refuses each file of the scene, by name and through a symlink, and changes nothing", async () => {
        fillScene();
        const before = snapshot();
        for (const target of targets()) {
          for (const path of pathsTo(target)) {
            const reply = await call(tool, row.args(path));
            assert.match(reply, /Nothing was written/, `${target} through ${path}: ${reply}`);
            assert.match(reply, /never writes over a file of the scene/, reply);
            assert.deepEqual(snapshot(), before, `${path} changed the scene`);
            assert.deepEqual(runs(), [], `${path}: work was done before the refusal`);
          }
        }
      });

      it("never writes into a second name of a file of the scene", async () => {
        fillScene();
        const before = snapshot();
        const hard = join(root, `hard-${tool}${row.ext ?? ""}`);
        linkSync(file("annotations.json"), hard);
        try {
          const reply = await call(tool, row.args(hard));
          // A tool that replaces a body's file as an edit renames over the name it is given, which
          // leaves the other names of the file as they were; any other tool refuses the name.
          if (!row.editsBody) assert.match(reply, /Nothing was written/, reply);
          assert.deepEqual(snapshot(), before);
          assert.equal(readFileSync(file("annotations.json"), "utf-8"), "SIDECAR annotations.json");
        } finally {
          rmSync(hard, { force: true });
        }
      });

      if (!row.makesDirectory) {
        it("refuses a path whose directory is not there, and makes none", async () => {
          const out = join(root, "no-such-directory", `out${row.ext ?? ".out"}`);
          const reply = await call(tool, row.args(out));
          assert.match(reply, /does not exist\. Nothing was written\./, reply);
          assert.ok(!reply.includes(".partial"), reply);
          assert.equal(existsSync(join(root, "no-such-directory")), false);
          assert.deepEqual(runs(), [], "work was done before the refusal");
        });
      }

      it("writes a file of the scene directory that is none of the scene's", async () => {
        const out = file(`made${row.ext ?? ".out"}`);
        const reply = await call(tool, row.args(out));
        assert.doesNotMatch(reply, /Nothing was written/, reply);
        assert.ok(existsSync(out), `${out} was not written: ${reply}`);
        assert.deepEqual(
          readdirSync(scene).filter((name) => name.endsWith(".partial")),
          [],
          "a file of the call's own was left behind",
        );
      });
    });
  }
});

describe("export_scene (SecondMouseAU/OCCTMCP#384)", () => {
  const gated = (call, change) => async () => {
    writeFileSync(join(gate, "hold"), "");
    const pending = call();
    await until(() => readdirSync(gate).some((name) => name.startsWith("started-")), "the export to start");
    await change();
    rmSync(join(gate, "hold"));
    return text(await pending);
  };

  it("writes the target only when the export is whole, and holds no lock while it runs", async () => {
    const out = join(root, "out.step");
    let lockWasFree = false;
    let targetWhileRunning = true;
    const reply = await gated(
      () => sceneTools.exportScene("step", out),
      async () => {
        targetWhileRunning = existsSync(out);
        // Another writer is not made to wait for a long export.
        const started = Date.now();
        await manifestStore.withSceneLock(() => {});
        lockWasFree = Date.now() - started < 2000;
      },
    )();
    assert.equal(targetWhileRunning, false, "the export was written to its target while it ran");
    assert.ok(lockWasFree, "another writer waited for the export");
    assert.match(reply, /^Exported 3 bodies/);
    assert.equal(readFileSync(out, "utf-8"), "EXPORTED");
  });

  it("is refused when its path becomes a body's file while the export runs", async () => {
    const out = file("made.step");
    const reply = await gated(
      () => sceneTools.exportScene("step", out),
      () => {
        writeFileSync(out, "THEIRS");
        edit((m) => m.bodies.push({ id: "made", file: "made.step", format: "step" }));
      },
    )();
    assert.equal(
      reply,
      `${out} became the file of body "made" while the tool ran. Nothing was written: run it again.`,
    );
    assert.equal(readFileSync(out, "utf-8"), "THEIRS");
    assert.deepEqual(readdirSync(scene).filter((name) => name.endsWith(".partial")), []);
  });

  it("is refused when its path becomes the manifest's through a link made while it runs", async () => {
    const out = join(root, "late.step");
    const reply = await gated(
      () => sceneTools.exportScene("step", out),
      () => symlinkSync(manifestFile(), out),
    )();
    assert.match(reply, /became manifest\.json, a file the scene keeps while the tool ran\. Nothing was written/);
    assert.equal(manifest().timestamp, "t");
    rmSync(out);
  });

  it("leaves nothing behind when the export fails", async () => {
    writeFileSync(join(gate, "fail"), "");
    const out = file("failed.step");
    const reply = await call("export_scene", { format: "step", outputPath: out });
    assert.match(reply, /^Export failed\./);
    assert.ok(reply.includes(`could not write ${out}`), reply);
    assert.ok(!reply.includes(".partial"), reply);
    assert.equal(existsSync(out), false);
    assert.deepEqual(readdirSync(scene).filter((name) => name.endsWith(".partial")), []);
  });

  it("leaves no directory it made when the export fails", async () => {
    writeFileSync(join(gate, "fail"), "");
    const out = join(root, "new-directory", "deeper", "failed.step");
    const reply = await call("export_scene", { format: "step", outputPath: out });
    assert.match(reply, /^Export failed\./);
    assert.equal(existsSync(join(root, "new-directory")), false, "a directory of the failed call was left");
  });

  it("moves the buffer file of a text glTF with it, and leaves no directory of its own", async () => {
    const out = join(root, "model.gltf");
    const reply = await call("export_scene", { format: "gltf", outputPath: out });
    assert.match(reply, /^Exported 3 bodies/);
    assert.equal(readFileSync(out, "utf-8"), "EXPORTED");
    assert.equal(readFileSync(join(root, "model.bin"), "utf-8"), "BUFFER");
    assert.deepEqual(readdirSync(root).filter((name) => name.endsWith(".partial")), []);
  });

  it("answers the unparsed manifest for a path in the scene directory, and writes nothing", async () => {
    writeFileSync(manifestFile(), "{ half");
    const reply = await call("export_scene", { format: "step", outputPath: file("out.step") });
    assert.match(reply, /^Manifest .* exists but could not be parsed .* It was not modified\.$/);
    assert.equal(existsSync(file("out.step")), false);
    assert.deepEqual(runs(), []);
  });

  it("makes the directory of a path that is not there", async () => {
    const out = join(root, "new-directory", "deeper", "out.step");
    const reply = await call("export_scene", { format: "step", outputPath: out });
    assert.match(reply, /^Exported 3 bodies/);
    assert.equal(readFileSync(out, "utf-8"), "EXPORTED");
    assert.deepEqual(readdirSync(dirname(out)), ["out.step"]);
  });
});
