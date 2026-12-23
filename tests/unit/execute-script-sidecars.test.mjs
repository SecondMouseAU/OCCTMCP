/**
 * What an execute_script run that replaces the scene leaves in zones.json, provenance.json and
 * annotations.json (SecondMouseAU/OCCTMCP#403).
 *
 * The Node server runs a script in the scene directory, and the run writes the manifest itself. The
 * server tells a run that replaced the scene by the manifest being another one than before the run,
 * and then cleans the sidecars by the rule the Swift server's promotion keeps, which both are held to
 * in tests/fixtures/removed-body-sidecars.json (`replacing`; the Swift side is
 * BooleanAndScriptSidecarTests.swift): provenance.json is deleted, and the zones and dimensions of a
 * body the new scene lacks go.
 *
 * A fake "occtkit" at the front of PATH stands in for the real one, as `run <script>` and as
 * `run --serve`. It does what the first line of the script says, `// run: <json>`: with `bodies` it
 * writes a manifest of those bodies, as `ScriptContext.emit` does, and with `fail` it fails after
 * that. With `wait` it first writes `started` in the scene directory and waits for `release` there,
 * so a test can change the scene during the run. A script without the line, such as the one that
 * builds the workspace, writes nothing.
 *
 * Run with:  node --test tests/unit/
 */

import { describe, it, before, after, beforeEach } from "node:test";
import assert from "node:assert/strict";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, join } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";
import { useAccountHome } from "./helpers/account-home.mjs";
import { holdLock } from "./helpers/manifest-lock.mjs";

const fixture = JSON.parse(readFileSync(new URL("../fixtures/removed-body-sidecars.json", import.meta.url), "utf-8"));
const NAMES = ["provenance", "zones", "annotations"];

const FAKE_OCCTKIT_SOURCE = `#!/usr/bin/env node
const { existsSync, readFileSync, renameSync, writeFileSync } = require("node:fs");
const { join } = require("node:path");
const { createInterface } = require("node:readline");

async function run(scriptPath) {
  const line = readFileSync(scriptPath, "utf-8").match(/^\\/\\/ run: (.*)$/m);
  const plan = line ? JSON.parse(line[1]) : {};
  const scene = process.env.OCCTSWIFT_OUTPUT_DIR;
  if (plan.wait) {
    writeFileSync(join(scene, "started"), "");
    for (let waited = 0; !existsSync(join(scene, "release")); waited += 10) {
      if (waited > 20000) process.exit(9);
      await new Promise((done) => setTimeout(done, 10));
    }
  }
  if (plan.bodies) {
    const manifest = {
      version: 1,
      timestamp: new Date().toISOString(),
      bodies: plan.bodies.map((id) => ({ id, file: id + ".brep", format: "brep" })),
    };
    // Replaced whole, as the real one writes it.
    writeFileSync(join(scene, "manifest.json.new"), JSON.stringify(manifest));
    renameSync(join(scene, "manifest.json.new"), join(scene, "manifest.json"));
  }
  return plan.fail ? { ok: false, exit: 1, stdout: "", stderr: "the script failed" } : { ok: true, exit: 0, stdout: "ran", stderr: "" };
}

const [, argument] = process.argv.slice(2);
if (argument === "--serve") {
  let queue = Promise.resolve(); // the real loop takes one request at a time
  createInterface({ input: process.stdin }).on("line", (line) => {
    queue = queue.then(async () => {
      process.stdout.write(JSON.stringify(await run(JSON.parse(line).args[0])) + "\\n");
    });
  });
} else {
  run(argument).then((result) => {
    process.stdout.write(result.stdout);
    process.stderr.write(result.stderr);
    process.exitCode = result.exit;
  });
}
`;

let root;
let scene;
let restoreAccountHome;
let executeScript;
let serveModule;
let sceneTools;

async function until(condition, what) {
  for (let waited = 0; waited < 20_000; waited += 20) {
    if (condition()) return;
    await sleep(20);
  }
  assert.fail(`never saw ${what}`);
}

const saved = {};
function setEnv(name, value) {
  if (!(name in saved)) saved[name] = process.env[name];
  if (value === undefined) delete process.env[name];
  else process.env[name] = value;
}

const path = (name) => join(scene, `${name}.json`);
const bytes = (name) => readFileSync(path(name));
const read = (name) => JSON.parse(readFileSync(path(name), "utf-8"));
const text = (result) => result.content[0].text;
const ids = () => read("manifest").bodies.map((b) => b.id);
const sorted = (list) => (list === null ? null : [...list].sort());
const sidecarFiles = () => readdirSync(scene).filter((f) => NAMES.some((n) => f === `${n}.json` || f === `${n}.lock`));
/** A script that makes the fake occtkit do `plan`. */
const script = (plan) => `// run: ${JSON.stringify(plan)}\n`;

