// scripts/smoke-server.py (SecondMouseAU/OCCTMCP#328): a release asset that does not work is not
// attached. These drive it against a stand-in server, so they need no Swift build.

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { chmodSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { after, describe, it } from "node:test";
import { fileURLToPath } from "node:url";

const smoke = resolve(dirname(fileURLToPath(import.meta.url)), "../../scripts/smoke-server.py");
const dir = mkdtempSync(join(tmpdir(), "smoke-server-"));
after(() => rmSync(dir, { recursive: true, force: true }));
writeFileSync(join(dir, "shape.brep"), "stand-in\n");

/** A stand-in MCP server; `fault` picks the one thing it gets wrong. */
function standIn(fault) {
  const path = join(dir, `server-${fault}`);
  writeFileSync(
    path,
    `#!${process.execPath}
const fs = require("node:fs");
const fault = ${JSON.stringify(fault)};
let loaded;
const say = (id, result) => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id, result }) + "\\n");
require("node:readline")
  .createInterface({ input: process.stdin })
  .on("line", (line) => {
    const { id, method, params } = JSON.parse(line);
    if (method === "initialize") say(id, { serverInfo: { version: fault === "version" ? "9.9.8" : "9.9.9" } });
    if (method === "tools/list") {
      const names = fault === "tools" ? ["read_brep"] : ["read_brep", "render_preview"];
      say(id, { tools: names.map((name) => ({ name })) });
    }
    if (method !== "tools/call") return;
    const refuse = (text) => say(id, { isError: true, content: [{ type: "text", text }] });
    if (params.name === "read_brep") {
      if (fault === "garbage") return process.stdout.write("Fatal error: not JSON\\n");
      if (fault === "unreadable") return refuse("cannot read that file");
      if (!fs.existsSync(params.arguments.inputPath)) return refuse("no such file");
      loaded = params.arguments.bodyId;
    }
    if (params.name === "render_preview" && !params.arguments.bodyIds.includes(loaded)) return refuse("unknown body");
    if (fault === "dies" && params.name === "render_preview") process.exit(0);
    if (fault === "error" && params.name === "render_preview") return refuse("no shader bundle");
    if (params.name === "render_preview" && fault !== "nofile") {
      const header = fault === "notpng" ? "GIF89a" : "\\x89PNG\\r\\n\\x1a\\n";
      fs.writeFileSync(params.arguments.outputPath, Buffer.from(header, "latin1"));
    }
    say(id, { content: [] });
  })
  .on("close", () => process.exit(fault === "exit" ? 3 : 0));
`,
  );
  chmodSync(path, 0o755);
  return path;
}

const run = (fault) =>
  spawnSync("python3", [smoke, "--version", "9.9.9", "--brep", join(dir, "shape.brep"), standIn(fault)], {
    encoding: "utf8",
  });

describe("smoke-server.py", () => {
  it("passes a server that loads, renders and exits", () => {
    const result = run("none");
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, /version 9\.9\.9, 2 tools/);
  });

  for (const [fault, message] of [
    ["version", /reports version 9\.9\.8, not 9\.9\.9/],
    ["tools", /tools missing.*render_preview/],
    ["error", /render_preview answered an error: no shader bundle/],
    ["dies", /ended while answering tools\/call render_preview \(status 0\)/],
    ["unreadable", /read_brep answered an error: cannot read that file/],
    ["garbage", /not JSON/],
    ["nofile", /wrote no file/],
    ["notpng", /not a PNG/],
    ["exit", /exited with status 3/],
  ]) {
    it(`fails when the server's fault is: ${fault}`, () => {
      const result = run(fault);
      assert.equal(result.status, 1, result.stdout + result.stderr);
      assert.match(result.stderr, message);
    });
  }
});
