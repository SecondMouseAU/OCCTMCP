/**
 * Regression test for #343: `occtkit run` writes the caller's script into one workspace, builds it
 * and runs it, locking none of that, so two overlapping runs could run each other's script.
 *
 * A fake "occtkit" at the front of PATH stands in for the real one, as `run <script>` and as
 * `run --serve`. It has the real one's flaw: each run copies its script to the one `main.swift`
 * every run shares, and later runs whatever that file then holds. Between the two it waits for an
 * overlapping run to write over it, so that an overlap shows on every attempt: with no lock the wait
 * ends as soon as the other run writes; with one, no other run can, and the wait runs out.
 *
 * The tests run in order, as one server's lifetime: the workspace build is remembered for the life
 * of the process. `helpers/run-script.mjs` is a second server, in a process of its own.
 *
 * Run with:  node --test tests/unit/
 */

import { describe, it, before, after, beforeEach } from "node:test";
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, join } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";
import { fileURLToPath } from "node:url";
import { useAccountHome } from "./helpers/account-home.mjs";

const FAKE_OCCTKIT_SOURCE = `#!/usr/bin/env node
const { appendFileSync, mkdirSync, readFileSync, writeFileSync } = require("node:fs");
const { join } = require("node:path");
const { createInterface } = require("node:readline");

const state = process.env.FAKE_OCCTKIT_STATE;
const main = join(state, "main.swift"); // the one file every run shares
const writes = join(state, "writes.log");
const lines = () => readFileSync(writes, "utf-8").split("\\n").filter(Boolean);
const sleep = (ms) => new Promise((done) => setTimeout(done, ms));
const nameOf = (source) =>
  source.match(/\\/\\/ script: (\\w+)/)?.[1] ?? (source.includes('print("Wrote ') ? "export" : "workspace");

async function run(scriptPath) {
  const source = readFileSync(scriptPath, "utf-8");
  const wanted = nameOf(source);
  writeFileSync(main, source);
  appendFileSync(writes, wanted + "\\n");
  const mine = lines().length;
  for (let waited = 0; waited < 2000 && lines().length === mine; waited += 20) await sleep(20);
  if (wanted === "HANG") {
    writeFileSync(join(state, "hung.pid"), String(process.pid));
    await new Promise(() => setInterval(() => {}, 1000));
  }

  const built = readFileSync(main, "utf-8");
  const ran = nameOf(built);
  appendFileSync(join(state, "ran.log"), JSON.stringify({ wanted, ran }) + "\\n");
  const exported = built.match(/print\\("Wrote (.*)"\\)/);
  if (exported) writeFileSync(exported[1], "ISO-10303-21;");
  else if (ran !== "workspace") {
    mkdirSync(process.env.OCCTSWIFT_OUTPUT_DIR, { recursive: true });
    writeFileSync(join(process.env.OCCTSWIFT_OUTPUT_DIR, "manifest.json"),
      JSON.stringify({ version: 1, description: "scene of " + ran, bodies: [{ id: "b", file: "b.brep" }] }));
  }
  return "ran " + ran;
}

const [, argument] = process.argv.slice(2);
if (argument === "--serve") {
  let queue = Promise.resolve(); // the real loop takes one request at a time
  createInterface({ input: process.stdin }).on("line", (line) => {
    queue = queue.then(async () => {
      const stdout = await run(JSON.parse(line).args[0]);
      process.stdout.write(JSON.stringify({ ok: true, exit: 0, stdout, stderr: "" }) + "\\n");
    });
  });
} else {
  run(argument).then((out) => process.stdout.write(out + "\\n"));
}
`;

const SERVER = fileURLToPath(new URL("./helpers/run-script.mjs", import.meta.url));

let root;
let stateDir;
let sceneDir;
let accountHome;
let restoreAccountHome;
let executeScript;
let exportScene;
let serveModule;
let sceneTools;
const servers = [];

const saved = {};
function setEnv(name, value) {
  if (!(name in saved)) saved[name] = process.env[name];
  if (value === undefined) delete process.env[name];
  else process.env[name] = value;
}

before(async () => {
  root = mkdtempSync(join(tmpdir(), "occtmcp-run-lock-"));
  stateDir = join(root, "state");
  sceneDir = join(root, "scene");
  accountHome = join(root, "account");
  const bin = join(root, "bin");
  const home = join(root, "home"); // $HOME, which is not where the lock goes
  for (const dir of [stateDir, sceneDir, accountHome, bin, home]) mkdirSync(dir);

  writeFileSync(join(bin, "occtkit"), FAKE_OCCTKIT_SOURCE);
  chmodSync(join(bin, "occtkit"), 0o755);

  setEnv("PATH", bin + delimiter + process.env.PATH);
  setEnv("HOME", home);
  setEnv("OCCTMCP_OCCTKIT_WASM", undefined);
  setEnv("OCCTMCP_OUTPUT_DIR", sceneDir);
  setEnv("FAKE_OCCTKIT_STATE", stateDir);
  setEnv("FAKE_ACCOUNT_HOME", accountHome);
  restoreAccountHome = useAccountHome(accountHome);
  ({ executeScript } = await import("../../dist/tools.js"));
  sceneTools = await import("../../dist/scene-tools.js");
  ({ exportScene } = sceneTools);
  serveModule = await import("../../dist/occtkit-serve.js");
});