/** What the three sidecars hold, as the fixture's `kept` lists it. */
function held() {
  const annotations = read("annotations");
  return {
    provenance: existsSync(path("provenance")) ? Object.keys(read("provenance")) : null,
    zones: read("zones").zones.map((z) => z.zoneId),
    dimensions: annotations.dimensions.map((d) => d.id),
    primitives: annotations.primitives.map((p) => p.id),
  };
}

function assertKept(kept) {
  const now = held();
  for (const key of Object.keys(now)) assert.deepEqual(sorted(now[key]), sorted(kept[key]), key);
}

/** The sidecars as the fixture has them, written compact, so a file the server rewrites is other bytes. */
function writeSidecars() {
  for (const name of NAMES) writeFileSync(path(name), JSON.stringify(fixture.before[name]));
}

function writeScene(bodyIds = fixture.bodies) {
  const bodies = bodyIds.map((id) => ({ id, file: `${id}.brep`, format: "brep" }));
  writeFileSync(path("manifest"), JSON.stringify({ version: 1, timestamp: "t", bodies }));
}

before(async () => {
  root = mkdtempSync(join(tmpdir(), "occtmcp-script-sidecars-"));
  const bin = join(root, "bin");
  const home = join(root, "home");
  const accountHome = join(root, "account");
  scene = join(root, "scene");
  for (const dir of [bin, home, accountHome, scene]) mkdirSync(dir);
  writeFileSync(join(bin, "occtkit"), FAKE_OCCTKIT_SOURCE);
  chmodSync(join(bin, "occtkit"), 0o755);

  setEnv("PATH", bin + delimiter + process.env.PATH);
  setEnv("HOME", home);
  setEnv("OCCTMCP_OCCTKIT_WASM", undefined);
  setEnv("OCCTMCP_OUTPUT_DIR", scene);
  restoreAccountHome = useAccountHome(accountHome);
  ({ executeScript } = await import("../../dist/tools.js"));
  serveModule = await import("../../dist/occtkit-serve.js");
  sceneTools = await import("../../dist/scene-tools.js");
});

beforeEach(() => {
  rmSync(scene, { recursive: true, force: true });
  mkdirSync(scene);
  writeScene();
});

after(() => {
  serveModule.getServeProcess().shutdown();
  restoreAccountHome();
  for (const [name, value] of Object.entries(saved)) {
    if (value === undefined) delete process.env[name];
    else process.env[name] = value;
  }
  rmSync(root, { recursive: true, force: true });
});

