// scripts/install-server.sh (SecondMouseAU/OCCTMCP#311): the Swift server and the shader bundle
// it renders with are installed together, each renamed into place, with no temporary left behind.
//
// The script is run on a stub binary and a stub bundle in temporary directories, so the test needs
// no Swift build and writes nothing outside them.

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { after, describe, it } from "node:test";
import { fileURLToPath } from "node:url";

const script = resolve(dirname(fileURLToPath(import.meta.url)), "../../scripts/install-server.sh");
const BINARY = "occtmcp-server";
const BUNDLE = "OCCTSwiftViewport_OCCTSwiftViewport.bundle";

const made = [];
function scratch(label) {
  const dir = mkdtempSync(join(tmpdir(), `install-server-${label}-`));
  made.push(dir);
  return dir;
}
after(() => made.forEach((dir) => rmSync(dir, { recursive: true, force: true })));

/** A build directory holding a stub binary and a stub bundle carrying `generation` in each. */
function buildDir(generation, { bundle = true, binary = true } = {}) {
  const dir = scratch("build");
  if (binary) {
    writeFileSync(join(dir, BINARY), `#!/bin/sh\necho ${generation}\n`);
    chmodSync(join(dir, BINARY), 0o755);
  }
  if (bundle) {
    mkdirSync(join(dir, BUNDLE, "Contents"), { recursive: true });
    writeFileSync(join(dir, BUNDLE, "Contents", `gen-${generation}`), generation);
  }
  return dir;
}

function install(from, prefix) {
  return spawnSync("bash", [script, "--from", from, "--prefix", prefix], { encoding: "utf8" });
}

describe("scripts/install-server.sh", () => {
  it("installs the binary and the bundle beside it and leaves nothing else", () => {
    const prefix = join(scratch("prefix"), "bin");
    const result = install(buildDir("one"), prefix);
    assert.equal(result.status, 0, result.stderr);
    assert.deepEqual(readdirSync(prefix).sort(), [BINARY, BUNDLE].sort());
    assert.ok(statSync(join(prefix, BINARY)).mode & 0o111, "the binary is executable");
    assert.ok(existsSync(join(prefix, BUNDLE, "Contents", "gen-one")));
  });

  it("replaces an earlier install, bundle contents included", () => {
    const prefix = scratch("prefix");
    assert.equal(install(buildDir("one"), prefix).status, 0);
    const result = install(buildDir("two"), prefix);
    assert.equal(result.status, 0, result.stderr);
    assert.match(readFileSync(join(prefix, BINARY), "utf8"), /echo two/);
    assert.ok(existsSync(join(prefix, BUNDLE, "Contents", "gen-two")));
    assert.ok(
      !existsSync(join(prefix, BUNDLE, "Contents", "gen-one")),
      "a file of the old bundle is not left in the new one",
    );
    assert.ok(!existsSync(join(prefix, BUNDLE, BUNDLE)), "the bundle is not nested in itself");
    assert.deepEqual(readdirSync(prefix).sort(), [BINARY, BUNDLE].sort());
  });

  it("refuses a build directory with no bundle and installs nothing", () => {
    const prefix = scratch("prefix");
    const result = install(buildDir("one", { bundle: false }), prefix);
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /^install-server: .*bundle/s, "the script's own message");
    assert.match(result.stderr, new RegExp(BUNDLE));
    assert.deepEqual(readdirSync(prefix), []);
  });

  it("refuses a build directory with no binary and installs nothing", () => {
    const prefix = scratch("prefix");
    const result = install(buildDir("one", { binary: false }), prefix);
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, new RegExp(BINARY));
    assert.deepEqual(readdirSync(prefix), []);
  });

  it("keeps the earlier install when the new build is refused", () => {
    const prefix = scratch("prefix");
    assert.equal(install(buildDir("one"), prefix).status, 0);
    const result = install(buildDir("two", { bundle: false }), prefix);
    assert.notEqual(result.status, 0);
    assert.match(readFileSync(join(prefix, BINARY), "utf8"), /echo one/);
    assert.ok(existsSync(join(prefix, BUNDLE, "Contents", "gen-one")));
  });

  it("rejects an unknown argument", () => {
    const result = spawnSync("bash", [script, "--nope"], { encoding: "utf8" });
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /unknown argument/);
  });
});
