/**
 * A change of the scene deletes only files that are inside the scene directory
 * (SecondMouseAU/OCCTMCP#391). A manifest that another program, or an older server, wrote can name a
 * body's file as `../x.brep`, and `remove_body` or `clear_scene` unlinked it there. Where a file is
 * is decided by where the entry really is (the directory it is in, links followed), as the delete
 * rule of SecondMouseAU/OCCTMCP#385 does, and not by looking for `..` in the name.
 *
 * A file that is left, or that cannot be deleted, is named in the answer in the words of
 * tests/fixtures/scene-delete-notes.json, which the Swift server's tests are held to as well
 * (SwiftTests/OCCTMCPCoreTests/OutsideSceneDeleteTests.swift).
 *
 * Run with:  node --test tests/unit/
 */

import { describe, it, before, after, beforeEach } from "node:test";
import assert from "node:assert/strict";
import {
  chmodSync,
  existsSync,
  linkSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, join } from "node:path";

const FAKE_OCCTKIT_SOURCE = `#!/usr/bin/env node
const { readFileSync, writeFileSync } = require("node:fs");
const [verb, requestPath] = process.argv.slice(2);
const req = JSON.parse(readFileSync(requestPath, "utf-8"));
writeFileSync(req.outputPath, verb + " of " + readFileSync(req.a, "utf-8") + readFileSync(req.b, "utf-8"));
process.stdout.write(JSON.stringify({ outputPath: req.outputPath }));
`;

const notes = JSON.parse(readFileSync(new URL("../fixtures/scene-delete-notes.json", import.meta.url), "utf-8"));

let root;
let scene;
let originalPath;
let originalOutputDir;
let sceneTools;
let sceneFiles;
let verbTools;

const text = (r) => r.content[0].text;
const file = (name) => join(scene, name);
const exists = (name) => existsSync(file(name));
/** Beside the scene directory: what `../x.brep` is. */
const beside = (name) => join(root, name);
const manifest = () => JSON.parse(readFileSync(file("manifest.json"), "utf-8"));

/** A scene of `bodies`, each `[id, file]`, with the manifest written, and `graphs` if there are any. */
function sceneOf(bodies, graphs) {
  writeFileSync(
    file("manifest.json"),
    JSON.stringify({
      version: 1,
      timestamp: "t",
      bodies: bodies.map(([id, name]) => ({ id, file: name, format: "brep" })),
      ...(graphs ? { graphs } : {}),
    }),
  );
}

const note = (name, reason, owner = "a removed body") =>
  ` Could not remove ${name || '""'}, a file of ${owner}: ${reason}.`;

before(async () => {
  originalPath = process.env.PATH;
  originalOutputDir = process.env.OCCTMCP_OUTPUT_DIR;
  root = mkdtempSync(join(tmpdir(), "occtmcp-outside-scene-"));
  const bin = join(root, "bin");
  mkdirSync(bin);
  writeFileSync(join(bin, "occtkit"), FAKE_OCCTKIT_SOURCE);
  chmodSync(join(bin, "occtkit"), 0o755);
  process.env.PATH = bin + delimiter + originalPath;
  sceneTools = await import("../../dist/scene-tools.js");
  sceneFiles = await import("../../dist/scene-files.js");
  verbTools = await import("../../dist/verb-tools.js");
});

beforeEach(() => {
  scene = mkdtempSync(join(root, "scene-"));
  process.env.OCCTMCP_OUTPUT_DIR = scene;
  sceneTools.clearHistory();
});

after(() => {
  process.env.PATH = originalPath;
  if (originalOutputDir === undefined) delete process.env.OCCTMCP_OUTPUT_DIR;
  else process.env.OCCTMCP_OUTPUT_DIR = originalOutputDir;
  rmSync(root, { recursive: true, force: true });
});

