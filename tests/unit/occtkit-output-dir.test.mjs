/**
 * Regression test for #344: with `OCCTMCP_OUTPUT_DIR` set, the server read the manifest from the
 * override while the script wrote to the default directory, because `ScriptContext` reads
 * `OCCTSWIFT_OUTPUT_DIR` and nothing handed the override down under that name.
 *
 * A fake "occtkit" at the front of PATH stands in for the real one, as `run <script>` and as
 * `run --serve`. It resolves the output directory as `ScriptContext` does (the variable, else a
 * default), writes a manifest there, and records what it was handed. Its default is a tempdir.
 *
 * The serve child's environment is fixed when it is spawned, so the cases that change the
 * environment between calls run in one-shot mode.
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
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, join } from "node:path";
import { useAccountHome } from "./helpers/account-home.mjs";

const FAKE_OCCTKIT_SOURCE = `#!/usr/bin/env node
const { appendFileSync, mkdirSync, readFileSync, writeFileSync } = require("node:fs");
const { join } = require("node:path");
const { createInterface } = require("node:readline");

const state = process.env.FAKE_OCCTKIT_STATE;

function run(scriptPath, mode) {
  const source = readFileSync(scriptPath, "utf-8");
  const what = source.includes("script workspace ready") ? "workspace"
    : source.includes('print("Wrote ') ? "export" : "script";
  const handed = process.env.OCCTSWIFT_OUTPUT_DIR ?? null;
  appendFileSync(join(state, "runs.log"), JSON.stringify({ mode, what, handed }) + "\\n");
  for (const [, path] of source.matchAll(/fromPath: "(.*)"/g)) appendFileSync(join(state, "loads.log"), path + "\\n");
  if (what === "script") {
    const dir = handed || join(state, "default-output");
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "manifest.json"),
      JSON.stringify({ version: 1, description: source.trim(), bodies: [] }));
  }
  return "ran";
}

const [, argument] = process.argv.slice(2);
if (argument === "--serve") {
  createInterface({ input: process.stdin }).on("line", (line) => {
    const stdout = run(JSON.parse(line).args[0], "serve");
    process.stdout.write(JSON.stringify({ ok: true, exit: 0, stdout, stderr: "" }) + "\\n");
  });
} else {
  process.stdout.write(run(argument, "one-shot") + "\\n");
}
`;

let root;
let stateDir;
let sceneDir;
let originalCwd;
let restoreAccountHome;
let executeScript;
let exportScene;
let serveModule;

const saved = {};
function setEnv(name, value) {
  if (!(name in saved)) saved[name] = process.env[name];
  if (value === undefined) delete process.env[name];
  else process.env[name] = value;
}

before(async () => {
  originalCwd = process.cwd();
  // The real path: macOS's tempdir is behind a symlink, and a resolved path is compared below.
  root = realpathSync(mkdtempSync(join(tmpdir(), "occtmcp-output-dir-")));
  stateDir = join(root, "state");
  sceneDir = join(root, "scene");
  const bin = join(root, "bin");
  const home = join(root, "home");
  for (const dir of [stateDir, sceneDir, bin, home]) mkdirSync(dir);
  restoreAccountHome = useAccountHome(home); // where the lock around `occtkit run` goes

  writeFileSync(join(bin, "occtkit"), FAKE_OCCTKIT_SOURCE);
  chmodSync(join(bin, "occtkit"), 0o755);

  setEnv("PATH", bin + delimiter + process.env.PATH);
  setEnv("HOME", home);
  setEnv("OCCTMCP_OCCTKIT_WASM", undefined);
  setEnv("OCCTMCP_OUTPUT_DIR", sceneDir);
  setEnv("FAKE_OCCTKIT_STATE", stateDir);
  ({ executeScript } = await import("../../dist/tools.js"));
  ({ exportScene } = await import("../../dist/scene-tools.js"));
  serveModule = await import("../../dist/occtkit-serve.js");
});

after(() => {
  serveModule.getServeProcess().shutdown();
  restoreAccountHome();
  process.chdir(originalCwd);
  for (const [name, value] of Object.entries(saved)) {
    if (value === undefined) delete process.env[name];
    else process.env[name] = value;
  }
  rmSync(root, { recursive: true, force: true });
});

beforeEach(() => {
  process.chdir(originalCwd);
  writeFileSync(join(stateDir, "runs.log"), "");
  writeFileSync(join(stateDir, "loads.log"), "");
  rmSync(join(sceneDir, "manifest.json"), { force: true });
  setEnv("OCCTMCP_OUTPUT_DIR", sceneDir);
  setEnv("OCCTSWIFT_OUTPUT_DIR", undefined);
  setEnv("OCCTMCP_OCCTKIT_NO_SERVE", undefined);
});

const runs = () =>
  readFileSync(join(stateDir, "runs.log"), "utf-8").split("\n").filter(Boolean).map(JSON.parse);
const text = (result) => result.content[0].text;

function assertWroteToScene(result, marker) {
  assert.match(text(result), /^Script executed successfully\./);
  assert.ok(existsSync(join(sceneDir, "manifest.json")), "no manifest in the directory the server reads");
  assert.match(text(result), new RegExp(`Manifest:[\\s\\S]*${marker}`));
}

describe("an occtkit run writes where OCCTMCP_OUTPUT_DIR points (#344)", () => {
  it("through the serve child, and the workspace build before it", async () => {
    const r = await executeScript("// served");
    assertWroteToScene(r, "served");
    assert.deepEqual(runs(), [
      { mode: "one-shot", what: "workspace", handed: sceneDir },
      { mode: "serve", what: "script", handed: sceneDir },
    ]);
  });

  it("through a one-shot run", async () => {
    setEnv("OCCTMCP_OCCTKIT_NO_SERVE", "1");
    const r = await executeScript("// one shot");
    assertWroteToScene(r, "one shot");
    assert.deepEqual(runs(), [{ mode: "one-shot", what: "script", handed: sceneDir }]);
  });

  it("through export_scene's run, where a failure marker would land", async () => {
    writeFileSync(join(sceneDir, "cyl.brep"), "FAKE-BREP");
    writeFileSync(
      join(sceneDir, "manifest.json"),
      JSON.stringify({ version: 1, bodies: [{ id: "cyl", file: "cyl.brep" }] }),
    );
    const r = await exportScene("step", join(root, "out.step"));
    assert.match(text(r), /^Exported 1 bodies/);
    assert.deepEqual(runs(), [{ mode: "one-shot", what: "export", handed: sceneDir }]);
  });

  it("over an OCCTSWIFT_OUTPUT_DIR the server was started with", async () => {
    setEnv("OCCTMCP_OCCTKIT_NO_SERVE", "1");
    setEnv("OCCTSWIFT_OUTPUT_DIR", join(root, "elsewhere"));
    const r = await executeScript("// both set");
    assertWroteToScene(r, "both set");
    assert.deepEqual(runs().map((run) => run.handed), [sceneDir]);
  });

  it("as an absolute path when the override is relative, whatever the child's working directory", async () => {
    setEnv("OCCTMCP_OCCTKIT_NO_SERVE", "1");
    process.chdir(root);
    setEnv("OCCTMCP_OUTPUT_DIR", "scene");
    const r = await executeScript("// relative");
    assertWroteToScene(r, "relative");
    assert.deepEqual(runs().map((run) => run.handed), [sceneDir]);
  });

  it("with export_scene's body paths absolute too, since its script runs there as well", async () => {
    process.chdir(root);
    setEnv("OCCTMCP_OUTPUT_DIR", "scene");
    writeFileSync(join(sceneDir, "cyl.brep"), "FAKE-BREP");
    writeFileSync(
      join(sceneDir, "manifest.json"),
      JSON.stringify({ version: 1, bodies: [{ id: "cyl", file: "cyl.brep" }] }),
    );
    const r = await exportScene("step", join(root, "relative.step"));
    assert.match(text(r), /^Exported 1 bodies/);
    assert.equal(readFileSync(join(stateDir, "loads.log"), "utf-8"), join(sceneDir, "cyl.brep") + "\n");
  });

  it("and leaves the child's environment as it was when there is no override", async () => {
    setEnv("OCCTMCP_OCCTKIT_NO_SERVE", "1");
    setEnv("OCCTMCP_OUTPUT_DIR", undefined);
    await executeScript("// nothing set");
    setEnv("OCCTSWIFT_OUTPUT_DIR", join(root, "their-own"));
    await executeScript("// only the child's variable set");
    setEnv("OCCTMCP_OUTPUT_DIR", "");
    await executeScript("// an empty override is no override");
    assert.deepEqual(
      runs().map((run) => run.handed),
      [null, join(root, "their-own"), join(root, "their-own")],
    );
  });
});
