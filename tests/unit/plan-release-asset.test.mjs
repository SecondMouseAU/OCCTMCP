// scripts/plan-release-asset.sh (SecondMouseAU/OCCTMCP#328): a release gets only what its own tag
// builds.

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { dirname, resolve } from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";

const plan = resolve(dirname(fileURLToPath(import.meta.url)), "../../scripts/plan-release-asset.sh");

function run(event, published, ref, attachTo) {
  const result = spawnSync(plan, [event, published, ref, attachTo], { encoding: "utf8" });
  const outputs = Object.fromEntries(
    result.stdout
      .split("\n")
      .filter(Boolean)
      .map((line) => line.split(/=(.*)/s).slice(0, 2)),
  );
  return { ...result, outputs };
}

describe("plan-release-asset.sh", () => {
  it("builds a published release from its tag and attaches to it", () => {
    const result = run("release", "v1.40.0", "", "");
    assert.equal(result.status, 0, result.stderr);
    assert.deepEqual(result.outputs, { ref: "refs/tags/v1.40.0", tag: "v1.40.0", release: "v1.40.0" });
  });

  it("holds a manual run of a tag to that version", () => {
    const result = run("workflow_dispatch", "", "v1.40.0", "v1.40.0");
    assert.equal(result.status, 0, result.stderr);
    assert.equal(result.outputs.tag, "v1.40.0");
    assert.equal(result.outputs.ref, "refs/tags/v1.40.0");
  });

  it("builds a branch, and attaches nothing or only to a rehearsal name", () => {
    assert.deepEqual(run("workflow_dispatch", "", "main", "").outputs, { ref: "main", tag: "", release: "" });
    const rehearsal = run("workflow_dispatch", "", "main", "asset-rehearsal");
    assert.equal(rehearsal.status, 0, rehearsal.stderr);
    assert.equal(rehearsal.outputs.release, "asset-rehearsal");
  });

  for (const [what, args, message] of [
    ["a branch on a versioned release", ["workflow_dispatch", "", "main", "v1.40.0"], /only what its own tag builds/],
    ["another tag on a versioned release", ["workflow_dispatch", "", "v1.39.1", "v1.40.0"], /only what its own tag builds/],
    ["a published release not named vX.Y.Z", ["release", "kernel-1", "", ""], /is not vX\.Y\.Z/],
    ["no ref", ["workflow_dispatch", "", "", ""], /no ref/],
    ["a line break in a name", ["workflow_dispatch", "", "main", "x\nref=evil"], /white space/],
  ]) {
    it(`refuses ${what}`, () => {
      const result = run(...args);
      assert.equal(result.status, 1, result.stdout);
      assert.match(result.stderr, message);
      assert.equal(result.stdout, "");
    });
  }
});
