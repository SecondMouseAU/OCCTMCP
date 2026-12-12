/**
 * Regression test for #339: execute_script gave the first script build on a machine, which compiles
 * OCCTSwift and takes minutes, the same limit as the script run itself. The build now happens first,
 * under its own limit (`ensureScriptWorkspace`, as export_scene does since #338).
 *
 * A fake "occtkit" at the front of PATH stands in for the real one, in both its forms, `run <script>`
 * and `run --serve`. Like the real workspace it is slow on the first script it is given, whichever
 * that is, and quick afterwards; the serve loop builds nothing until it is sent a request. A run that
 * is killed before it finishes leaves nothing built. The tests run in order, as one server's
 * lifetime: a successful build is remembered for the life of the process, and so is a found
 * `occtkit`, so the cases that need neither come first.
 *
 * `execFile` is wrapped, before dist/ is imported, to record the limit each `occtkit run` is given:
 * that is what shows the defaults at their point of use without waiting minutes for them.
 *
 * Run with:  node --test tests/unit/
 */

import { describe, it, before, after, beforeEach, mock } from "node:test";
import assert from "node:assert/strict";
import {
  mkdirSync,
  mkdtempSync,
  rmSync,
  writeFileSync,
  readFileSync,
  chmodSync,
} from "node:fs";
import childProcess from "node:child_process";
import { syncBuiltinESMExports } from "node:module";
import { tmpdir } from "node:os";
import { join, delimiter } from "node:path";
import { promisify } from "node:util";
import { setTimeout as sleep } from "node:timers/promises";
import { useAccountHome } from "./helpers/account-home.mjs";

const FAKE_OCCTKIT_SOURCE = `#!/usr/bin/env node
const { readFileSync, writeFileSync, appendFileSync, existsSync } = require("node:fs");
const { join } = require("node:path");
const { createInterface } = require("node:readline");

const state = process.env.FAKE_OCCTKIT_STATE;
const built = join(state, "built");

// One script run: the first to finish on this "machine" pays for the build.
async function run(scriptPath, mode) {
  const source = readFileSync(scriptPath, "utf-8");
  const what = source.includes("script workspace ready") ? "workspace" : "script";
  appendFileSync(join(state, "runs.log"), mode + " " + what + "\\n");
  const { coldMs, warmMs, workspaceFails } = JSON.parse(readFileSync(join(state, "config.json"), "utf-8"));
  await new Promise((done) => setTimeout(done, existsSync(built) ? warmMs : coldMs));
  if (what === "workspace" && workspaceFails) {
    return { error: "w.h:1:1: warning: missing a nullability type specifier\\nerror: the workspace did not build" };
  }
  writeFileSync(built, "");
  if (source.includes("BROKEN")) return { error: "main.swift:1:1: error: cannot find 'BROKEN' in scope" };
  return { output: "ran the script" };
}

const [, argument] = process.argv.slice(2);
if (argument === "--serve") {
  let queue = Promise.resolve(); // the real loop takes one request at a time
  createInterface({ input: process.stdin }).on("line", (line) => {
    queue = queue.then(async () => {
      const { output, error } = await run(JSON.parse(line).args[0], "serve");
      const envelope = error
        ? { ok: false, exit: 1, stdout: "", stderr: "", error: "Build failed:\\n" + error }
        : { ok: true, exit: 0, stdout: output, stderr: "" };
      process.stdout.write(JSON.stringify(envelope) + "\\n");
    });
  });
} else {
  run(argument, "one-shot").then(({ output, error }) => {
    if (error) {
      process.stderr.write("Error: Build failed:\\n" + error + "\\n");
      process.exitCode = 1;
    } else {
      process.stdout.write(output + "\\n");
    }
  });
}
`;

const runLimits = [];
const realExecFile = childProcess.execFile;
function recordingExecFile(...args) {
  return realExecFile(...args);
}
recordingExecFile[promisify.custom] = (file, args, options) => {
  if (args.includes("run")) runLimits.push(options.timeout);
  return realExecFile[promisify.custom](file, args, options);
};

