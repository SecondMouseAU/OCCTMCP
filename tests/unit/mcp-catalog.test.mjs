/**
 * Unit tests for the get_api_reference(category="mcp_tools") catalog —
 * verifies that every tool registered in src/index.ts shows up with a
 * description and an introspectable JSON Schema for its input.
 *
 * Pure import-time check; no occtkit, no scene state.
 */

import { describe, it, before } from "node:test";
import assert from "node:assert/strict";

let server;
let catalog;

before(async () => {
  const { createServer } = await import("../../dist/index.js");
  server = createServer();
  const tool = server._registeredTools.get_api_reference;
  const result = await tool.handler({ category: "mcp_tools" }, {});
  catalog = JSON.parse(result.content[0].text);
});

describe("mcp_tools catalog", () => {
  it("enumerates every registered tool", () => {
    const registeredCount = Object.keys(server._registeredTools).filter(
      (k) => server._registeredTools[k].enabled
    ).length;
    assert.equal(catalog.count, registeredCount);
    assert.ok(catalog.count >= 30, `expected >= 30 tools, got ${catalog.count}`);
  });

  it("includes the core tools", () => {
    const names = catalog.tools.map((t) => t.name);
    for (const expected of [
      "execute_script",
      "get_scene",
      "get_api_reference",
      "compute_metrics",
      "transform_body",
      "boolean_op",
      "render_preview",
      "simplify_mesh",
      "inspect_assembly",
    ]) {
      assert.ok(names.includes(expected), `missing tool: ${expected}`);
    }
  });

  it("every entry has a name, description, and inputSchema", () => {
    for (const t of catalog.tools) {
      assert.ok(typeof t.name === "string" && t.name.length > 0);
      assert.ok(typeof t.description === "string" && t.description.length > 0, `tool ${t.name} missing description`);
      assert.ok(typeof t.inputSchema === "object" && t.inputSchema !== null);
    }
  });

  it("input schemas have the JSON Schema 'type' marker", () => {
    // Empty-input tools may have minimal schema; richer ones should advertise type
    const xform = catalog.tools.find((t) => t.name === "transform_body");
    assert.equal(xform.inputSchema.type, "object");
    assert.ok(xform.inputSchema.properties.bodyId);
    assert.ok(xform.inputSchema.required.includes("bodyId"));
  });

  it("tools are sorted alphabetically", () => {
    const names = catalog.tools.map((t) => t.name);
    const sorted = [...names].sort();
    assert.deepEqual(names, sorted);
  });
});

// SecondMouseAU/OCCTMCP#299: the descriptions say what unit the numbers are in, what the
// get_scene directory listing is, and what inspect_assembly does for a body id.
describe("tool descriptions (SecondMouseAU/OCCTMCP#299)", () => {
  const description = (name) => {
    const tool = catalog.tools.find((t) => t.name === name);
    assert.ok(tool, `missing tool: ${name}`);
    return tool.description;
  };

  const LENGTHS =
    "Lengths are in model units (millimetres for a body that came from STEP, which is read " +
    "at 1 mm; otherwise the unit the body was made or read in; nothing is converted or " +
    "labelled after that).";
  const LENGTHS_AREAS_VOLUMES =
    LENGTHS + " Areas are in the square of that unit and volumes in its cube.";

  it("the measuring tools state the unit, with the same sentence the Swift server uses", () => {
    // query_topology reports lengths and areas (SecondMouseAU/OCCTMCP#318). It is the one of the
    // four tools #318 names that the Node server has: select_topology, get_selection and
    // select_by_feature are Swift only.
    const withAreas = ["get_scene", "compute_metrics", "query_topology"];
    const lengthsOnly = [
      "measure_distance",
      "measure_deviation",
      "check_thickness",
      "analyze_clearance",
    ];
    assert.equal(withAreas.length + lengthsOnly.length, 7);
    for (const name of withAreas) {
      assert.ok(description(name).includes(LENGTHS_AREAS_VOLUMES), `${name} states no unit`);
    }
    for (const name of lengthsOnly) {
      assert.ok(description(name).includes(LENGTHS), `${name} states no unit`);
    }
    assert.ok(!LENGTHS.includes("square"), "a length sentence says nothing about areas");
  });

  it("get_api_reference says the script category is Swift only, and the enum has none", () => {
    const text = description("get_api_reference");
    assert.ok(text.includes("The Swift server also answers category=script"));
    assert.ok(text.includes("this server has no such category"));
    const tool = catalog.tools.find((t) => t.name === "get_api_reference");
    const categories = tool.inputSchema.properties.category.enum;
    assert.ok(Array.isArray(categories) && categories.includes("mcp_tools"));
    assert.ok(!categories.includes("script"), "the Node server answers no script category");
  });

  it("import_file says a STEP file is read at 1 mm", () => {
    assert.ok(
      description("import_file").includes(
        "A STEP file is read at a 1 mm target unit whatever unit it declares"
      )
    );
  });

  it("get_scene says its list is the directory's, not the scene's", () => {
    const text = description("get_scene");
    assert.ok(text.includes("output directory's contents, which are not the scene"));
    assert.ok(text.includes("only the manifest is"));
    assert.ok(text.includes("a host's own replace can leave an earlier scene's files"));
    assert.ok(text.includes("The scene has no unit of its own."));
  });

  it("inspect_assembly says the extension decides, for a bodyId too, and names no IGES", () => {
    const text = description("inspect_assembly");
    assert.ok(text.includes("the file's extension decides the answer either way"));
    assert.ok(text.includes("a bodyId reads that body's own file"));
    assert.ok(text.includes("a STEP assembly body gives the whole tree"));
    assert.ok(text.includes("pass depth to cut it"));
    assert.ok(
      text.includes(
        "import_file writes BREP bodies, so to see an imported assembly's tree pass the original STEP file as inputPath"
      )
    );
    assert.ok(!text.includes("IGES"), "occtkit inspect-assembly refuses IGES");
    assert.ok(!text.includes("degenerate"), "the old single-node claim for a bodyId is back");
    const tool = catalog.tools.find((t) => t.name === "inspect_assembly");
    assert.ok(!JSON.stringify(tool.inputSchema).includes("IGES"));
  });
});
