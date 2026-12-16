/**
 * Unit tests for the get_scene directory listing (SecondMouseAU/OCCTMCP#299).
 *
 * The answer used to print "Output files:" straight after the manifest, so after a replace an
 * earlier scene's body file and manifest.json.prev read as scene contents. Only the manifest is
 * the scene. OCCTMCP_OUTPUT_DIR points at a fresh tempdir, so nothing outside it is read.
 */

import { describe, it, before, after } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

let dir;
let getScene;

before(async () => {
  ({ getScene } = await import("../../dist/tools.js"));
});

after(() => {
  if (dir) rmSync(dir, { recursive: true, force: true });
});

function scene(manifest, files) {
  if (dir) rmSync(dir, { recursive: true, force: true });
  dir = mkdtempSync(join(tmpdir(), "occtmcp-getscene-"));
  process.env.OCCTMCP_OUTPUT_DIR = dir;
  writeFileSync(join(dir, "manifest.json"), JSON.stringify(manifest, null, 2));
  for (const f of files) writeFileSync(join(dir, f), "x");
}

const line = (text, prefix) => text.split("\n").find((l) => l.startsWith(prefix));

describe("get_scene directory listing", () => {
  it("lists a file as named however its name is spelled, as the Swift server does (#392)", async () => {
    // The directory lists a name as the volume stores it, the manifest has the one it was given.
    const spellings = [
      ["caf\u00e9.brep", "cafe\u0301.brep"],
      ["cafe\u0301.brep", "caf\u00e9.brep"],
    ];
    for (const [named, stored] of spellings) {
      scene(
        { version: 1, bodies: [{ id: "x", file: named }], graphs: [{ id: "g", file: named.replace(".brep", ".json") }] },
        [stored, stored.replace(".brep", ".json")]
      );
      const text = (await getScene()).content[0].text;
      assert.equal(line(text, "Not named by the manifest"), undefined, text);
    }
  });

  it("labels the list as the directory's and says only the manifest is the scene", async () => {
    scene(
      { version: 1, description: "listing", bodies: [{ id: "current", file: "current.brep" }] },
      ["current.brep", "earlier.brep", "manifest.json.prev"]
    );
    const text = (await getScene()).content[0].text;
    assert.ok(!text.includes("Output files:"), "the unlabelled list is back");
    const listing = line(text, "Output directory contents");
    assert.ok(listing, text);
    assert.ok(listing.includes("not the scene"));
    assert.ok(listing.includes("only the manifest above is the scene"));
    assert.ok(
      listing.endsWith(": current.brep, earlier.brep, manifest.json, manifest.json.prev"),
      listing
    );
    assert.ok(text.indexOf('"current"') < text.indexOf("Output directory contents"));
  });

  it("lists the files the manifest does not name apart, and not the ones it names", async () => {
    scene(
      {
        version: 1,
        bodies: [{ id: "current", file: "current.brep" }],
        graphs: [{ id: "g", file: "graph-0.json" }],
      },
      [
        "current.brep",
        "graph-0.json",
        "graph-0.sqlite",
        "output.step",
        "earlier.brep",
        "manifest.json.prev",
        "annotations.json",
      ]
    );
    const text = (await getScene()).content[0].text;
    const unnamed = line(text, "Not named by the manifest");
    assert.ok(unnamed, text);
    // The run's own companion files are not named by the manifest either; the label says so.
    assert.ok(
      unnamed.endsWith(
        ": annotations.json, earlier.brep, graph-0.sqlite, manifest.json.prev, output.step"
      ),
      unnamed
    );
    assert.ok(unnamed.includes("companion files such as output.step"), unnamed);
    const items = (l) => l.slice(l.lastIndexOf("): ") + 3).split(", ");
    const listing = items(line(text, "Output directory contents"));
    const apart = unnamed.slice(unnamed.indexOf("): ") + 3).split(", ");
    for (const named of ["current.brep", "graph-0.json", "manifest.json"]) {
      assert.ok(listing.includes(named), `${named} is missing from the full list`);
      assert.ok(!apart.includes(named), `${named} is named by the manifest`);
    }
  });

  it("has no second line when the manifest names every file", async () => {
    scene({ version: 1, bodies: [{ id: "only", file: "only.brep" }] }, ["only.brep"]);
    const text = (await getScene()).content[0].text;
    assert.ok(line(text, "Output directory contents"), text);
    assert.ok(!text.includes("Not named by the manifest"), text);
  });
});