let root;
let stateDir;
let sceneDir;
let originalPath;
let fakePath;
let restoreAccountHome;
let executeScript;
let sceneTools;
let serveModule;

const saved = {};
function setEnv(name, value) {
  if (!(name in saved)) saved[name] = process.env[name];
  if (value === undefined) delete process.env[name];
  else process.env[name] = value;
}

before(async () => {
  originalPath = process.env.PATH;
  root = mkdtempSync(join(tmpdir(), "occtmcp-script-cold-"));
  stateDir = join(root, "state");
  sceneDir = join(root, "scene");
  const bin = join(root, "bin");
  const home = join(root, "home"); // no sibling OCCTSwiftScripts for resolveOcctkit to fall back to
  for (const dir of [stateDir, sceneDir, bin, home]) mkdirSync(dir);
  restoreAccountHome = useAccountHome(home); // where the lock around `occtkit run` goes

  writeFileSync(join(bin, "occtkit"), FAKE_OCCTKIT_SOURCE);
  chmodSync(join(bin, "occtkit"), 0o755);

  fakePath = bin + delimiter + originalPath;
  process.env.PATH = fakePath;
  setEnv("HOME", home);
  childProcess.execFile = recordingExecFile;
  syncBuiltinESMExports();
  setEnv("OCCTMCP_OUTPUT_DIR", sceneDir);
  setEnv("OCCTMCP_OCCTKIT_WASM", undefined);
  setEnv("FAKE_OCCTKIT_STATE", stateDir);
  ({ executeScript } = await import("../../dist/tools.js"));
  sceneTools = await import("../../dist/scene-tools.js");
  serveModule = await import("../../dist/occtkit-serve.js");
});

after(() => {
  serveModule.getServeProcess().shutdown();
  restoreAccountHome();
  childProcess.execFile = realExecFile;
  syncBuiltinESMExports();
  process.env.PATH = originalPath;
  for (const [name, value] of Object.entries(saved)) {
    if (value === undefined) delete process.env[name];
    else process.env[name] = value;
  }
  rmSync(root, { recursive: true, force: true });
});

function configure(overrides = {}) {
  const config = { coldMs: 5000, warmMs: 50, workspaceFails: false, ...overrides };
  writeFileSync(join(stateDir, "config.json"), JSON.stringify(config));
}

function writeScene(description) {
  const manifest = { version: 1, timestamp: "2026-12-10T00:00:00Z", description, bodies: [] };
  writeFileSync(join(sceneDir, "manifest.json"), JSON.stringify(manifest));
}

beforeEach(() => {
  writeFileSync(join(stateDir, "runs.log"), "");
  runLimits.length = 0;
  process.env.PATH = fakePath;
  setEnv("OCCTMCP_OCCTKIT_NO_SERVE", undefined);
  setEnv("OCCTMCP_OCCTKIT_WASM", undefined);
  configure();
  writeScene("before");
  sceneTools.clearHistory();
});

const runs = () =>
  readFileSync(join(stateDir, "runs.log"), "utf-8").split("\n").filter(Boolean);
const text = (result) => result.content[0].text;
const LIMITS = { buildTimeoutMs: 30_000, runTimeoutMs: 3000 };