after(() => {
  serveModule.getServeProcess().shutdown();
  for (const server of servers) server.child.kill("SIGKILL");
  killHung();
  restoreAccountHome();
  for (const [name, value] of Object.entries(saved)) {
    if (value === undefined) delete process.env[name];
    else process.env[name] = value;
  }
  rmSync(root, { recursive: true, force: true });
});

beforeEach(() => {
  writeFileSync(join(stateDir, "writes.log"), "");
  writeFileSync(join(stateDir, "ran.log"), "");
  setEnv("OCCTMCP_OCCTKIT_NO_SERVE", undefined);
});

const log = (name) =>
  readFileSync(join(stateDir, name), "utf-8").split("\n").filter(Boolean);
const ran = () => log("ran.log").map(JSON.parse);
const text = (result) => result.content[0].text;

/** Every run that finished ran the script it was given, and these are the runs that finished. */
function assertEachRanItsOwn(names) {
  const finished = ran();
  assert.deepEqual(finished.filter((r) => r.wanted !== r.ran), [], "a run ran another's script");
  assert.deepEqual(finished.map((r) => r.wanted).sort(), [...names].sort());
}

function assertGotOwn(output, name) {
  assert.match(output, /^Script executed successfully\./);
  assert.match(output, new RegExp(`ran ${name}`));
  assert.match(output, new RegExp(`scene of ${name}`));
}

function startServer(name, env = {}) {
  const child = spawn(process.execPath, [SERVER, name], {
    env: { ...process.env, ...env },
    stdio: ["ignore", "pipe", "inherit"],
  });
  let output = "";
  child.stdout.on("data", (chunk) => (output += chunk));
  const done = new Promise((resolve) => child.on("close", () => resolve(output)));
  const server = { child, done };
  servers.push(server);
  return server;
}

/** Whether `pid` is a process that is running: one that has exited and waits to be reaped is not. */
function isRunning(pid) {
  const state = spawnSync("ps", ["-o", "stat=", "-p", String(pid)], { encoding: "utf-8" }).stdout.trim();
  return state !== "" && !state.startsWith("Z");
}

function killHung() {
  const pidFile = join(stateDir, "hung.pid");
  if (!existsSync(pidFile)) return;
  try {
    process.kill(Number(readFileSync(pidFile, "utf-8")), "SIGKILL");
  } catch {
    // already gone
  }
}

async function until(condition, what) {
  for (let waited = 0; waited < 30_000; waited += 20) {
    if (condition()) return;
    await sleep(20);
  }
  assert.fail(`never saw ${what}`);
}