for (const mode of ["serve", "one-shot"]) {
  describe(`execute_script cleans the sidecars of a scene its run replaced, ${mode} (#403)`, () => {
    beforeEach(() => setEnv("OCCTMCP_OCCTKIT_NO_SERVE", mode === "serve" ? undefined : "1"));

    for (const { what, newBodies, kept } of fixture.replacing) {
      it(what, async () => {
        writeSidecars();
        const reply = text(await executeScript(script({ bodies: newBodies })));
        assert.match(reply, /^Script executed successfully\./);
        assert.doesNotMatch(reply, /Warnings:/);
        assert.deepEqual(ids(), newBodies);
        assertKept(kept);
      });
    }

    it("deletes provenance.json and keeps every zone and dimension when the new scene has the same bodies", async () => {
      writeSidecars();
      const zones = bytes("zones");
      const annotations = bytes("annotations");
      await executeScript(script({ bodies: fixture.bodies }));
      assert.equal(existsSync(path("provenance")), false, "provenance.json is still there");
      assert.deepEqual(bytes("zones"), zones, "zones.json was rewritten");
      assert.deepEqual(bytes("annotations"), annotations, "annotations.json was rewritten");
    });

    it("changes nothing when the run writes no manifest", async () => {
      writeSidecars();
      const before = NAMES.map(bytes);
      assert.match(text(await executeScript(script({}))), /^Script executed successfully\./);
      assert.deepEqual(NAMES.map(bytes), before, "a sidecar was changed by a run that replaced nothing");
      assert.deepEqual(sidecarFiles().sort(), NAMES.map((n) => `${n}.json`).sort(), "a lock file was made");
    });

    it("changes nothing when the run fails and writes no manifest", async () => {
      writeSidecars();
      const before = NAMES.map(bytes);
      assert.match(text(await executeScript(script({ fail: true }))), /^Script failed\./);
      assert.deepEqual(NAMES.map(bytes), before, "a sidecar was changed by a run that replaced nothing");
    });

    it("cleans them when the run replaces the scene and then fails: the scene is the one it wrote", async () => {
      writeSidecars();
      const { newBodies, kept } = fixture.replacing[0];
      const reply = text(await executeScript(script({ bodies: newBodies, fail: true })));
      assert.match(reply, /^Script failed\./);
      assert.doesNotMatch(reply, /Warnings:/);
      assert.deepEqual(ids(), newBodies);
      assertKept(kept);
    });

    it("deletes a provenance.json left from before when the run makes the first scene", async () => {
      rmSync(path("manifest"));
      writeSidecars();
      const zones = bytes("zones");
      const annotations = bytes("annotations");
      await executeScript(script({ bodies: ["delta"] }));
      assert.equal(existsSync(path("provenance")), false, "provenance.json is still there");
      // No body is known to be gone: there was no scene to say which bodies there were.
      assert.deepEqual(bytes("zones"), zones);
      assert.deepEqual(bytes("annotations"), annotations);
    });

    it("takes another spelling of an id as the same body (SecondMouseAU/OCCTMCP#392)", async () => {
      const composed = "caf\u00e9";
      const decomposed = "cafe\u0301";
      writeScene(["alpha", "beta", composed]);
      writeSidecars();
      const zones = read("zones");
      zones.zones[1].bodyId = decomposed;
      writeFileSync(path("zones"), JSON.stringify(zones));
      // The new scene has the body again under the other spelling, so its zone stays. Those of alpha
      // and beta go, and gamma's stays: the scene the run replaced had no such body to be gone.
      await executeScript(script({ bodies: [decomposed] }));
      assert.deepEqual(read("zones").zones.map((z) => z.bodyId), [decomposed, "gamma"]);
    });

    it("makes no sidecar and no lock file where there is none", async () => {
      await executeScript(script({ bodies: ["delta"] }));
      assert.deepEqual(sidecarFiles(), []);
    });

    for (const name of NAMES) {
      it(`leaves a ${name}.json it cannot read as it is, lists it under Warnings, and cleans the other two`, async () => {
        writeSidecars();
        writeFileSync(path(name), "{ half");
        const { newBodies, kept } = fixture.replacing[0];
        const reply = text(await executeScript(script({ bodies: newBodies })));
        const verb = name === "provenance" ? "clear" : "update";
        // Between the output and the manifest, as the Swift server lists its warnings.
        assert.match(
          reply,
          new RegExp(`^Script executed successfully\\.\\n\\nOutput:\\nran\\n\\nWarnings:\\nFailed to ${verb} ${name}\\.json: .*\\n\\nManifest:\\n`),
        );
        assert.equal(readFileSync(path(name), "utf-8"), "{ half", "the file changed");
        if (name !== "provenance") assert.equal(existsSync(path("provenance")), false);
        if (name !== "zones") assert.deepEqual(sorted(read("zones").zones.map((z) => z.zoneId)), sorted(kept.zones));
        if (name !== "annotations") {
          assert.deepEqual(sorted(read("annotations").dimensions.map((d) => d.id)), sorted(kept.dimensions));
        }
      });
    }

    it("takes a manifest a tool of this server wrote during a run that wrote none for the tool's", async () => {
      writeSidecars();
      const run = executeScript(script({ wait: true }));
      await until(() => existsSync(join(scene, "started")), "the run start");
      assert.equal(text(await sceneTools.renameBody("gamma", "omega")), 'Renamed "gamma" → "omega".');
      writeFileSync(join(scene, "release"), "");
      assert.match(text(await run), /^Script executed successfully\./);
      // provenance.json is there, with the record the rename moved: the run replaced no scene.
      assert.deepEqual(Object.keys(read("provenance")).sort(), ["alpha-mirror", "beta", "omega"]);
      assert.equal(read("zones").zones.length, fixture.before.zones.zones.length);
    });

    it("keeps the records of a body another call adds after the run, provenance included (#404)", async () => {
      writeSidecars();
      const release = await holdLock(join(scene, "provenance.lock"));
      const run = executeScript(script({ bodies: ["delta"] }));
      await until(() => ids().join() === "delta", "the run's manifest");
      // Long enough for the server to have read the run's manifest and be waiting for the lock.
      await sleep(500);
      writeScene(["delta", "gamma"]);
      await release();
      assert.match(text(await run), /^Script executed successfully\./);
      assertKept({ provenance: ["gamma"], zones: ["zone:gamma#0"], dimensions: ["dim_gamma"], primitives: ["wp_sketch", "pts"] });
    });

    it("lists a file it could not clean after a script that failed, too", async () => {
      writeSidecars();
      writeFileSync(path("zones"), "{ half");
      const reply = text(await executeScript(script({ bodies: ["delta"], fail: true })));
      assert.match(reply, /^Script failed\.\n\n[^]*\n\nWarnings:\nFailed to update zones\.json: /);
    });
  });
}