describe("execute_script builds the script workspace under its own limit (#339)", () => {
  it("throws when there is no occtkit, rather than reporting a failed workspace build", async () => {
    process.env.PATH = ["/usr/bin", "/bin"].join(delimiter);
    await assert.rejects(executeScript("// nowhere to run"), /^Error: occtkit not found/);
  });

  it("has no workspace to build on the WASI occtkit, which has no `run`", async () => {
    const notWasm = join(root, "occtkit.wasm");
    writeFileSync(notWasm, "not a module");
    setEnv("OCCTMCP_OCCTKIT_WASM", notWasm);
    setEnv("OCCTMCP_OCCTKIT_NO_SERVE", "1");
    const r = await executeScript("// wasm", undefined, LIMITS);
    assert.match(text(r), /^Script failed\./);
    assert.doesNotMatch(text(r), /script workspace/);
  });

  it("reports a build that outlasts its limit as the workspace's, without running the script", async () => {
    configure({ coldMs: 8000 });
    const r = await executeScript("// slow machine", undefined, { buildTimeoutMs: 3000, runTimeoutMs: 3000 });
    assert.match(text(r), /^Script failed\./);
    assert.match(text(r), /script workspace/);
    assert.match(text(r), /within 3 s/);
    assert.deepEqual(runs(), ["one-shot workspace"]);
  });

  it("reports a build that fails, with what it printed, under the build's own default limit", async () => {
    const { WORKSPACE_BUILD_TIMEOUT_MS } = await import("../../dist/occtkit.js");
    configure({ coldMs: 50, workspaceFails: true });
    const r = await executeScript("// broken machine");
    assert.match(text(r), /^Script failed\./);
    assert.match(text(r), /script workspace failed/);
    assert.match(text(r), /the workspace did not build/);
    assert.doesNotMatch(text(r), /nullability type specifier/, "build warnings are filtered out");
    assert.deepEqual(runs(), ["one-shot workspace"]);
    assert.deepEqual(runLimits, [WORKSPACE_BUILD_TIMEOUT_MS]);
  });

  it("runs first scripts after a build longer than the run limit, building once", async () => {
    rmSync(join(stateDir, "built"), { force: true }); // a clean machine, whatever ran before
    const calls = Promise.all([
      executeScript("// first", undefined, LIMITS),
      executeScript("BROKEN", undefined, LIMITS),
    ]);
    // Change the scene once something is running, which is while the five second build is going.
    for (let waited = 0; runs().length === 0 && waited < 20_000; waited += 20) await sleep(20);
    writeScene("changed during the build");
    const [good, broken] = await calls;

    assert.match(text(good), /^Script executed successfully\./);
    assert.match(text(good), /ran the script/);
    // The first script's own compile error stays its own: the workspace had already built.
    assert.match(text(broken), /^Script failed\./);
    assert.match(text(broken), /cannot find 'BROKEN'/);
    assert.doesNotMatch(text(broken), /script workspace/);
    assert.deepEqual(runs(), ["one-shot workspace", "serve script", "serve script"]);

    // compare_versions gets the scene as it was when the scripts ran, not as it was before the build.
    assert.deepEqual(
      sceneTools.__test.history.map((m) => m.description),
      ["changed during the build", "changed during the build"],
    );
  });

  it("does not build again for a later script, and reports its compile error in one-shot mode", async () => {
    setEnv("OCCTMCP_OCCTKIT_NO_SERVE", "1");
    const r = await executeScript("BROKEN", undefined, LIMITS);
    assert.match(text(r), /^Script failed\./);
    assert.match(text(r), /cannot find 'BROKEN'/);
    assert.doesNotMatch(text(r), /script workspace/);
    assert.deepEqual(runs(), ["one-shot script"]);
  });

  it("gives a script the short default limit, in serve mode and in one-shot mode", async () => {
    const { SCRIPT_RUN_TIMEOUT_MS } = await import("../../dist/tools.js");
    assert.ok(SCRIPT_RUN_TIMEOUT_MS <= 180_000, `run limit ${SCRIPT_RUN_TIMEOUT_MS} ms`);
    const send = mock.method(serveModule.getServeProcess(), "send");
    try {
      await executeScript("// served");
      assert.deepEqual(send.mock.calls.map((c) => c.arguments[1]), [SCRIPT_RUN_TIMEOUT_MS]);
    } finally {
      send.mock.restore();
    }
    setEnv("OCCTMCP_OCCTKIT_NO_SERVE", "1");
    await executeScript("// one-shot");
    assert.deepEqual(runLimits, [SCRIPT_RUN_TIMEOUT_MS]);
  });

  it("still gives the script itself the short limit, in serve mode and in the one-shot fallback", async () => {
    configure({ warmMs: 8000 });
    const r = await executeScript("// endless", undefined, LIMITS);
    assert.match(text(r), /^Script failed\./);
    assert.deepEqual(runs(), ["serve script", "one-shot script"]);
  });
});
