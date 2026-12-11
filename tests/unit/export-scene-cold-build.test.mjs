/**
 * Regression test for #338: the first `occtkit run` on a machine compiles the script workspace
 * (OCCTSwift and its dependencies), which takes minutes, and export_scene gave that build the same
 * limit as the export itself, so the export failed on a clean runner. The build now has a limit of
 * its own, and the export keeps a short one.
 *
 * A fake "occtkit" at the front of PATH stands in for the real one (ESM named exports are not
 * reconfigurable, so nothing can be stubbed in place). Like the real workspace it is slow on the
 * first script it is given, whichever that is, and quick afterwards. A run that is killed before it
 * finishes leaves nothing built. The tests run in order, as one server's lifetime: the build is
 * remembered for the life of the process.
 *
 * Run with:  node --test tests/unit/
 */

import { describe, it, before, after, beforeEach } from "node:test";
import assert from "node:assert/strict";
import {
  mkdirSync,
  mkdtempSync,
  rmSync,
  writeFileSync,
  readFileSync,
  chmodSync,
  existsSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join, delimiter } from "node:path";
import { useAccountHome } from "./helpers/account-home.mjs";

const FAKE_OCCTKIT_SOURCE = `#!/usr/bin/env node
const { readFileSync, writeFileSync, appendFileSync, existsSync } = require("node:fs");
const { join } = require("node:path");

const [verb, scriptPath] = process.argv.slice(2);
const state = process.env.FAKE_OCCTKIT_STATE;
const source = readFileSync(scriptPath, "utf-8");
const wrote = source.match(/print\\("Wrote (.*)"\\)/);
appendFileSync(join(state, "runs.log"), (wrote ? "export" : "workspace") + "\\n");

const built = join(state, "built");
const delay = Number(existsSync(built) ? process.env.FAKE_WARM_MS : process.env.FAKE_COLD_MS);
setTimeout(() => {
  if (process.env.FAKE_FAIL) {
    process.stderr.write("error: the workspace did not build\\n");
    process.exit(1);
  }
  writeFileSync(built, "");
  if (wrote) writeFileSync(wrote[1], "ISO-10303-21;");
  process.stdout.write(wrote ? "Wrote " + wrote[1] + "\\n" : "ready\\n");
}, delay);
`;

let root;
let stateDir;
let originalPath;
let restoreAccountHome;
let exportScene;

const saved = {};
function setEnv(name, value) {
  if (!(name in saved)) saved[name] = process.env[name];
  if (value === undefined) delete process.env[name];
  else process.env[name] = value;
}

before(async () => {
  originalPath = process.env.PATH;
  root = mkdtempSync(join(tmpdir(), "occtmcp-export-cold-"));
  stateDir = join(root, "state");
  const sceneDir = join(root, "scene");
  const bin = join(root, "bin");
  for (const dir of [stateDir, sceneDir, bin]) mkdirSync(dir);
  restoreAccountHome = useAccountHome(root); // where the lock around `occtkit run` goes

  writeFileSync(join(bin, "occtkit"), FAKE_OCCTKIT_SOURCE);
  chmodSync(join(bin, "occtkit"), 0o755);
  writeFileSync(join(sceneDir, "cyl.brep"), "FAKE-BREP");
  writeFileSync(
    join(sceneDir, "manifest.json"),
    JSON.stringify({ version: 1, timestamp: "2026-12-10T00:00:00Z", bodies: [{ id: "cyl", file: "cyl.brep", format: "brep" }] }),
  );

  process.env.PATH = bin + delimiter + originalPath;
  setEnv("OCCTMCP_OUTPUT_DIR", sceneDir);
  setEnv("FAKE_OCCTKIT_STATE", stateDir);
  ({ exportScene } = await import("../../dist/scene-tools.js"));
});

after(() => {
  restoreAccountHome();
  process.env.PATH = originalPath;
  for (const [name, value] of Object.entries(saved)) {
    if (value === undefined) delete process.env[name];
    else process.env[name] = value;
  }
  rmSync(root, { recursive: true, force: true });
});

beforeEach(() => {
  writeFileSync(join(stateDir, "runs.log"), "");
  setEnv("FAKE_FAIL", undefined);
  setEnv("FAKE_COLD_MS", "1500");
  setEnv("FAKE_WARM_MS", "50");
});

const runs = () =>
  readFileSync(join(stateDir, "runs.log"), "utf-8").split("\n").filter(Boolean);
const out = (name) => join(root, name);

describe("the limits an export runs under when none are given (#338)", () => {
  it("lets the build outlast the export by far, and keeps the export short", async () => {
    const { WORKSPACE_BUILD_TIMEOUT_MS } = await import("../../dist/occtkit.js");
    const { EXPORT_RUN_TIMEOUT_MS } = await import("../../dist/scene-tools.js");
    // The first build took 222 s on a clean CI runner.
    assert.ok(WORKSPACE_BUILD_TIMEOUT_MS >= 600_000, `build limit ${WORKSPACE_BUILD_TIMEOUT_MS} ms`);
    assert.ok(EXPORT_RUN_TIMEOUT_MS <= 180_000, `export limit ${EXPORT_RUN_TIMEOUT_MS} ms`);
  });
});

describe("export_scene builds the script workspace under its own limit (#338)", () => {
  it("reports a build that outlasts its limit, naming the limit", async () => {
    setEnv("FAKE_COLD_MS", "4000");
    const r = await exportScene("step", out("a.step"), ["cyl"], { buildTimeoutMs: 1000, runTimeoutMs: 600 });
    const message = r.content[0].text;
    assert.match(message, /^Export failed\./);
    assert.match(message, /script workspace/i);
    assert.match(message, /within 1 s/);
    assert.deepEqual(runs(), ["workspace"], "the export itself must not run without a workspace");
    assert.equal(existsSync(out("a.step")), false);
  });

  it("reports a build that fails, with what it printed", async () => {
    setEnv("FAKE_FAIL", "1");
    const r = await exportScene("step", out("b.step"), ["cyl"], { buildTimeoutMs: 5000, runTimeoutMs: 600 });
    const message = r.content[0].text;
    assert.match(message, /^Export failed\./);
    assert.match(message, /the workspace did not build/);
    assert.deepEqual(runs(), ["workspace"]);
  });

  it("exports after a cold build longer than the export's own limit, building once for two first calls", async () => {
    const limits = { buildTimeoutMs: 5000, runTimeoutMs: 600 };
    const [first, second] = await Promise.all([
      exportScene("step", out("c1.step"), ["cyl"], limits),
      exportScene("step", out("c2.step"), ["cyl"], limits),
    ]);
    for (const r of [first, second]) assert.match(r.content[0].text, /^Exported 1 bodies/);
    assert.ok(existsSync(out("c1.step")) && existsSync(out("c2.step")));
    assert.deepEqual(runs().sort(), ["export", "export", "workspace"]);
  });

  it("does not build again for a later export", async () => {
    const r = await exportScene("step", out("d.step"), ["cyl"], { buildTimeoutMs: 5000, runTimeoutMs: 600 });
    assert.match(r.content[0].text, /^Exported 1 bodies/);
    assert.deepEqual(runs(), ["export"]);
  });

  it("still gives the export itself a short limit", async () => {
    setEnv("FAKE_WARM_MS", "1500");
    writeFileSync(join(stateDir, "built"), "");
    const r = await exportScene("step", out("e.step"), ["cyl"], { buildTimeoutMs: 5000, runTimeoutMs: 400 });
    assert.match(r.content[0].text, /^Export failed\./);
    assert.deepEqual(runs(), ["export"]);
  });
});
