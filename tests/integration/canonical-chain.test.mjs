/**
 * Integration test: exercises the canonical end-to-end chain across every
 * Phase 2 + Phase 3 tool against a real occtkit subprocess.
 *
 * Slow (~30–120s depending on whether occtkit needs a rebuild). Run with:
 *   npm run test:integration
 *
 * Setup: copies the user's existing BREP from iCloud (or from a fixture
 * shipped in tests/fixtures/) into a fresh tempdir, points
 * OCCTMCP_OUTPUT_DIR at it, and runs the chain. No live scene is touched.
 *
 * Tools exercised: execute_script, validate_geometry, recognize_features, compute_metrics,
 * query_topology, transform_body, measure_distance, analyze_clearance,
 * boolean_op, mirror_or_pattern, heal_shape, check_thickness,
 * generate_mesh, simplify_mesh, render_preview, export_scene,
 * inspect_assembly, apply_feature, generate_drawing, remove_body,
 * clear_scene, compare_versions.
 *
 * Tools NOT exercised here: read_brep (would clobber if mis-pointed; covered
 * once we have a fixture STEP), import_file (see import-file.test.mjs),
 * set_assembly_metadata (writes XBF; covered once we have a multi-component
 * fixture).
 */

import { describe, it, before, after } from "node:test";
import assert from "node:assert/strict";
import {
  mkdtempSync,
  rmSync,
  existsSync,
  copyFileSync,
  writeFileSync,
  readFileSync,
  readdirSync,
  statSync,
} from "node:fs";
import { tmpdir, homedir } from "node:os";
import { join } from "node:path";

const ICLOUD_BREP = join(
  homedir(),
  "Library/Mobile Documents/com~apple~CloudDocs/OCCTSwiftScripts/output/body-0.brep"
);
const FIXTURE_BREP = join(
  process.cwd(),
  "tests/fixtures/cylinder.brep"
);

let SCENE_DIR;
let SCRIPT_OUTPUT_DIR;
let tools;
let serve;
let scene;
let verb;
let api;

function pickStarterBrep() {
  if (existsSync(ICLOUD_BREP)) return ICLOUD_BREP;
  if (existsSync(FIXTURE_BREP)) return FIXTURE_BREP;
  return null;
}

before(async () => {
  const starter = pickStarterBrep();
  if (!starter) {
    throw new Error(
      `No starter BREP found. Expected one of:\n  ${ICLOUD_BREP}\n  ${FIXTURE_BREP}`
    );
  }

  SCENE_DIR = mkdtempSync(join(tmpdir(), "occtmcp-itest-"));
  process.env.OCCTMCP_OUTPUT_DIR = SCENE_DIR;

  // Seed the scene with a single body called "cyl"
  copyFileSync(starter, join(SCENE_DIR, "body-0.brep"));
  const manifest = {
    version: 1,
    timestamp: new Date().toISOString(),
    description: "Integration-test scene",
    bodies: [
      { id: "cyl", file: "body-0.brep", format: "brep", color: [0.8, 0.7, 0.3, 1] },
    ],
  };
  writeFileSync(join(SCENE_DIR, "manifest.json"), JSON.stringify(manifest, null, 2));

  // Import the modules — relies on dist/ already being built
  tools = await import("../../dist/tools.js");
  serve = await import("../../dist/occtkit-serve.js");
  scene = await import("../../dist/scene-tools.js");
  verb = await import("../../dist/verb-tools.js");
  api = await import("../../dist/api-tools.js");
});

after(() => {
  // execute_script leaves its `occtkit run --serve` child running, which would hold this process open.
  serve?.getServeProcess().shutdown();
  for (const dir of [SCENE_DIR, SCRIPT_OUTPUT_DIR]) {
    if (dir && existsSync(dir)) {
      rmSync(dir, { recursive: true, force: true });
    }
  }
});

function parseJSON(toolResult) {
  return JSON.parse(toolResult.content[0].text);
}

function trailingJSON(toolResult) {
  // Tools that prefix with a human-readable line then dump multi-line JSON.
  // Match the last "\n{" (the start of a top-level block) — the preamble
  // may itself embed inline JSON like `{"kind":"fillet"}`, so first-{
  // doesn't cut it.
  const t = toolResult.content[0].text;
  const i = t.lastIndexOf("\n{");
  assert.ok(i >= 0, `no trailing JSON block found in tool output:\n${t}`);
  return JSON.parse(t.slice(i + 1));
}

