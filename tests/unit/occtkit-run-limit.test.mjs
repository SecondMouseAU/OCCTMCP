/**
 * Regression test for #350: a run past its limit, or whose server was killed, signalled `occtkit`
 * alone, so the `swift build` or script it had started carried on and could write the scene later.
 *
 * A fake "occtkit" at the front of PATH stands in for the real one. When told to hang it starts what
 * the real one starts: a "build" in a process group of its own (as `Foundation.Process` gives it), which
 * starts a "frontend" in another (as SwiftPM does), which writes the scene after `DELAY_MS`. A signal
 * to `occtkit`, or to its process group, reaches neither.
 *
 * The tests signal only processes they started: the servers in `helpers/limit-server.mjs` and one
 * sibling. Every stand-in process ends on its own.
 *
 * Run with:  node --test tests/unit/
 */

import { describe, it, before, after, beforeEach } from "node:test";
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import {
  appendFileSync,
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

/** The limit the runs under test are given, and when after its start a frontend writes the scene. */
const LIMIT_MS = 3000;
const DELAY_MS = 6000;

const COMPILER_SOURCE = `
const { spawn } = require("node:child_process");
const { appendFileSync, readFileSync, writeFileSync } = require("node:fs");
const { join } = require("node:path");

const state = process.env.FAKE_OCCTKIT_STATE;
const [role, kind] = process.argv.slice(2);
appendFileSync(join(state, "pids.log"), JSON.stringify({ role, kind, pid: process.pid }) + "\\n");

const { busy } = JSON.parse(readFileSync(join(state, "config.json"), "utf-8"));
if (role === "build") {
  spawn(process.execPath, [__filename, "frontend", kind], { detached: true, stdio: "inherit" });
  // A build that is still starting compilers when its limit comes, and goes on well past it: "sleep",
  // found by its argument.
  const end = Date.now() + ${3 * LIMIT_MS};
  const more = busy && setInterval(() => {
    spawn("sleep", [busy], { detached: true, stdio: "ignore" });
    if (Date.now() > end) clearInterval(more);
  }, 20);
} else if (role === "daemon") {
  setTimeout(() => {}, ${DELAY_MS});
} else {
  setTimeout(() => {
    writeFileSync(process.env.FAKE_SCENE,
      JSON.stringify({ version: 1, description: "written late by " + kind, bodies: [] }));
  }, ${DELAY_MS});
}
`;

const FAKE_OCCTKIT_SOURCE = `#!/usr/bin/env node
const { spawn, spawnSync } = require("node:child_process");
const { appendFileSync, existsSync, readFileSync, writeFileSync } = require("node:fs");
const { join } = require("node:path");
const { createInterface } = require("node:readline");

const state = process.env.FAKE_OCCTKIT_STATE;
const compiler = join(state, "compiler.cjs");
const log = (name, entry) => appendFileSync(join(state, name), JSON.stringify(entry) + "\\n");
const logged = (name) => existsSync(join(state, name))
  ? readFileSync(join(state, name), "utf-8").split("\\n").filter(Boolean).map(JSON.parse) : [];
const running = (pid) => {
  const stat = spawnSync("ps", ["-o", "stat=", "-p", String(pid)], { encoding: "utf-8" }).stdout.trim();
  return stat !== "" && !stat.startsWith("Z");
};

async function work(kind, mode) {
  const stillRunning = logged("pids.log").filter((p) => p.pid !== process.pid && running(p.pid));
  log("runs.log", { kind, mode, stillRunning: stillRunning.map((p) => p.role) });
  log("pids.log", { role: "occtkit", kind, pid: process.pid });
  const { hang, linger } = JSON.parse(readFileSync(join(state, "config.json"), "utf-8"));
  if (!hang.includes(kind)) return;
  // Waiting on something besides its build, so that it does not end when the build does.
  if (linger) setInterval(() => {}, 1000);
  // A served run's output is captured by occtkit, so what it starts does not hold the server's pipes.
  const stdio = mode === "serve" ? "ignore" : "inherit";
  await new Promise((done) =>
    spawn(process.execPath, [compiler, "build", kind], { detached: true, stdio }).on("exit", done));
}

const kindOf = (source) => source.includes("script workspace ready") ? "workspace"
  : source.includes('print("Wrote ') ? "export" : "script";

const [verb, argument] = process.argv.slice(2);
if (verb === "run" && argument === "--serve") {
  createInterface({ input: process.stdin }).on("line", async (line) => {
    const source = readFileSync(JSON.parse(line).args[0], "utf-8");
    if (source.includes("// garbage")) {
      // An answer the server cannot read, sent while the run is still going.
      const started = setInterval(() => {
        if (!logged("pids.log").some((p) => p.role === "frontend")) return;
        clearInterval(started);
        process.stdout.write("not an envelope\\n");
      }, 20);
    }
    await work(kindOf(source), "serve");
    process.stdout.write(JSON.stringify({ ok: true, exit: 0, stdout: "served", stderr: "" }) + "\\n");
  });
} else if (verb === "run") {
  const source = readFileSync(argument, "utf-8");
  if (source.includes("// holder")) {
    // In occtkit's own group, holding its output open after it has exited.
    const holder = spawn("sleep", ["20"], { stdio: "inherit" });
    log("pids.log", { role: "holder", kind: "script", pid: holder.pid });
    holder.unref();
  }
  if (source.includes("// daemon")) {
    spawn(process.execPath, [compiler, "daemon", "script"], { detached: true, stdio: "ignore" }).unref();
  }
  if (/\\/\\/ (garbage|holder)/.test(source)) process.stdout.write("ran\\n");
  else work(kindOf(source), "one-shot").then(() => process.stdout.write("ran\\n"));
} else {
  work(verb, "verb").then(() => process.stdout.write("{}\\n"));
}
`;

const SERVER = fileURLToPath(new URL("./helpers/limit-server.mjs", import.meta.url));

let root;
let stateDir;
let sceneDir;
let accountHome;
let restoreAccountHome;
let tools;
let sceneTools;
let apiTools;
let graphTools;
let verbTools;
let serveModule;
let lock;
let limitedExecModule;
let processTree;
let realExecFile;
/** The limit every verb is given while this is set, in place of its own of a minute or more. */
let verbLimitMs;
const servers = [];

const saved = {};
function setEnv(name, value) {
  if (!(name in saved)) saved[name] = process.env[name];
  if (value === undefined) delete process.env[name];
  else process.env[name] = value;
}

before(async () => {
  root = mkdtempSync(join(tmpdir(), "occtmcp-run-limit-"));
  stateDir = join(root, "state");
  sceneDir = join(root, "scene");
  accountHome = join(root, "account");
  const bin = join(root, "bin");
  const home = join(root, "home");
  for (const dir of [stateDir, sceneDir, accountHome, bin, home]) mkdirSync(dir);

  writeFileSync(join(bin, "occtkit"), FAKE_OCCTKIT_SOURCE);
  chmodSync(join(bin, "occtkit"), 0o755);
  writeFileSync(join(stateDir, "compiler.cjs"), COMPILER_SOURCE);
  writeFileSync(join(sceneDir, "b.brep"), "FAKE-BREP");

  setEnv("PATH", bin + delimiter + process.env.PATH);
  setEnv("HOME", home);
  setEnv("OCCTMCP_OCCTKIT_WASM", undefined);
  setEnv("OCCTMCP_OCCTKIT_NO_SERVE", undefined);
  setEnv("OCCTMCP_OUTPUT_DIR", sceneDir);
  setEnv("FAKE_OCCTKIT_STATE", stateDir);
  setEnv("FAKE_SCENE", join(sceneDir, "manifest.json"));
  setEnv("FAKE_ACCOUNT_HOME", accountHome);
  restoreAccountHome = useAccountHome(accountHome);

  tools = await import("../../dist/tools.js");
  sceneTools = await import("../../dist/scene-tools.js");
  apiTools = await import("../../dist/api-tools.js");
  graphTools = await import("../../dist/graph-tools.js");
  verbTools = await import("../../dist/verb-tools.js");
  serveModule = await import("../../dist/occtkit-serve.js");
  lock = await import("../../dist/script-lock.js");
  processTree = await import("../../dist/process-tree.js");
  limitedExecModule = await import("../../dist/limited-exec.js");

  const { limitedExec } = limitedExecModule;
  realExecFile = limitedExec.execFile;
  limitedExec.execFile = (file, args, options) =>
    realExecFile(file, args, verbLimitMs && !options.run ? { ...options, timeout: verbLimitMs } : options);
});

after(() => {
  serveModule.getServeProcess().shutdown();
  limitedExecModule.limitedExec.execFile = realExecFile;
  for (const server of servers) server.kill("SIGKILL");
  restoreAccountHome();
  for (const [name, value] of Object.entries(saved)) {
    if (value === undefined) delete process.env[name];
    else process.env[name] = value;
  }
  rmSync(root, { recursive: true, force: true });
});

const scenePath = () => join(sceneDir, "manifest.json");

beforeEach(() => {
  writeFileSync(join(stateDir, "pids.log"), "");
  writeFileSync(join(stateDir, "runs.log"), "");
  writeFileSync(
    scenePath(),
    JSON.stringify({ version: 1, description: "before", bodies: [{ id: "b", file: "b.brep" }] }),
  );
  hang();
  verbLimitMs = undefined;
  setEnv("OCCTMCP_OCCTKIT_NO_SERVE", undefined);
});

/** The kinds of run that start a tree and wait for it. */
function hang(...kinds) {
  configure({ hang: kinds });
}

function configure(config) {
  writeFileSync(join(stateDir, "config.json"), JSON.stringify(config));
}

const logged = (name) =>
  readFileSync(join(stateDir, name), "utf-8").split("\n").filter(Boolean).map(JSON.parse);
const scene = () => JSON.parse(readFileSync(scenePath(), "utf-8")).description;
const text = (result) => result.content[0].text;

/** Whether `pid` is a process that is running: one that has exited and waits to be reaped is not. */
function isRunning(pid) {
  const state = spawnSync("ps", ["-o", "stat=", "-p", String(pid)], { encoding: "utf-8" }).stdout.trim();
  return state !== "" && !state.startsWith("Z");
}

/** Every process the stand-in started has ended, and none of them got to write the scene. */
function assertNothingLeft() {
  const started = logged("pids.log");
  assert.ok(started.some((p) => p.role === "frontend"), "the stand-in's tree never started");
  const left = started.filter((p) => isRunning(p.pid)).map((p) => `${p.role} (${p.kind})`);
  assert.deepEqual(left, [], "left running");
  assert.equal(scene(), "before");
}

async function until(condition, what) {
  for (let waited = 0; waited < 30_000; waited += 20) {
    if (condition()) return;
    await sleep(20);
  }
  assert.fail(`never saw ${what}`);
}

describe("a run past its limit leaves nothing running (#350)", () => {
  // First, because a workspace that has built is remembered for the life of the process.
  it("the workspace build", async () => {
    hang("workspace");
    const r = await tools.executeScript("// script", undefined, { buildTimeoutMs: LIMIT_MS });
    assert.match(text(r), /did not finish within 3 s/);
    assertNothingLeft();
  });

  it("execute_script, one-shot, and the scene is never written", async () => {
    setEnv("OCCTMCP_OCCTKIT_NO_SERVE", "1");
    hang("script");
    const r = await tools.executeScript("// script", undefined, { runTimeoutMs: LIMIT_MS });
    assert.match(text(r), /^Script failed\./);
    assertNothingLeft();
    await sleep(DELAY_MS - LIMIT_MS + 1000); // past when the frontend would have written
    assert.equal(scene(), "before");
  });

  it("execute_script in serve mode, whose tree is gone before the one-shot fallback starts", async () => {
    hang("script");
    const r = await tools.executeScript("// script", undefined, { runTimeoutMs: LIMIT_MS });
    assert.match(text(r), /^Script failed\./);
    assert.deepEqual(
      logged("runs.log").filter((run) => run.kind === "script").map((run) => [run.mode, run.stillRunning]),
      [["serve", []], ["one-shot", []]],
    );
    assertNothingLeft();
  });

  it("an answer from occtkit --serve that cannot be read ends the run before the fallback", async () => {
    hang("script");
    const r = await tools.executeScript("// garbage", undefined, { runTimeoutMs: 30_000 });
    assert.match(text(r), /^Script executed successfully\./);
    assertNothingLeft();
  });

  it("export_scene", async () => {
    hang("export");
    const out = join(root, "out.step");
    const r = await sceneTools.exportScene("step", out, ["b"], { runTimeoutMs: LIMIT_MS });
    assert.match(text(r), /^Export failed\./);
    assertNothingLeft();
    assert.equal(existsSync(out), false);
  });

  const VERBS = [
    ["validate_geometry", "graph-validate", () => apiTools.validateGeometry("b")],
    ["compute_metrics", "metrics", () => verbTools.computeMetrics("b")],
    ["graph_validate", "graph-validate", () => graphTools.graphValidate(join(sceneDir, "b.brep"))],
  ];
  for (const [tool, verb, call] of VERBS) {
    it(`${tool}, a verb`, async () => {
      hang(verb);
      verbLimitMs = LIMIT_MS;
      assert.match(text(await call()), /failed|error/i);
      assertNothingLeft();
    });
  }

  it("a build still starting compilers, none of which slips away", async () => {
    const seconds = `20.${process.pid}`; // how this run's compilers are told from any other sleep
    configure({ hang: ["metrics"], busy: seconds });
    verbLimitMs = LIMIT_MS;
    const called = Date.now();
    await verbTools.computeMetrics("b");
    // Stopped first, the build starts nothing more. Left running while its processes are listed, each
    // listing finds new ones until it stops by itself.
    assert.ok(Date.now() - called < LIMIT_MS + 4000, "answered only once the build had stopped by itself");
    const compilers = spawnSync("ps", ["-A", "-o", "stat=,command="], { encoding: "utf-8" })
      .stdout.split("\n")
      .filter((line) => line.endsWith(`sleep ${seconds}`) && !line.trim().startsWith("Z"));
    assert.deepEqual(compilers, []);
    assertNothingLeft();
  });

  it("a run that succeeded but left its output held is a success, and what held it is ended", async () => {
    setEnv("OCCTMCP_OCCTKIT_NO_SERVE", "1");
    const r = await tools.executeScript("// holder", undefined, { runTimeoutMs: LIMIT_MS });
    assert.match(text(r), /^Script executed successfully\./);
    const holder = logged("pids.log").find((p) => p.role === "holder");
    assert.equal(isRunning(holder.pid), false);
  });

  // Linux reads /proc, so there is no `ps` to fail there.
  it("where ps will not start, as in a sandbox", { skip: process.platform === "linux" }, async () => {
    const { ps } = processTree.listers;
    processTree.listers.ps = "/usr/bin/false";
    try {
      hang("metrics");
      verbLimitMs = LIMIT_MS;
      await verbTools.computeMetrics("b");
      assertNothingLeft();
    } finally {
      processTree.listers.ps = ps;
    }
  });

  it("leaves the server's other processes alone", async () => {
    // Started here, so in this process's group, as a verb is.
    const sibling = spawn(process.execPath, ["-e", "setTimeout(() => {}, 30000)"], { stdio: "ignore" });
    try {
      hang("metrics");
      verbLimitMs = LIMIT_MS;
      await verbTools.computeMetrics("b");
      assertNothingLeft();
      assert.equal(isRunning(sibling.pid), true, "the sibling was killed");
    } finally {
      sibling.kill("SIGKILL");
    }
  });

  it("lets go of the lock when a run finishes, whatever the run left running", async () => {
    setEnv("OCCTMCP_OCCTKIT_NO_SERVE", "1");
    const r = await tools.executeScript("// daemon");
    assert.match(text(r), /^Script executed successfully\./);
    await until(() => logged("pids.log").some((p) => p.role === "daemon"), "the daemon");
    const daemon = logged("pids.log").find((p) => p.role === "daemon");
    assert.equal(await lock.withScriptLock(async () => "free", 0), "free");
    assert.equal(isRunning(daemon.pid), true, "the daemon had already ended, so this showed nothing");
  });
});

describe("a killed server leaves nothing running, and holds the lock until then (#350)", () => {
  // SIGKILL is one process: nothing in it gets to run. The other is what a terminal's Ctrl-C does,
  // or a client that signals the server's process group.
  const CASES = [
    ["build", "workspace", "SIGKILL"],
    ["one-shot", "script", "SIGKILL"],
    ["serve", "script", "SIGKILL"],
    ["export", "export", "SIGKILL"],
    ["one-shot", "script", "SIGINT to its group"],
    ["serve", "script", "SIGINT to its group"],
  ];
  for (const [what, kind, how] of CASES) {
    it(`${what} run, server ended by ${how}`, async () => {
      hang(kind);
      const group = how !== "SIGKILL";
      const server = spawn(process.execPath, [SERVER, what], { stdio: "ignore", detached: group });
      servers.push(server);
      const exited = new Promise((resolve) => server.once("exit", resolve));
      await until(() => logged("pids.log").some((p) => p.role === "frontend"), "the run's tree");

      if (group) process.kill(-server.pid, "SIGINT");
      else server.kill("SIGKILL");
      await exited;
      // The lock is free only once the run's processes are gone.
      await lock.withScriptLock(async () => assertNothingLeft(), 30_000);
    });
  }
});

describe("processes the server cannot end are left to the guard, with the lock (#350)", () => {
  const realKill = process.kill;
  let waitMs;
  before(() => {
    waitMs = processTree.killWait.ms;
    processTree.killWait.ms = 500;
  });
  after(() => {
    processTree.killWait.ms = waitMs;
  });

  /**
   * Makes `call` with this process's signals to one process refused, as for a process of another
   * user. By default the frontend: its parents are killed, so the guard can reach it only if it is
   * told of it.
   */
  async function refused(call, role = "frontend") {
    process.kill = (pid, signal) => {
      if (signal !== 0 && logged("pids.log").some((p) => p.pid === pid && p.role === role)) {
        throw Object.assign(new Error("kill EPERM"), { code: "EPERM" });
      }
      return realKill.call(process, pid, signal);
    };
    try {
      return await call();
    } finally {
      process.kill = realKill;
    }
  }

  for (const mode of ["one-shot", "serve"]) {
    it(`a ${mode} run says so, starts no other run, and keeps the lock until they are gone`, async () => {
      if (mode === "one-shot") setEnv("OCCTMCP_OCCTKIT_NO_SERVE", "1");
      hang("script");
      const r = await refused(() => tools.executeScript("// script", undefined, { runTimeoutMs: LIMIT_MS }));
      assert.match(text(r), /^Script failed\./);
      assert.match(text(r), /would not end/);
      assert.deepEqual(
        logged("runs.log").filter((run) => run.kind === "script").map((run) => run.mode),
        [mode],
      );
      // The guard, whose signals are not refused, ends them; the lock is not free before that.
      await lock.withScriptLock(async () => assertNothingLeft(), 30_000);
    });
  }

  it("a run whose occtkit itself will not end is answered all the same", { timeout: 30_000 }, async () => {
    setEnv("OCCTMCP_OCCTKIT_NO_SERVE", "1");
    configure({ hang: ["script"], linger: true });
    const r = await refused(
      () => tools.executeScript("// script", undefined, { runTimeoutMs: LIMIT_MS }),
      "occtkit",
    );
    assert.match(text(r), /would not end/);
    await lock.withScriptLock(async () => assertNothingLeft(), 30_000);
  });
});

describe("the runner answers as execFile does (#350)", () => {
  const run = (code, options) =>
    limitedExecModule.limitedExec.execFile(process.execPath, ["-e", code], {
      timeout: 30_000,
      maxBuffer: 1024,
      ...options,
    });

  it("gives back what was printed", async () => {
    assert.deepEqual(await run("process.stdout.write('out'); process.stderr.write('err')"), {
      stdout: "out",
      stderr: "err",
    });
  });

  it("rejects a failure with the exit code and what was printed", async () => {
    await assert.rejects(run("process.stderr.write('why'); process.exitCode = 3"), (error) => {
      assert.match(error.message, /^Command failed: .*\nwhy$/s);
      assert.deepEqual([error.code, error.killed, error.stderr], [3, false, "why"]);
      return true;
    });
  });

  it("says that the limit was passed", async () => {
    await assert.rejects(run("setTimeout(() => {}, 20000)", { timeout: 500 }), { killed: true });
  });

  it("ends a process that prints more than it may", async () => {
    await assert.rejects(run("process.stdout.write('x'.repeat(5000)); setTimeout(() => {}, 20000)"), {
      message: "stdout maxBuffer length exceeded",
      killed: false,
    });
  });

  it("rejects a command that is not there, and lets the guard go", async () => {
    await assert.rejects(
      limitedExecModule.limitedExec.execFile(join(root, "no-such-command"), [], {
        timeout: 1000,
        maxBuffer: 1024,
        run: {},
      }),
      { code: "ENOENT", message: /ENOENT/ },
    );
  });
});

describe("which processes are a tree's (#350)", () => {
  const row = (pid, ppid, pgid, dead = false) => ({ pid, ppid, pgid, dead });
  // A server (100) leading its own group, with another child (101) and a verb (200) in it. The verb
  // started a build (300), which started a compiler (400) and left an orphan (500) in its group.
  const rows = [
    row(100, 1, 100),
    row(101, 100, 100),
    row(200, 100, 100),
    row(300, 200, 300),
    row(400, 300, 400),
    row(500, 1, 300),
    row(600, 1, 600),
    row(700, 200, 100, true),
  ];
  const tree = (members, groups, table = rows) =>
    processTree.selectTree(table, new Set(members), new Set(groups)).sort((a, b) => a - b);

  it("takes descendants and the groups they lead, and not the group they are in", () => {
    assert.deepEqual(tree([200], []), [200, 300, 400, 500]);
  });

  it("takes an owned group whole, its leader gone or not", () => {
    const orphan = row(800, 1, 200);
    assert.deepEqual(tree([], [200], [...rows, orphan]), [800]);
    assert.deepEqual(tree([], [], [...rows, orphan]), []);
  });

  it("takes the group of a leader that has exited and waits to be reaped", () => {
    const table = [row(200, 100, 100), row(300, 200, 300, true), row(400, 1, 300)];
    assert.deepEqual(tree([200], [], table), [200, 400]);
  });

  it("never takes the caller, pid 1 or a process that has exited", () => {
    const table = [row(1, 0, 1), row(process.pid, 1, 900), row(901, process.pid, 900), row(902, 1, 900, true)];
    assert.deepEqual(tree([1, process.pid, 902], [900], table), [901]);
  });
});