describe("a file the manifest names outside the scene directory", () => {
  it("is not deleted by remove_body, and is named in the answer", async () => {
    writeFileSync(beside("x.brep"), "OUTSIDE");
    sceneOf([["a", "../x.brep"]]);
    const reply = text(await sceneTools.removeBody("a"));
    assert.equal(readFileSync(beside("x.brep"), "utf-8"), "OUTSIDE", "a file beside the scene directory was deleted");
    assert.deepEqual(manifest().bodies, [], "the body is removed all the same");
    assert.equal(reply, `Removed body "a" (file: ../x.brep). Remaining: 0.${note("../x.brep", notes.reasons.outside)}`);
  });

  it("is not deleted by clear_scene, and the files inside the scene are", async () => {
    writeFileSync(beside("x.brep"), "OUTSIDE");
    writeFileSync(file("b.brep"), "B");
    sceneOf([["a", "../x.brep"], ["b", "b.brep"]]);
    const reply = text(await sceneTools.clearScene(true));
    assert.equal(readFileSync(beside("x.brep"), "utf-8"), "OUTSIDE");
    assert.equal(exists("b.brep"), false);
    assert.equal(reply, `Cleared 2 bodies from scene.${note("../x.brep", notes.reasons.outside)}`);
  });

  it("is not deleted by boolean_op with removeInputs, and is named in the answer", async () => {
    writeFileSync(beside("x.brep"), "OUTSIDE");
    writeFileSync(file("b.brep"), "B");
    sceneOf([["a", "../x.brep"], ["b", "b.brep"]]);
    const reply = text(await verbTools.booleanOp("union", "a", "b", "made", true));
    assert.equal(readFileSync(beside("x.brep"), "utf-8"), "OUTSIDE");
    assert.equal(exists("b.brep"), false);
    assert.deepEqual(manifest().bodies.map((b) => b.id), ["made"]);
    assert.ok(reply.includes(note("../x.brep", notes.reasons.outside, "a removed input")), reply);
  });

  it("is told by where the entry is and not by its name", async () => {
    writeFileSync(file("a.brep"), "A");
    mkdirSync(file("sub"));
    // `sub/../a.brep` is a file of the scene directory, however it is spelled.
    sceneOf([["a", "sub/../a.brep"]]);
    const reply = text(await sceneTools.removeBody("a"));
    assert.equal(exists("a.brep"), false);
    assert.equal(reply, 'Removed body "a" (file: sub/../a.brep). Remaining: 0.');
  });

  it("is a file behind a link to a directory outside, which is not deleted", async () => {
    const elsewhere = mkdtempSync(join(root, "elsewhere-"));
    writeFileSync(join(elsewhere, "a.brep"), "OUTSIDE");
    symlinkSync(elsewhere, file("sub"));
    sceneOf([["a", "sub/a.brep"]]);
    const reply = text(await sceneTools.removeBody("a"));
    assert.equal(readFileSync(join(elsewhere, "a.brep"), "utf-8"), "OUTSIDE");
    assert.ok(reply.includes(note("sub/a.brep", notes.reasons.outside)), reply);
  });

  it("is not a link inside the scene to a file outside: the link goes and the file stays", async () => {
    writeFileSync(beside("x.brep"), "OUTSIDE");
    symlinkSync(beside("x.brep"), file("a.brep"));
    sceneOf([["a", "a.brep"]]);
    const reply = text(await sceneTools.removeBody("a"));
    assert.throws(() => lstatSync(file("a.brep")), "the link is a file of the scene, and goes with its body");
    assert.equal(readFileSync(beside("x.brep"), "utf-8"), "OUTSIDE");
    assert.equal(reply, 'Removed body "a" (file: a.brep). Remaining: 0.');
  });

  it("is not an absolute path, which is taken as a path inside the scene directory", async () => {
    writeFileSync(beside("x.brep"), "OUTSIDE");
    sceneOf([["a", beside("x.brep")]]);
    await sceneTools.removeBody("a");
    assert.equal(readFileSync(beside("x.brep"), "utf-8"), "OUTSIDE");
  });

  it("is also the scene directory itself, which an empty name or a dot names", async () => {
    for (const name of ["", ".", "./", "sub/.."]) {
      mkdirSync(file("sub"), { recursive: true });
      writeFileSync(file("keep.brep"), "KEPT");
      sceneOf([["a", name]]);
      const reply = text(await sceneTools.removeBody("a"));
      assert.equal(exists("keep.brep"), true, `${JSON.stringify(name)} deleted from the scene directory`);
      assert.equal(existsSync(file("manifest.json")), true);
      assert.ok(reply.includes(note(name, notes.reasons.outside)), `${JSON.stringify(name)}: ${reply}`);
    }
  });

  it("is left alone when another body of the scene still names it", async () => {
    writeFileSync(beside("x.brep"), "OUTSIDE");
    sceneOf([["a", "../x.brep"], ["b", "../x.brep"]]);
    const reply = text(await sceneTools.removeBody("a"));
    assert.equal(readFileSync(beside("x.brep"), "utf-8"), "OUTSIDE");
    assert.equal(reply, 'Removed body "a" (file: ../x.brep). Remaining: 1.', "b still names it, and nothing was going to be deleted");
  });

  it("is not named when it is not there", async () => {
    sceneOf([["a", "../nothing.brep"]]);
    const reply = text(await sceneTools.removeBody("a"));
    assert.equal(reply, 'Removed body "a" (file: ../nothing.brep). Remaining: 0.');
  });

  it("is named once when two bodies name it, by the same name or by two", async () => {
    writeFileSync(beside("x.brep"), "OUTSIDE");
    sceneOf([["a", "../x.brep"], ["b", "../x.brep"], ["c", "sub/../../x.brep"]]);
    mkdirSync(file("sub"));
    const reply = text(await sceneTools.clearScene(true));
    assert.equal(readFileSync(beside("x.brep"), "utf-8"), "OUTSIDE");
    assert.equal(reply, `Cleared 3 bodies from scene.${note("../x.brep", notes.reasons.outside)}`);
  });
});