describe("canonical chain", () => {
  // The script writes where OCCTMCP_OUTPUT_DIR points (#344), through the serve child and through a
  // one-shot run. OCCTSWIFT_OUTPUT_DIR names a second tempdir: the override has to win over it, and a
  // script that did not get the override would land there, not in this machine's own scene.
  async function scriptWritesToTheOverride(description) {
    // A directory of its own, so the seeded scene is left alone.
    SCRIPT_OUTPUT_DIR ??= mkdtempSync(join(tmpdir(), "occtmcp-itest-script-"));
    const elsewhere = join(SCRIPT_OUTPUT_DIR, "not-the-override");
    process.env.OCCTMCP_OUTPUT_DIR = SCRIPT_OUTPUT_DIR;
    process.env.OCCTSWIFT_OUTPUT_DIR = elsewhere;
    try {
      const r = await tools.executeScript(
        [
          "import OCCTSwift",
          "import ScriptHarness",
          "",
          "let ctx = ScriptContext()",
          "guard let box = Shape.box(width: 10, height: 10, depth: 10) else {",
          '    throw ScriptError.message("box failed")',
          "}",
          'try ctx.add(box, id: "cube", color: ScriptContext.Colors.steel, name: "Cube")',
          `try ctx.emit(description: "${description}")`,
          'print("occtmcp itest: emitted")',
          "",
        ].join("\n")
      );
      assert.match(r.content[0].text, /^Script executed successfully\./);
      assert.match(r.content[0].text, /occtmcp itest: emitted/);
      const emitted = JSON.parse(readFileSync(join(SCRIPT_OUTPUT_DIR, "manifest.json"), "utf-8"));
      assert.equal(emitted.description, description);
      assert.deepEqual(emitted.bodies.map((b) => b.id), ["cube"]);
      assert.equal(existsSync(elsewhere), false);
    } finally {
      process.env.OCCTMCP_OUTPUT_DIR = SCENE_DIR;
      delete process.env.OCCTSWIFT_OUTPUT_DIR;
    }
  }

  // The execute_script tests stay first: theirs is the first script run of this process, so on a
  // clean runner it is the one that waits for the script workspace to build (#339).
  it("execute_script runs a first script, building the workspace before it", async () => {
    await scriptWritesToTheOverride("10 mm steel cube, served");
  });

  it("execute_script writes to the override in a one-shot run too", async () => {
    process.env.OCCTMCP_OCCTKIT_NO_SERVE = "1";
    try {
      await scriptWritesToTheOverride("10 mm steel cube, one shot");
    } finally {
      delete process.env.OCCTMCP_OCCTKIT_NO_SERVE;
    }
  });

  it("execute_script reports a script that does not compile as that script's error", async () => {
    const r = await tools.executeScript("import OCCTSwift\nlet x = occtmcpUndefinedName\n");
    assert.match(r.content[0].text, /^Script failed\./);
    assert.match(r.content[0].text, /occtmcpUndefinedName/);
    assert.doesNotMatch(r.content[0].text, /script workspace/);
  });

  it("compute_metrics returns volume + bbox + principal axes", async () => {
    const r = await verb.computeMetrics("cyl");
    const data = parseJSON(r);
    assert.ok(data.volume > 0, "volume should be positive");
    assert.ok(Array.isArray(data.boundingBox.min));
    assert.ok(Array.isArray(data.boundingBox.max));
    assert.ok(Array.isArray(data.principalAxes.moments));
  });

  it("validate_geometry reports per-body health", async () => {
    const r = await api.validateGeometry();
    const data = parseJSON(r);
    assert.ok(Array.isArray(data.bodies));
    assert.equal(data.bodies.length, 1);
    assert.equal(data.bodies[0].id, "cyl");
    assert.equal(data.bodies[0].isValid, true);
  });

  it("query_topology returns face IDs", async () => {
    const r = await verb.queryTopology("cyl", "face");
    const data = parseJSON(r);
    assert.equal(data.entity, "face");
    assert.ok(data.results.length >= 3, "cylinder has 3 faces (lateral + 2 caps)");
    for (const f of data.results) {
      assert.match(f.id, /^face\[\d+\]$/);
    }
  });

  it("recognize_features returns pockets/holes (likely empty for plain cyl)", async () => {
    const r = await api.recognizeFeatures("cyl");
    const data = parseJSON(r);
    assert.equal(data.bodyId, "cyl");
    assert.ok(Array.isArray(data.pockets));
    assert.ok(Array.isArray(data.holes));
  });

  it("transform_body creates a translated copy", async () => {
    const r = await verb.transformBody("cyl", [40, 0, 0], undefined, undefined, undefined, false, "cyl2");
    const data = trailingJSON(r);
    assert.ok(data.outputPath.endsWith(".brep"));
    assert.deepEqual(data.trsf.slice(12, 15), [40, 0, 0]);
  });

  it("measure_distance between cyl and cyl2 is non-negative", async () => {
    const r = await verb.measureDistance("cyl", "cyl2");
    const data = parseJSON(r);
    assert.ok(typeof data.minDistance === "number");
    assert.ok(data.minDistance >= 0);
  });

  // occtkit 1.7.4 measures a named face. Before it, the ref was ignored and the whole body measured.
  it("measure_distance measures the named face, and says when two planar faces are parallel", async () => {
    const measure = async (from, to) => verb.measureDistance("cyl2", "cyl2", from, to);
    // From a point above the copy's axis: only its base face is 100 away.
    const distances = [];
    for (const i of [0, 1, 2]) {
      distances.push(parseJSON(await measure("point:40,0,100", `face[${i}]`)).minDistance);
    }
    assert.ok(distances.some((d) => Math.abs(d - 100) < 1e-6), `no face is 100 away: ${distances}`);
    // Only the two caps are a planar pair; the side face has no parallelism to report.
    const reported = [];
    for (const [a, b] of [[0, 1], [0, 2], [1, 2]]) {
      const data = parseJSON(await measure(`face[${a}]`, `face[${b}]`));
      if ("isParallel" in data) reported.push(data.isParallel);
    }
    assert.deepEqual(reported, [true]);
    assert.match((await measure("face[99]")).content[0].text, /out of range/);
  });

  it("analyze_clearance produces pair entries", async () => {
    const r = await verb.analyzeClearance(["cyl", "cyl2"]);
    const data = parseJSON(r);
    assert.equal(data.pairs.length, 1);
    assert.ok(typeof data.pairs[0].minDistance === "number");
  });

  it("boolean_op union produces a new body", async () => {
    const r = await verb.booleanOp("union", "cyl", "cyl2", "merged");
    const text = r.content[0].text;
    assert.match(text, /Boolean union/);
    const data = trailingJSON(r);
    assert.equal(data.isValid, true);
  });

  it("mirror_or_pattern linear produces 3 bodies", async () => {
    const r = await verb.mirrorOrPattern(
      "cyl",
      "linear",
      { direction: [0, 1, 0], spacing: 30, count: 3 },
      "row"
    );
    const text = r.content[0].text;
    assert.match(text, /3 bodies/);
  });

  it("heal_shape produces before/after stats", async () => {
    const r = await verb.healShape("cyl", undefined, "cyl_healed");
    const data = trailingJSON(r);
    assert.ok(data.before);
    assert.ok(data.after);
    assert.ok(data.outputPath.endsWith(".brep"));
  });

  // In place, the verb writes beside the body and the result then takes the body's file (#355).
  it("transform_body and heal_shape replace a body's file in place", async () => {
    const manifest = JSON.parse(readFileSync(join(SCENE_DIR, "manifest.json"), "utf-8"));
    const path = join(SCENE_DIR, manifest.bodies.find((b) => b.id === "cyl2").file);
    const before = readFileSync(path);
    const moved = trailingJSON(await verb.transformBody("cyl2", [5, 0, 0]));
    assert.equal(moved.outputPath, path);
    assert.notDeepEqual(readFileSync(path), before);
    const healed = trailingJSON(await verb.healShape("cyl2"));
    assert.equal(healed.outputPath, path);
    assert.deepEqual(readdirSync(SCENE_DIR).filter((f) => /^\.(transform|heal)ing-/.test(f)), []);
  });

  it("check_thickness returns sample stats", async () => {
    const r = await verb.checkThickness("cyl");
    const data = parseJSON(r);
    assert.ok(typeof data.samples === "number");
    assert.ok(data.samples >= 0);
  });

  it("generate_mesh returns triangle counts", async () => {
    const r = await verb.generateMesh("cyl", undefined, undefined, undefined, false);
    const data = parseJSON(r);
    assert.ok(data.triangleCount > 0);
    assert.ok(data.vertexCount > 0);
    assert.ok(data.quality);
  });

  it("simplify_mesh decimates to a target triangle count", async () => {
    const stl = join(SCENE_DIR, "simplified.stl");
    const r = await verb.simplifyMesh("cyl", stl, { targetTriangleCount: 40 });
    const data = parseJSON(r);
    assert.ok(data.beforeTriangleCount > data.afterTriangleCount);
    assert.equal(data.afterTriangleCount, 40);
    assert.ok(data.qualityDelta);
    assert.ok(typeof data.qualityDelta.hausdorffDistance === "number");
    assert.ok(existsSync(stl));
    assert.ok(statSync(stl).size > 0);
  });

  it("apply_feature applies a fillet to all edges (in-place)", async () => {
    const r = await api.applyFeature("cyl", { kind: "fillet", id: "f1", radius: 0.5 });
    const text = r.content[0].text;
    assert.match(text, /Applied feature/);
    // The reconstruct verb returns shape: <path>, fulfilled: [...], skipped: [...]
    const data = trailingJSON(r);
    assert.ok(data.shape, "reconstruct should produce a shape path");
    assert.ok(Array.isArray(data.fulfilled));
    assert.ok(data.fulfilled.includes("f1"), `f1 should be fulfilled, got: ${JSON.stringify(data.fulfilled)}`);
  });

  // What the real reconstruct skips is refused, and the body is left as it was (#351).
  it("apply_feature refuses what it cannot apply, and writes nothing", async () => {
    const path = join(SCENE_DIR, "body-0.brep");
    const before = readFileSync(path);
    const unknown = await api.applyFeature("cyl", { kind: "drill", diameter: 4 });
    assert.match(unknown.content[0].text, /^Unknown feature kind "drill"/);
    const tooBig = await api.applyFeature("cyl", { kind: "fillet", radius: 500 });
    assert.match(tooBig.content[0].text, /did not apply the fillet/);
    assert.deepEqual(readFileSync(path), before);
  });

  it("generate_drawing produces a DXF for the cylinder", async () => {
    const dxf = join(SCENE_DIR, "drawing.dxf");
    const spec = {
      sheet: { size: "a4", orientation: "landscape", projection: "third", scale: "auto" },
      views: [
        { name: "front", direction: [0, -1, 0] },
        { name: "top", direction: [0, 0, -1] },
      ],
    };
    const r = await api.generateDrawing("cyl", dxf, spec);
    const text = r.content[0].text;
    assert.match(text, /Drawing exported/);
    assert.ok(existsSync(dxf));
    assert.ok(statSync(dxf).size > 0);
    const data = trailingJSON(r);
    assert.equal(data.viewCount, 2);
  });

  it("render_preview writes a non-empty PNG", async () => {
    const png = join(SCENE_DIR, "preview.png");
    const r = await verb.renderPreview(png, undefined, { camera: "iso", width: 400, height: 300 });
    assert.match(r.content[0].text, /Rendered/);
    assert.ok(existsSync(png));
    assert.ok(statSync(png).size > 0);
  });

  it("export_scene writes a STEP file", async () => {
    const step = join(SCENE_DIR, "scene.step");
    const r = await scene.exportScene("step", step, ["cyl"]);
    assert.match(r.content[0].text, /Exported/);
    assert.ok(existsSync(step));
    assert.ok(statSync(step).size > 0);
  });

  it("inspect_assembly walks the exported STEP", async () => {
    const step = join(SCENE_DIR, "scene.step");
    const r = await verb.inspectAssembly(undefined, step);
    const data = parseJSON(r);
    assert.ok(data.root);
    assert.ok(typeof data.totalComponents === "number");
  });

  it("compare_versions sees the bodies added across the chain", async () => {
    const r = await scene.compareVersions(1);
    const text = r.content[0].text;
    // After the chain, the most recent mutation was heal_shape (added cyl_healed)
    // or mirror_or_pattern. compare_versions(since=1) compares current vs the
    // prior snapshot, so we just check the structure parses.
    const data = JSON.parse(text);
    assert.ok("added" in data);
    assert.ok("removed" in data);
  });

  it("remove_body cleans the merged body", async () => {
    const r = await scene.removeBody("merged");
    assert.match(r.content[0].text, /Removed body "merged"/);
  });

  it("clear_scene wipes everything", async () => {
    const r = await scene.clearScene(false);
    assert.match(r.content[0].text, /Cleared/);
    const finalManifest = JSON.parse(
      readFileSync(join(SCENE_DIR, "manifest.json"), "utf-8")
    );
    assert.equal(finalManifest.bodies.length, 0);
  });
});
