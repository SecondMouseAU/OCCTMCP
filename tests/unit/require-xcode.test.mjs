// .github/actions/require-xcode (SecondMouseAU/OCCTMCP#334): no job compiles with a toolchain older
// than the one OCCTMCP needs. Fake xcodebuild and swift stand in for the installed Xcodes.

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { after, describe, it } from "node:test";
import { fileURLToPath } from "node:url";

const script = resolve(
  dirname(fileURLToPath(import.meta.url)),
  "../../.github/actions/require-xcode/require-xcode.sh",
);
const made = [];
after(() => made.forEach((dir) => rmSync(dir, { recursive: true, force: true })));

/** A runner with `selected` as the default Xcode and `installed` apps ({ name: version }). */
function run({ selected, swift = "6.4.2", installed = {} }) {
  const root = mkdtempSync(join(tmpdir(), "require-xcode-"));
  made.push(root);
  const bin = join(root, "bin");
  const apps = join(root, "Applications");
  mkdirSync(bin);
  mkdirSync(apps);
  for (const [name, version] of Object.entries(installed)) {
    const developer = join(apps, `${name}.app`, "Contents", "Developer");
    mkdirSync(developer, { recursive: true });
    writeFileSync(join(developer, "version"), version);
  }
  const tool = (name, body) => {
    writeFileSync(join(bin, name), `#!/bin/sh\n${body}\n`);
    chmodSync(join(bin, name), 0o755);
  };
  tool(
    "xcodebuild",
    `if [ -n "$DEVELOPER_DIR" ]; then v=$(cat "$DEVELOPER_DIR/version"); else v=${selected}; fi
echo "Xcode $v"; echo "Build version 1A1"`,
  );
  tool("swift", `echo "swift-driver version: 1.0 Apple Swift version ${swift} (fake)"`);
  const githubEnv = join(root, "github_env");
  writeFileSync(githubEnv, "");
  const env = {
    PATH: `${bin}:/usr/bin:/bin`,
    APPLICATIONS_DIR: apps,
    GITHUB_ENV: githubEnv,
  };
  const result = spawnSync("bash", [script, "27.2", "6.4.2"], { encoding: "utf8", env });
  return { ...result, apps, exported: readFileSync(githubEnv, "utf8") };
}

describe("require-xcode.sh", () => {
  for (const version of ["27.2", "27.2.1", "28.0"]) {
    it(`keeps the selected Xcode when it is ${version}`, () => {
      const result = run({ selected: version });
      assert.equal(result.status, 0, result.stdout + result.stderr);
      assert.equal(result.exported, "");
      assert.match(result.stdout, new RegExp(`Xcode ${version.replaceAll(".", "\\.")},`));
    });
  }

  it("switches to the newest installed release that is new enough", () => {
    const result = run({
      selected: "27.1",
      // Named so that the newest is neither first nor last in directory order.
      installed: { Xcode_a: "27.1", Xcode_b: "27.2", Xcode_c: "27.10", Xcode_d: "27.3", Xcode_e_beta: "28.0" },
    });
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.equal(result.exported, `DEVELOPER_DIR=${result.apps}/Xcode_c.app/Contents/Developer\n`);
    assert.match(result.stdout, /Xcode 27\.10,/);
  });

  it("fails when nothing new enough is installed", () => {
    const result = run({ selected: "26.6", installed: { Xcode_26_6: "26.6", Xcode_27_1: "27.1" } });
    assert.equal(result.status, 1, result.stdout);
    assert.match(result.stdout, /27\.2 or later is needed: 26\.6 is selected/);
    assert.equal(result.exported, "");
  });

  it("fails when another toolchain gives an older swift", () => {
    const result = run({ selected: "27.2", swift: "6.4" });
    assert.equal(result.status, 1, result.stdout);
    assert.match(result.stdout, /swift is 6\.4, older than 6\.4\.2/);
  });
});
