/**
 * A file that a body of the manifest reads is never deleted by a change of the scene
 * (SecondMouseAU/OCCTMCP#385), by where the file really is and not by its name.
 *
 * The server makes no symlinks in a scene, so the tests make them: a body's file that is a link to
 * another body's file, a chain of two links, and a link that no body reads through.
 *
 * Run with:  node --test tests/unit/
 */

import { describe, it, before, after, beforeEach } from "node:test";
import assert from "node:assert/strict";
import {
  existsSync,
  lstatSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

let root;
let scene;
let originalOutputDir;
let sceneTools;
let sceneFiles;

const file = (name) => join(scene, name);
const exists = (name) => existsSync(file(name));
const isLink = (name) => lstatSync(file(name)).isSymbolicLink();

/** A scene of `bodies`, each `[id, file]`, with the manifest written. */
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

before(async () => {
  originalOutputDir = process.env.OCCTMCP_OUTPUT_DIR;
  root = mkdtempSync(join(tmpdir(), "occtmcp-body-deletes-"));
  sceneTools = await import("../../dist/scene-tools.js");
  sceneFiles = await import("../../dist/scene-files.js");
});

beforeEach(() => {
  scene = mkdtempSync(join(root, "scene-"));
  process.env.OCCTMCP_OUTPUT_DIR = scene;
  sceneTools.clearHistory();
});

after(() => {
  if (originalOutputDir === undefined) delete process.env.OCCTMCP_OUTPUT_DIR;
  else process.env.OCCTMCP_OUTPUT_DIR = originalOutputDir;
  rmSync(root, { recursive: true, force: true });
});

describe("a change of the scene that deletes the file of a body", () => {
  it("deletes a file that no body reads", async () => {
    writeFileSync(file("a.brep"), "A");
    writeFileSync(file("b.brep"), "B");
    sceneOf([["a", "a.brep"], ["b", "b.brep"]]);
    await sceneTools.removeBody("a");
    assert.equal(exists("a.brep"), false);
    assert.equal(exists("b.brep"), true);
  });

  it("keeps the file that another body's symlink points at", async () => {
    writeFileSync(file("a.brep"), "A");
    symlinkSync(file("a.brep"), file("b.brep"));
    sceneOf([["a", "a.brep"], ["b", "b.brep"]]);
    await sceneTools.removeBody("a");
    assert.equal(readFileSync(file("b.brep"), "utf-8"), "A", "the body that reads through the link lost its file");
  });

  it("keeps the file at the end of a chain of two links", async () => {
    writeFileSync(file("a.brep"), "A");
    symlinkSync(file("a.brep"), file("middle.link"));
    symlinkSync(file("middle.link"), file("b.brep"));
    sceneOf([["a", "a.brep"], ["b", "b.brep"]]);
    await sceneTools.removeBody("a");
    assert.equal(readFileSync(file("b.brep"), "utf-8"), "A");
  });

  it("keeps the file at the end of a chain of two relative links", async () => {
    writeFileSync(file("a.brep"), "A");
    symlinkSync("a.brep", file("middle.link"));
    symlinkSync("middle.link", file("b.brep"));
    sceneOf([["a", "a.brep"], ["b", "b.brep"]]);
    await sceneTools.removeBody("a");
    assert.equal(readFileSync(file("b.brep"), "utf-8"), "A");
  });

  it("keeps a link that another body reads through", async () => {
    writeFileSync(file("real.brep"), "A");
    symlinkSync(file("real.brep"), file("a.brep"));
    symlinkSync(file("a.brep"), file("b.brep"));
    sceneOf([["a", "a.brep"], ["b", "b.brep"]]);
    await sceneTools.removeBody("a");
    assert.equal(isLink("a.brep"), true, "the link on the way to b's file was deleted");
    assert.equal(readFileSync(file("b.brep"), "utf-8"), "A");
  });

  it("keeps a file that a graph reads through a link", async () => {
    writeFileSync(file("a.brep"), "A");
    symlinkSync(file("a.brep"), file("graph-0.json"));
    sceneOf([["a", "a.brep"]], [{ id: "g", file: "graph-0.json" }]);
    await sceneTools.removeBody("a");
    assert.equal(readFileSync(file("graph-0.json"), "utf-8"), "A");
  });

  it("deletes a link that no body reads through, and leaves what it points at", async () => {
    writeFileSync(file("kept.brep"), "KEPT");
    symlinkSync(file("kept.brep"), file("a.brep"));
    sceneOf([["a", "a.brep"]]);
    await sceneTools.removeBody("a");
    assert.equal(existsSync(file("a.brep")), false);
    assert.equal(readFileSync(file("kept.brep"), "utf-8"), "KEPT");
  });

  it("leaves the file of a body that stays when the link to it goes", async () => {
    writeFileSync(file("a.brep"), "A");
    symlinkSync(file("a.brep"), file("b.brep"));
    sceneOf([["a", "a.brep"], ["b", "b.brep"]]);
    await sceneTools.removeBody("b");
    assert.equal(existsSync(file("b.brep")), false);
    assert.equal(readFileSync(file("a.brep"), "utf-8"), "A");
  });

  it("clears every file when no body stays, links included", async () => {
    writeFileSync(file("a.brep"), "A");
    symlinkSync(file("a.brep"), file("b.brep"));
    sceneOf([["a", "a.brep"], ["b", "b.brep"]]);
    await sceneTools.clearScene(true);
    assert.equal(exists("a.brep"), false);
    assert.equal(existsSync(file("b.brep")), false);
  });

  it("takes a body's file in a directory behind a link for the file it is", async () => {
    const elsewhere = mkdtempSync(join(root, "elsewhere-"));
    writeFileSync(join(elsewhere, "a.brep"), "A");
    symlinkSync(elsewhere, file("sub"));
    symlinkSync(join(elsewhere, "a.brep"), file("b.brep"));
    sceneOf([["a", "sub/a.brep"], ["b", "b.brep"]]);
    await sceneTools.removeBody("a");
    assert.equal(readFileSync(file("b.brep"), "utf-8"), "A");
    assert.equal(readFileSync(join(elsewhere, "a.brep"), "utf-8"), "A");
  });
});

describe("the places a body reads through", () => {
  it("is the file, each link on the way and the file it ends at", () => {
    writeFileSync(file("a.brep"), "A");
    symlinkSync(file("a.brep"), file("middle.link"));
    symlinkSync("middle.link", file("b.brep"));
    const places = sceneFiles.placesRead(file("b.brep"));
    assert.equal(places.length, 3);
    assert.ok(places[0].endsWith("/b.brep"));
    assert.ok(places[1].endsWith("/middle.link"));
    assert.ok(places[2].endsWith("/a.brep"));
  });

  it("stops at a loop of links", () => {
    symlinkSync(file("two.link"), file("one.link"));
    symlinkSync(file("one.link"), file("two.link"));
    assert.ok(sceneFiles.placesRead(file("one.link")).length <= 41);
  });
});
