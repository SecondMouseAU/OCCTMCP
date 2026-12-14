/**
 * With no `occtkit` on PATH it is run through `swift run` in the sibling OCCTSwiftScripts checkout,
 * which builds it first. A limit ends the build with the call (#350), and a verb's limit is far shorter
 * than that build, so the build is made once, up front, under its own.
 *
 * A fake "swift" stands in for the real one: `build` takes longer than the verb's limit and `run` is
 * quick once it has finished. The tests run in order, as one server's lifetime.
 *
 * Run with:  node --test tests/unit/
 */

import { describe, it, before, after } from "node:test";
import assert from "node:assert/strict";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const VERB_LIMIT_MS = 2000;
const BUILD_MS = 3000;

const FAKE_SWIFT_SOURCE = `#!${process.execPath}
const { appendFileSync, existsSync, writeFileSync } = require("node:fs");
const { join } = require("node:path");

const state = process.env.FAKE_SWIFT_STATE;
const built = join(state, "built");
const [command] = process.argv.slice(2);
appendFileSync(join(state, "calls.log"), command + "\\n");
if (command === "build" && process.env.FAKE_BUILD_FAILS) {
  process.stderr.write("error: occtkit did not build\\n");
  process.exitCode = 1;
} else if (command === "build") {
  setTimeout(() => writeFileSync(built, ""), ${BUILD_MS});
} else {
  // \`swift run\` builds what is not built, inside whatever limit it was given.
  setTimeout(() => process.stdout.write("{}\\n"), existsSync(built) ? 10 : ${BUILD_MS});
}
`;

let root;
let stateDir;
let verbTools;
let limitedExec;
let realExecFile;

const saved = {};
function setEnv(name, value) {
  if (!(name in saved)) saved[name] = process.env[name];
  if (value === undefined) delete process.env[name];
  else process.env[name] = value;
}

before(async () => {
  root = mkdtempSync(join(tmpdir(), "occtmcp-sibling-"));
  stateDir = join(root, "state");
  const sceneDir = join(root, "scene");
  const bin = join(root, "bin");
  const sibling = join(root, "Projects", "OCCTSwiftScripts");
  for (const dir of [stateDir, sceneDir, bin, sibling]) mkdirSync(dir, { recursive: true });
  writeFileSync(join(sibling, "Package.swift"), "// stand-in\n");
  writeFileSync(join(bin, "swift"), FAKE_SWIFT_SOURCE);
  chmodSync(join(bin, "swift"), 0o755);
  writeFileSync(join(sceneDir, "b.brep"), "FAKE-BREP");
  writeFileSync(
    join(sceneDir, "manifest.json"),
    JSON.stringify({ version: 1, bodies: [{ id: "b", file: "b.brep" }] }),
  );

  // No `occtkit` on PATH, and the sibling checkout under $HOME, which dist/paths.js reads on import.
  setEnv("PATH", [bin, "/usr/bin", "/bin"].join(":"));
  setEnv("HOME", root);
  setEnv("OCCTMCP_OCCTKIT_WASM", undefined);
  setEnv("OCCTMCP_OUTPUT_DIR", sceneDir);
  setEnv("FAKE_SWIFT_STATE", stateDir);
  verbTools = await import("../../dist/verb-tools.js");
  ({ limitedExec } = await import("../../dist/limited-exec.js"));
  realExecFile = limitedExec.execFile;
  limitedExec.execFile = (file, args, options) =>
    realExecFile(file, args, args[0] === "run" ? { ...options, timeout: VERB_LIMIT_MS } : options);
});

after(() => {
  limitedExec.execFile = realExecFile;
  for (const [name, value] of Object.entries(saved)) {
    if (value === undefined) delete process.env[name];
    else process.env[name] = value;
  }
  rmSync(root, { recursive: true, force: true });
});

const calls = () => readFileSync(join(stateDir, "calls.log"), "utf-8").split("\n").filter(Boolean);

describe("the sibling checkout's occtkit is built under the build's limit (#350)", () => {
  it("says that the build failed, and builds again on the next call", async () => {
    setEnv("FAKE_BUILD_FAILS", "1");
    await assert.rejects(verbTools.computeMetrics("b"), /Building occtkit .* failed[\s\S]*did not build/);
    await assert.rejects(verbTools.computeMetrics("b"), /Building occtkit/);
    assert.deepEqual(calls(), ["build", "build"]);
    setEnv("FAKE_BUILD_FAILS", undefined);
  });

  it("answers two first calls after one build longer than their limit", async () => {
    writeFileSync(join(stateDir, "calls.log"), "");
    const [first, second] = await Promise.all([
      verbTools.computeMetrics("b"),
      verbTools.computeMetrics("b"),
    ]);
    assert.equal(first.content[0].text, "{}");
    assert.equal(second.content[0].text, "{}");
    assert.deepEqual(calls(), ["build", "run", "run"]);
  });
});