describe("a name that has `..` after a link or after a directory that is not there", () => {
  // The kernel looks `link/..` up as the parent of what the link points at, and a name that goes
  // through a directory that is not there is not there. A lexical tidy of the name does neither.
  it("is the parent of what the link points at: that file is left, and the scene's own is not touched", async () => {
    const elsewhere = mkdtempSync(join(root, "elsewhere-"));
    mkdirSync(join(elsewhere, "deep"));
    writeFileSync(join(elsewhere, "x.brep"), "OUTSIDE");
    writeFileSync(file("x.brep"), "SCENE");
    symlinkSync(join(elsewhere, "deep"), file("link"));
    sceneOf([["a", "link/../x.brep"]]);
    const reply = text(await sceneTools.removeBody("a"));
    assert.equal(readFileSync(join(elsewhere, "x.brep"), "utf-8"), "OUTSIDE");
    assert.equal(readFileSync(file("x.brep"), "utf-8"), "SCENE", "a file of the scene that no body names was deleted");
    assert.ok(reply.includes(note("link/../x.brep", notes.reasons.outside)), reply);
  });

  it("is nothing when the directory before the `..` is not there", async () => {
    writeFileSync(file("x.brep"), "SCENE");
    for (const name of ["gone/../x.brep", "gone/.."]) {
      sceneOf([["a", name]]);
      const reply = text(await sceneTools.removeBody("a"));
      assert.equal(readFileSync(file("x.brep"), "utf-8"), "SCENE", `${name} deleted a file of the scene`);
      assert.equal(reply, `Removed body "a" (file: ${name}). Remaining: 0.`, name);
    }
  });
});

describe("a file that is inside the scene directory", () => {
  it("is deleted from a directory of the scene", async () => {
    mkdirSync(file("sub"));
    writeFileSync(file("sub/a.brep"), "A");
    sceneOf([["a", "sub/a.brep"]]);
    const reply = text(await sceneTools.removeBody("a"));
    assert.equal(exists("sub/a.brep"), false);
    assert.equal(reply, 'Removed body "a" (file: sub/a.brep). Remaining: 0.');
  });

  it("is deleted through a link to a directory of the scene", async () => {
    mkdirSync(file("real"));
    writeFileSync(file("real/a.brep"), "A");
    symlinkSync(file("real"), file("alias"));
    sceneOf([["a", "alias/a.brep"]]);
    await sceneTools.removeBody("a");
    assert.equal(exists("real/a.brep"), false);
  });
});

describe("a file the scene keeps", () => {
  // Named in another case too: a volume that ignores case holds one file for both spellings.
  for (const name of ["manifest.json", "annotations.json", "Annotations.json", "zones.lock"]) {
    it(`is not deleted when a body names it (${name})`, async () => {
      if (name !== "manifest.json") writeFileSync(file(name), "KEPT");
      sceneOf([["a", name]]);
      const reply = text(await sceneTools.removeBody("a"));
      assert.equal(existsSync(file("manifest.json")), true, "the manifest was deleted");
      if (name !== "manifest.json") assert.equal(readFileSync(file(name), "utf-8"), "KEPT", `${name} was deleted`);
      assert.ok(reply.includes(note(name, notes.reasons.sidecar)), reply);
    });
  }
});

