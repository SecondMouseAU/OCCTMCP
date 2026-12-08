// scripts/check-binary-paths.sh and scripts/package-server.sh (SecondMouseAU/OCCTMCP#328): a
// release asset carries no path from the machine that built it.
//
// The check is portable and runs everywhere. Packaging needs strip, codesign and BSD tar, so those
// tests run on macOS only (the swift job in tests.yml); they compile a small C fixture, so they need
// no Swift build, and write nothing outside temporary directories.

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { after, describe, it } from "node:test";
import { fileURLToPath } from "node:url";

const scripts = resolve(dirname(fileURLToPath(import.meta.url)), "../../scripts");
const check = join(scripts, "check-binary-paths.sh");
const pack = join(scripts, "package-server.sh");
const BINARY = "occtmcp-server";
const BUNDLE = "OCCTSwiftViewport_OCCTSwiftViewport.bundle";

const made = [];
function scratch(label) {
  // Physical path: the compiler records it, and the script compares it with `pwd -P`.
  const dir = realpathSync(mkdtempSync(join(tmpdir(), `package-server-${label}-`)));
  made.push(dir);
  return dir;
}
after(() => made.forEach((dir) => rmSync(dir, { recursive: true, force: true })));

const run = (command, args, env = {}) =>
  spawnSync(command, args, { encoding: "utf8", env: { ...process.env, ...env } });

function fileWith(content, name = "payload") {
  const path = join(scratch("check"), name);
  writeFileSync(path, content);
  return path;
}

describe("check-binary-paths.sh", () => {
  it("passes a file with no build path", () => {
    const result = run(check, [fileWith("\0\x01 /usr/lib/libSystem.B.dylib \0")]);
    assert.equal(result.status, 0, result.stderr);
  });

  for (const path of ["/Users/somebody/checkout/a.o", "/home/somebody/checkout/a.o"]) {
    it(`fails on ${path.split("/")[1]} paths between NUL bytes`, () => {
      const result = run(check, [fileWith(`\0\0${path}\0\0`)]);
      assert.equal(result.status, 1);
      assert.match(result.stderr, /1 build-path match/);
    });
  }

  it("fails on $HOME and on a --root outside any home", () => {
    const inHome = run(check, [fileWith("x /srv/acct/build x")], { HOME: "/srv/acct" });
    assert.equal(inHome.status, 1);
    const underRoot = run(check, ["--root", "/opt/ws", fileWith("x /opt/ws/a.o x")]);
    assert.equal(underRoot.status, 1);
  });

  it("reads every file under a directory", () => {
    const dir = scratch("tree");
    mkdirSync(join(dir, "a", "b"), { recursive: true });
    writeFileSync(join(dir, "clean"), "nothing");
    writeFileSync(join(dir, "a", "b", "dirty name"), "/Users/somebody/x");
    const result = run(check, [dir]);
    assert.equal(result.status, 1);
    assert.match(result.stderr, /1 of 2 file/);
  });

  it("refuses what it cannot read, and a root that matches everything", () => {
    assert.equal(run(check, [scratch("empty")]).status, 2);
    assert.equal(run(check, [fileWith("x", "asset.tar.gz")]).status, 2);
    assert.equal(run(check, ["--root", "/", fileWith("x")]).status, 2);
    assert.equal(run(check, [join(scratch("none"), "missing")]).status, 2);
  });
});

/** A build directory holding a compiled stand-in for the server and a stub shader bundle. */
function buildDir(source, { bundle = true } = {}) {
  const dir = scratch("build");
  mkdirSync(join(dir, "src"));
  writeFileSync(join(dir, "src", "main.c"), source);
  const compiled = run("cc", ["-g", "-o", join(dir, BINARY), join(dir, "src", "main.c")]);
  assert.equal(compiled.status, 0, compiled.stderr);
  if (bundle) {
    mkdirSync(join(dir, BUNDLE, "Contents"), { recursive: true });
    writeFileSync(join(dir, BUNDLE, "Contents", "Info.plist"), "<plist/>\n");
  }
  return dir;
}

const CLEAN = "int main(void) { return 0; }\n";
const asset = "occtmcp-server-v9.8.7-macos-arm64";

describe("package-server.sh", { skip: process.platform !== "darwin" }, () => {
  it("strips the symbol table, neutralises the owner and writes a checksum", () => {
    const from = buildDir(CLEAN);
    const out = scratch("out");
    // The fixture is dirty before packaging, so a clean result below means something.
    assert.equal(run(check, ["--root", from, join(from, BINARY)]).status, 1);

    const result = run(pack, ["--version", "9.8.7", "--from", from, "--out", out]);
    assert.equal(result.status, 0, result.stderr);

    const tarball = join(out, `${asset}.tar.gz`);
    const sums = spawnSync("shasum", ["-a", "256", "-c", `${asset}.tar.gz.sha256`], { cwd: out });
    assert.equal(sums.status, 0);
    const owners = run("tar", ["-tvzf", tarball])
      .stdout.trim()
      .split("\n")
      .map((line) => line.split(/\s+/).slice(2, 4).join(":"));
    assert.deepEqual([...new Set(owners)], ["root:wheel"]);

    const unpacked = scratch("unpacked");
    assert.equal(run("tar", ["-xzf", tarball, "-C", unpacked]).status, 0);
    const shipped = join(unpacked, asset, BINARY);
    assert.equal(run(check, ["--root", from, join(unpacked, asset)]).status, 0);
    assert.equal(run("codesign", ["--verify", "--strict", shipped]).status, 0);
    assert.equal(run(shipped, []).status, 0);
    assert.ok(existsSync(join(unpacked, asset, BUNDLE, "Contents", "Info.plist")));
  });

  it("writes nothing when a path survives stripping", () => {
    const from = buildDir(
      '#include <stdio.h>\nint main(void) { puts("/Users/somebody/checkout/a.cxx"); return 0; }\n',
    );
    const out = scratch("out");
    const result = run(pack, ["--version", "9.8.7", "--from", from, "--out", out]);
    assert.equal(result.status, 1);
    assert.match(result.stderr, /hold a build path/);
    assert.ok(!existsSync(join(out, `${asset}.tar.gz`)));
    assert.ok(!existsSync(join(out, `${asset}.tar.gz.sha256`)));
  });

  it("refuses a build without the bundle, and a version with a leading v", () => {
    const out = scratch("out");
    const noBundle = buildDir(CLEAN, { bundle: false });
    assert.equal(run(pack, ["--version", "9.8.7", "--from", noBundle, "--out", out]).status, 1);
    const from = buildDir(CLEAN);
    assert.equal(run(pack, ["--version", "v9.8.7", "--from", from, "--out", out]).status, 1);
    assert.ok(!existsSync(join(out, `${asset}.tar.gz`)));
  });
});