describe("overlapping occtkit runs each run their own script (#343)", () => {
  it("execute_script in serve mode and export_scene, in one server", async () => {
    writeFileSync(join(sceneDir, "b.brep"), "FAKE-BREP");
    writeFileSync(
      join(sceneDir, "manifest.json"),
      JSON.stringify({ version: 1, bodies: [{ id: "b", file: "b.brep" }] }),
    );
    await executeScript("// script: warmup"); // builds this server's workspace
    writeFileSync(join(stateDir, "ran.log"), "");

    const out = join(root, "out.step");
    const [script, exported] = await Promise.all([
      executeScript("// script: A"),
      exportScene("step", out),
    ]);

    assertGotOwn(text(script), "A");
    assert.match(text(exported), /^Exported 1 bodies/);
    assert.match(text(exported), /ran export/);
    assert.ok(existsSync(out));
    assertEachRanItsOwn(["A", "export"]);
  });

  it("export_scene exports the scene as it is when its turn comes, not as it was when it was called", async () => {
    for (const file of ["a.brep", "b.brep", "c.brep"]) writeFileSync(join(sceneDir, file), "FAKE-BREP");
    const bodies = ["a", "b", "c"].map((id) => ({ id, file: `${id}.brep` }));
    writeFileSync(join(sceneDir, "manifest.json"), JSON.stringify({ version: 1, bodies }));

    // The script replaces three bodies with one, while export_scene waits for it.
    const script = executeScript("// script: A");
    await until(() => log("writes.log").includes("A"), "the script run");
    const exported = await exportScene("step", join(root, "late.step"));

    assertGotOwn(text(await script), "A");
    assert.match(text(exported), /^Exported 1 bodies/);
    assertEachRanItsOwn(["A", "export"]);
  });

  it("two one-shot execute_script calls in one server", async () => {
    setEnv("OCCTMCP_OCCTKIT_NO_SERVE", "1");
    writeFileSync(
      join(sceneDir, "manifest.json"),
      JSON.stringify({ version: 1, description: "before both", bodies: [] }),
    );
    sceneTools.clearHistory();
    const [a, b] = await Promise.all([executeScript("// script: A"), executeScript("// script: B")]);
    assertGotOwn(text(a), "A");
    assertGotOwn(text(b), "B");
    assertEachRanItsOwn(["A", "B"]);
    // compare_versions gets the scene each run replaced: the second one's is the first one's.
    const [first] = ran().map((r) => r.wanted);
    assert.deepEqual(
      sceneTools.__test.history.map((m) => m.description),
      ["before both", `scene of ${first}`],
    );
  });

  it("two servers", async () => {
    const [a, b] = await Promise.all([startServer("A").done, startServer("B").done]);
    assertGotOwn(a, "A");
    assertGotOwn(b, "B");
    assertEachRanItsOwn(["workspace", "workspace", "A", "B"]);
  });

  it("a second server building its workspace while the first runs a script", async () => {
    const first = startServer("A");
    await until(() => log("writes.log").includes("A"), "the first server's script run");
    const second = startServer("B");
    assertGotOwn(await first.done, "A");
    assertGotOwn(await second.done, "B");
    assertEachRanItsOwn(["workspace", "workspace", "A", "B"]);
  });

  it("gives up on a run that holds the workspace too long, and gets it once that server is killed", async () => {
    const holder = startServer("HANG");
    try {
      await until(() => existsSync(join(stateDir, "hung.pid")), "the hung run");

      const gaveUp = /^Script failed\.\n\nAnother occtkit run held the script workspace for over 1 s/;
      // In a server that has built its workspace, the wait is for the run.
      const refused = await executeScript("// script: B", undefined, { lockWaitMs: 1000 });
      assert.match(text(refused), gaveUp);
      // In a fresh one it is for the build, and the build is not what failed.
      assert.match(await startServer("D", { LOCK_WAIT_MS: "1000" }).done, gaveUp);
      // Only the holder's own build and script: neither B nor D ran while it held the workspace.
      assert.deepEqual(log("writes.log"), ["workspace", "HANG"]);

      // SIGKILL: nothing in the server gets to run. The run's guard ends its occtkit (#350).
      const hung = Number(readFileSync(join(stateDir, "hung.pid"), "utf-8"));
      holder.child.kill("SIGKILL");
      await holder.done;
      const r = await executeScript("// script: C", undefined, { lockWaitMs: 15_000 });
      assertGotOwn(text(r), "C");
      assert.equal(isRunning(hung), false, "the killed server's occtkit is still running");
    } finally {
      holder.child.kill("SIGKILL");
      killHung();
    }
  });
});

describe("the lock itself (#343)", () => {
  const WAIT_MS = 5000; // a lock that is never let go fails these rather than hanging them
  let lock;
  before(async () => {
    lock = await import("../../dist/script-lock.js");
  });

  it("is beside occtkit's workspace, which $HOME does not move", () => {
    assert.equal(
      lock.scriptLockPath(),
      join(accountHome, ".occtswift-scripts", "runner-cache", "occtmcp-run.lock"),
    );
  });

  it("is released when the work under it throws", async () => {
    await assert.rejects(lock.withScriptLock(async () => Promise.reject(new Error("boom")), WAIT_MS), /boom/);
    // One try, no waiting: a handle left open could be garbage collected, and so let go, during a wait.
    assert.equal(await lock.withScriptLock(async () => "next", 0), "next");
  });

  it("serves one server's calls in the order they were made", async () => {
    const order = [];
    const first = lock.withScriptLock(async () => {
      await sleep(320);
      order.push(1);
    }, WAIT_MS);
    const second = lock.withScriptLock(async () => order.push(2), WAIT_MS);
    await sleep(50);
    const third = lock.withScriptLock(async () => order.push(3), WAIT_MS);
    await Promise.all([first, second, third]);
    assert.deepEqual(order, [1, 2, 3]);
  });

  it("is not taken for the WASI occtkit, which has no `run`", async () => {
    rmSync(lock.scriptLockPath(), { force: true });
    setEnv("OCCTMCP_OCCTKIT_WASM", join(root, "occtkit.wasm"));
    try {
      assert.equal(await lock.withScriptLock(async () => "ran", WAIT_MS), "ran");
      assert.equal(existsSync(lock.scriptLockPath()), false);
    } finally {
      setEnv("OCCTMCP_OCCTKIT_WASM", undefined);
    }
  });
});