describe("a file the scene keeps, named another way", () => {
  /** Whether the volume of the scene gives `other` the file of `name`: one that folds case, or normalisation. */
  const sameFile = (name, other) => {
    writeFileSync(file(name), "KEPT");
    return existsSync(file(other));
  };

  it("is not deleted by another name of it that the volume holds as one file", async (t) => {
    // `ſ` (a long s) is an `s` to a volume that folds case as Unicode does, as APFS does.
    if (!sameFile("annotations.json", "annotationſ.json")) return t.skip("the volume does not fold this name");
    sceneOf([["a", "annotationſ.json"]]);
    const reply = text(await sceneTools.removeBody("a"));
    assert.equal(readFileSync(file("annotations.json"), "utf-8"), "KEPT", "annotations.json was deleted");
    assert.ok(reply.includes(note("annotationſ.json", notes.reasons.sidecar)), reply);
    rmSync(file("annotations.json"));
    sceneOf([["a", "manifest.jſon"]]);
    const again = text(await sceneTools.removeBody("a"));
    assert.equal(existsSync(file("manifest.json")), true, "the manifest was deleted");
    assert.ok(again.includes(note("manifest.jſon", notes.reasons.sidecar)), again);
  });

  it("is not deleted by a hard link to it, which is another name of the same file", async () => {
    writeFileSync(file("annotations.json"), "KEPT");
    linkSync(file("annotations.json"), file("second.json"));
    sceneOf([["a", "second.json"]]);
    const reply = text(await sceneTools.removeBody("a"));
    assert.equal(exists("second.json"), true);
    assert.ok(reply.includes(note("second.json", notes.reasons.sidecar)), reply);
  });

  it("is not deleted from inside a directory that the viewport host reads", async () => {
    mkdirSync(file("highlight_requests"));
    writeFileSync(file("highlight_requests/request.json"), "REQUEST");
    sceneOf([["a", "highlight_requests/request.json"]]);
    const reply = text(await sceneTools.removeBody("a"));
    assert.equal(readFileSync(file("highlight_requests/request.json"), "utf-8"), "REQUEST");
    assert.ok(reply.includes(note("highlight_requests/request.json", notes.reasons.sidecar)), reply);
  });

  it("is a graph's SQLite export, which a body that names it does not take with it", async () => {
    writeFileSync(file("g.sqlite"), "GRAPH");
    sceneOf([["a", "g.sqlite"]], [{ id: "g", file: "g.json" }]);
    const reply = text(await sceneTools.removeBody("a"));
    assert.equal(readFileSync(file("g.sqlite"), "utf-8"), "GRAPH");
    assert.equal(reply, 'Removed body "a" (file: g.sqlite). Remaining: 0.', "the graph still reads it, and nothing was going to be deleted");
  });

  it("is kept when another body names it in the other spelling of its name", async (t) => {
    // A volume that holds the two spellings of `é` as one name holds one file for both.
    const composed = "caf\u00e9.brep";
    const decomposed = "cafe\u0301.brep";
    if (!sameFile(composed, decomposed)) return t.skip("the volume treats the two spellings as two files");
    sceneOf([["a", composed], ["b", decomposed]]);
    const reply = text(await sceneTools.removeBody("a"));
    assert.equal(readFileSync(file(composed), "utf-8"), "KEPT", "b still names it");
    assert.equal(reply, `Removed body "a" (file: ${composed}). Remaining: 1.`);
  });
});

describe("a file that cannot be deleted", () => {
  // A directory that cannot be written to stops an unlink in it, but not for the superuser.
  const skip = process.platform === "win32" || process.getuid?.() === 0;

  it("is named in the answer, and the body is removed all the same", { skip }, async () => {
    mkdirSync(file("sub"));
    writeFileSync(file("sub/a.brep"), "A");
    writeFileSync(file("b.brep"), "B");
    chmodSync(file("sub"), 0o555);
    try {
      sceneOf([["a", "sub/a.brep"], ["b", "b.brep"]]);
      const reply = text(await sceneTools.clearScene(true));
      assert.equal(exists("sub/a.brep"), true);
      assert.equal(exists("b.brep"), false, "the other files go");
      assert.deepEqual(manifest().bodies, []);
      assert.equal(reply, `Cleared 2 bodies from scene.${note("sub/a.brep", "Permission denied")}`);
    } finally {
      chmodSync(file("sub"), 0o755);
    }
  });

  it("is said in the words of `strerror`, which the system's own text differs from", async () => {
    // A name past the limit of one: `lstat` and `unlink` fail with ENAMETOOLONG, which libuv words as "name too long".
    const name = `${"a".repeat(300)}.brep`;
    sceneOf([["a", name]]);
    const reply = text(await sceneTools.removeBody("a"));
    assert.equal(reply, `Removed body "a" (file: ${name}). Remaining: 0.${note(name, "File name too long")}`);
  });
});

describe("the sentence about a file that stayed", () => {
  for (const { owner, left, note: expected } of notes.cases) {
    it(`reads as the Swift server's does (${JSON.stringify(expected).slice(0, 60)})`, () => {
      assert.equal(sceneFiles.leftoverNote(left, owner), expected);
    });
  }

  it("gives the reasons the Swift server gives", () => {
    assert.equal(sceneFiles.LEFT_OUTSIDE, notes.reasons.outside);
    assert.equal(sceneFiles.LEFT_SIDECAR, notes.reasons.sidecar);
  });
});
