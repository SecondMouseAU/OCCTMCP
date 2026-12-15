/**
 * No tool writes over a file of the scene through a path its caller names (SecondMouseAU/OCCTMCP#384).
 *
 * The tools that take such a path are found by walking the registered tools, so that a new one that
 * takes an output path and does not claim it fails here. The walk reads every string a tool's input
 * schema can take, at any depth (an object, an array, a union, a `$ref`) and under any name, and every
 * one is listed below as an input path, an output path, an identifier or not a path, with the reason
 * for the last (SecondMouseAU/OCCTMCP#394). Every output is called with each file of the scene, by its
 * name and through a symlink, and must refuse it and change nothing.
 *
 * The fake "occtkit" stands in for the verbs. It logs each call, so that a refusal is shown to come
 * before any work, and makes the file it was asked for. A run that writes an export waits at a gate
 * while the gate holds a file named `hold`, so that the test can change the scene meanwhile.
 *
 * Run with:  node --test tests/unit/
 */

import { describe, it, before, after, beforeEach, afterEach } from "node:test";
import assert from "node:assert/strict";
import {
  chmodSync,
  existsSync,
  linkSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  readlinkSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, dirname, join } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";
import { useAccountHome } from "./helpers/account-home.mjs";

const FAKE_OCCTKIT_SOURCE = `#!/usr/bin/env node
const { appendFileSync, existsSync, readFileSync, writeFileSync } = require("node:fs");
const { join } = require("node:path");

const [verb, first, second] = process.argv.slice(2);
const gate = process.env.FAKE_OCCTKIT_GATE;

async function main() {
  appendFileSync(join(gate, "runs.log"), verb + "\\n");
  if (verb === "run") {
    const script = readFileSync(first, "utf-8");
    const wrote = script.match(/print\\("Wrote (.*)"\\)/);
    // The workspace's build is no export, and does not wait.
    if (!wrote) return;
    writeFileSync(join(gate, "started-" + process.pid), "");
    // A writer makes its file before it is done with it.
    writeFileSync(wrote[1], "PARTIAL");
    for (let waited = 0; existsSync(join(gate, "hold")); waited += 10) {
      if (waited > 20000) process.exit(9);
      await new Promise((done) => setTimeout(done, 10));
    }
    if (existsSync(join(gate, "fail"))) {
      process.stderr.write("Error: could not write " + wrote[1] + "\\n");
      process.exit(1);
    }
    writeFileSync(wrote[1], "EXPORTED");
    // A text glTF has a buffer file beside it, named after it.
    if (wrote[1].endsWith(".gltf")) writeFileSync(wrote[1].replace(/\.gltf$/, ".bin"), "BUFFER");
    return;
  }
  if (verb === "graph-compact" || verb === "graph-dedup") {
    writeFileSync(second, verb + " of " + readFileSync(first, "utf-8"));
    process.stdout.write(JSON.stringify({ output: second }));
    return;
  }
  const request = JSON.parse(readFileSync(first, "utf-8"));
  const output = request.outputPath ?? request.output;
  writeFileSync(output, "MADE BY " + verb);
  process.stdout.write(JSON.stringify({ outputPath: output }));
}
main();
`;

/** Inputs that name a file that is read, and nothing is written to. */
const INPUTS = {
  feature_recognize: ["brep_path"],
  graph_compact: ["brep_path"],
  graph_dedup: ["brep_path"],
  graph_ml: ["brep_path"],
  graph_validate: ["brep_path"],
  import_file: ["inputPath"],
  inspect_assembly: ["inputPath"],
  read_brep: ["inputPath"],
  set_assembly_metadata: ["inputPath"],
};

/**
 * Strings that are the id of a body of the scene, or the start of one, by the name they have in every
 * tool that takes them. `outputBodyId` looks like a path to a reader of the names, and is not one.
 * A name is a leaf as the walk spells it: `bodyIds[]` is each member of the array `bodyIds`.
 */
const IDENTIFIER_NAMES = [
  "bodyId",
  "bodyIds[]",
  "aBodyId",
  "bBodyId",
  "fromBodyId",
  "toBodyId",
  "newBodyId",
  "outputBodyId",
];

/** Identifiers that only one tool has, or that are not an id of a body as such. */
const IDENTIFIERS = {
  import_file: ["idPrefix"],
  mirror_or_pattern: ["outputBodyIdPrefix"],
};

/**
 * Strings that are neither a path nor an id, with why: an enum or a value of a fixed format is not
 * one (the walk passes those over on its own), and the rest is said here. A value that a tool takes
 * of any shape, which the schema does not describe, is `leaf{}`; the reason says what the tool reads
 * of it.
 */
const NOT_PATHS = {
  apply_feature: {
    "feature{}": "the fields of a feature: numbers, points, and the ids of other features (`hole_ref`, `left`)",
  },
  execute_script: {
    code: "Swift source, which a script may write files from; no tool reads it as a file name",
    description: "a short label of what the script makes",
  },
  generate_drawing: {
    "spec{}": "a DrawingSpec; its two paths, `shape` and `output`, are set by the tool over what the caller gave",
  },
  measure_distance: {
    fromRef: "a reference to a face, edge, vertex or point of a body, such as `face[2]` or `point:x,y,z`",
    toRef: "a reference to a face, edge, vertex or point of a body, such as `face[2]` or `point:x,y,z`",
  },
  mirror_or_pattern: {
    "params.plane": "the name of a plane, 'xy', 'yz' or 'zx'",
    "params{}": "the numbers and vectors of the pattern",
  },
  query_topology: {
    "filter{}": "what a face, edge or vertex is compared with: a type, an area, a length",
  },
  read_brep: {
    color: "a colour, '#rrggbb'",
  },
  render_preview: {
    "options.background": "a colour",
  },
  set_appearance: {
    name: "a display name",
  },
  set_assembly_metadata: {
    "metadata.title": "text stored in the file",
    "metadata.drawnBy": "text stored in the file",
    "metadata.material": "text stored in the file",
    "metadata.revision": "text stored in the file",
    "metadata.partNumber": "text stored in the file",
    "metadata.customAttrs{}": "text stored in the file",
  },
};

/**
 * Inputs that name a file the tool writes. `args` makes a call with `path` as that input and no
 * other fault; `ext` is an extension the call needs, and then only a link with it is tried;
 * `editsBody` is for a tool that replaces a body's file as an in-place edit does, which is no
 * overwrite; `makesDirectory` is for a tool that makes the directory of a path that is not there.
 */
const OUTPUTS = {
  export_scene: {
    property: "outputPath",
    args: (path) => ({ format: "brep", outputPath: path }),
    makesDirectory: true,
  },
  generate_drawing: {
    property: "outputPath",
    args: (path) => ({ bodyId: "alpha", outputPath: path, spec: {} }),
  },
  generate_mesh: {
    property: "outputPath",
    args: (path) => ({ bodyId: "alpha", outputPath: path }),
    makesDirectory: true,
  },
  graph_compact: {
    property: "output_path",
    args: (path) => ({ brep_path: join(scene, "beta.brep"), output_path: path }),
    editsBody: true,
  },
  graph_dedup: {
    property: "output_path",
    args: (path) => ({ brep_path: join(scene, "beta.brep"), output_path: path }),
    editsBody: true,
  },
  render_preview: {
    property: "outputPath",
    args: (path) => ({ outputPath: path }),
    makesDirectory: true,
  },
  set_assembly_metadata: {
    property: "outputPath",
    args: (path) => ({ inputPath: join(scene, "beta.brep"), outputPath: path, metadata: {} }),
    makesDirectory: true,
  },
  simplify_mesh: {
    property: "outputPath",
    args: (path) => ({ bodyId: "alpha", outputPath: path, targetReduction: 0.5 }),
    ext: ".stl",
    makesDirectory: true,
  },
};

let root;
let gate;
let scene;
let originalPath;
let originalOutputDir;
let restoreAccountHome;
let server;
let catalog;
let sceneTools;
let manifestStore;

const text = (r) => r.content[0].text;
const manifestFile = () => join(scene, "manifest.json");
const manifest = () => JSON.parse(readFileSync(manifestFile(), "utf-8"));
const file = (name) => join(scene, name);
const runs = () =>
  existsSync(join(gate, "runs.log")) ? readFileSync(join(gate, "runs.log"), "utf-8").split("\n").filter(Boolean) : [];
const call = async (name, args) => text(await server._registeredTools[name].handler(args, {}));
/** A change made by something that is not this server. */
function edit(change) {
  const m = manifest();
  change(m);
  writeFileSync(manifestFile(), JSON.stringify(m));
}

async function until(condition, what) {
  for (let waited = 0; !condition(); waited += 10) {
    if (waited > 10_000) throw new Error(`timed out waiting for ${what}`);
    await sleep(10);
  }
}

/** Every file under `dir`, with its contents, so that a change anywhere shows. */
function snapshot(dir = scene, found = {}) {
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const path = join(dir, entry.name);
    if (entry.isDirectory()) snapshot(path, found);
    else if (entry.isSymbolicLink()) found[path] = `-> ${readlinkSync(path)}`;
    else found[path] = readFileSync(path, "utf-8");
  }
  return found;
}

before(async () => {
  originalPath = process.env.PATH;
  originalOutputDir = process.env.OCCTMCP_OUTPUT_DIR;
  root = mkdtempSync(join(tmpdir(), "occtmcp-caller-output-"));
  restoreAccountHome = useAccountHome(root); // where the lock around `occtkit run` goes
  const bin = join(root, "bin");
  mkdirSync(bin);
  writeFileSync(join(bin, "occtkit"), FAKE_OCCTKIT_SOURCE);
  chmodSync(join(bin, "occtkit"), 0o755);
  process.env.PATH = bin + delimiter + originalPath;
  const { createServer } = await import("../../dist/index.js");
  server = createServer();
  catalog = JSON.parse(text(await server._registeredTools.get_api_reference.handler({ category: "mcp_tools" }, {})));
  sceneTools = await import("../../dist/scene-tools.js");
  manifestStore = await import("../../dist/manifest-store.js");
});

beforeEach(() => {
  scene = mkdtempSync(join(root, "scene-"));
  gate = mkdtempSync(join(root, "gate-"));
  const bodies = ["alpha", "beta"].map((id) => ({ id, file: `${id}.brep`, format: "brep" }));
  bodies.push({ id: "mesh", file: "mesh.stl", format: "stl" });
  for (const b of bodies) writeFileSync(file(b.file), b.id.toUpperCase());
  writeFileSync(file("graph-0.json"), "GRAPH");
  writeFileSync(file("graph-0.sqlite"), "GRAPH-SQLITE");
  writeFileSync(
    manifestFile(),
    JSON.stringify({
      version: 1,
      timestamp: "t",
      bodies,
      graphs: [{ id: "g", file: "graph-0.json" }],
    }),
  );
  process.env.OCCTMCP_OUTPUT_DIR = scene;
  process.env.FAKE_OCCTKIT_GATE = gate;
  sceneTools.clearHistory();
});

afterEach(() => {
  for (const dir of [scene, gate]) rmSync(dir, { recursive: true, force: true });
});

after(() => {
  restoreAccountHome();
  process.env.PATH = originalPath;
  delete process.env.FAKE_OCCTKIT_GATE;
  if (originalOutputDir === undefined) delete process.env.OCCTMCP_OUTPUT_DIR;
  else process.env.OCCTMCP_OUTPUT_DIR = originalOutputDir;
  rmSync(root, { recursive: true, force: true });
});

/** The files of the scene that a write must not land on, by name. */
const SIDECARS = [
  "manifest.json",
  "manifest.lock",
  "annotations.json",
  "annotations.lock",
  "zones.json",
  "zones.lock",
  "provenance.json",
  "provenance.lock",
  "selection.json",
  "host.lock",
  "host.json",
];

/** The scene with every file there is to protect in it. */
function fillScene() {
  for (const name of SIDECARS) if (name !== "manifest.json") writeFileSync(file(name), `SIDECAR ${name}`);
  mkdirSync(file("highlight_requests"));
  writeFileSync(file("highlight_requests/request.json"), "REQUEST");
}

/** String formats that fix what a value is, so that it is no path. */
const FIXED_FORMATS = new Set(["date", "date-time", "time", "duration", "email", "uuid", "ipv4", "ipv6", "hostname"]);

/**
 * Every string that `schema` can take, at any depth and under any name, as `[leaf, schema]`.
 *
 * A leaf is spelled as a path into the input: `a.b` for the member `b` of `a`, `a[]` for each item
 * of the array `a`, `a{}` for the value of any other member of `a`. A union (`anyOf`, `oneOf`,
 * `allOf`) or a `$ref` adds nothing to it. A value the schema does not describe at all can be a
 * string, so it is a leaf too, and so is a member of an object that does not say it takes no other
 * and an item of an array that does not say what it holds. An enum, a constant or a value of a fixed
 * format is not one.
 */
function stringLeaves(root) {
  const found = new Map();
  const isAnything = (s) =>
    [
      "type", "enum", "const", "$ref", "anyOf", "oneOf", "allOf", "properties", "items", "prefixItems", "patternProperties",
      "additionalProperties", "unevaluatedProperties", "dependentSchemas", "additionalItems", "unevaluatedItems", "contains", "not", "if",
    ].every((key) => s[key] === undefined);
  const resolve = (ref) =>
    ref
      .replace(/^#\/?/, "")
      .split("/")
      .filter(Boolean)
      // RFC 6901: the fragment is percent-decoded, then `~1` is `/` and `~0` is `~`.
      .reduce((schema, key) => schema?.[decodeURIComponent(key).replaceAll("~1", "/").replaceAll("~0", "~")], root);
  const visit = (schema, path, refs) => {
    if (schema === false) return;
    if (schema === true || (typeof schema === "object" && schema !== null && isAnything(schema))) {
      found.set(path, schema === true ? {} : schema);
      return;
    }
    if (typeof schema !== "object" || schema === null) return;
    if (typeof schema.$ref === "string" && !refs.includes(schema.$ref)) visit(resolve(schema.$ref), path, [...refs, schema.$ref]);
    for (const key of ["anyOf", "oneOf", "allOf"]) for (const branch of schema[key] ?? []) visit(branch, path, refs);
    for (const key of ["if", "then", "else"]) if (schema[key] !== undefined) visit(schema[key], path, refs);
    const isString = [].concat(schema.type ?? []).includes("string");
    const isObject = [].concat(schema.type ?? []).includes("object");
    if (isString && schema.enum === undefined && schema.const === undefined && !FIXED_FORMATS.has(schema.format)) {
      found.set(path, schema);
    }
    for (const [name, member] of Object.entries(schema.properties ?? {})) visit(member, path ? `${path}.${name}` : name, refs);
    for (const member of Object.values(schema.patternProperties ?? {})) visit(member, `${path}{}`, refs);
    // Another member of the object takes what `additionalProperties` says, or anything if it is not
    // said: a schema that lists members, or says it is an object, and does not close it.
    if (schema.additionalProperties !== false && (isObject || schema.properties !== undefined || schema.additionalProperties !== undefined)) {
      visit(schema.additionalProperties ?? true, `${path}{}`, refs);
    }
    // What an object holds that the keywords above did not name takes `unevaluatedProperties`.
    if (schema.unevaluatedProperties !== undefined && schema.unevaluatedProperties !== false) {
      visit(schema.unevaluatedProperties, `${path}{}`, refs);
    }
    for (const member of Object.values(schema.dependentSchemas ?? {})) visit(member, path, refs);
    for (const member of Array.isArray(schema.items) ? schema.items : [schema.items]) {
      if (member !== undefined) visit(member, `${path}[]`, refs);
    }
    for (const member of schema.prefixItems ?? []) visit(member, `${path}[]`, refs);
    for (const key of ["additionalItems", "unevaluatedItems", "contains"]) {
      if (schema[key] !== undefined) visit(schema[key], `${path}[]`, refs);
    }
    // An array that does not say what it holds holds anything.
    const isArray = [].concat(schema.type ?? []).includes("array");
    if (isArray && schema.items === undefined && schema.prefixItems === undefined && schema.contains === undefined) {
      visit(true, `${path}[]`, refs);
    }
  };
  visit(root, "", []);
  return found;
}

/** The leaves of `tool`: `leaf -> schema`. */
const leavesOf = (tool) => stringLeaves(tool.inputSchema);

/**
 * How a leaf of a tool is listed, undefined when it is not. A string that could name a file has to be
 * listed as one thing or another, so that a tool cannot take a new one unseen.
 */
function listedAs(tool, leaf) {
  if (INPUTS[tool]?.includes(leaf)) return "an input path";
  if (OUTPUTS[tool]?.property === leaf) return "an output path";
  if (IDENTIFIER_NAMES.includes(leaf) || IDENTIFIERS[tool]?.includes(leaf)) return "an identifier";
  if (NOT_PATHS[tool]?.[leaf] !== undefined) return "not a path";
  return undefined;
}

/** `tool.leaf` of every string of `tools` that is not listed. */
const unlisted = (tools) =>
  tools.flatMap((tool) => [...leavesOf(tool).keys()].filter((leaf) => listedAs(tool.name, leaf) === undefined).map((leaf) => `${tool.name}.${leaf}`));

describe("the tools that take a path (SecondMouseAU/OCCTMCP#384, #394)", () => {
  it("is every string of every tool, each listed as an input path, an output path, an identifier or not a path", () => {
    assert.deepEqual(
      unlisted(catalog.tools),
      [],
      "an input that names a file the tool writes goes through claimOutput (src/caller-output.ts) " +
        "and is listed in OUTPUTS here; one that is only read is listed in INPUTS; an id is in " +
        "IDENTIFIER_NAMES or IDENTIFIERS; anything else is in NOT_PATHS with the reason it is no file",
    );
  });

  it("reads the strings of the real catalog at every depth", () => {
    const seen = catalog.tools.flatMap((tool) => [...leavesOf(tool).keys()].map((leaf) => `${tool.name}.${leaf}`));
    // One of each way a string can sit in a schema: top level, an array, an object, a value of any
    // member, and a value the schema does not describe.
    for (const expected of [
      "export_scene.outputPath",
      "export_scene.bodyIds[]",
      "render_preview.options.background",
      "set_assembly_metadata.metadata.title",
      "set_assembly_metadata.metadata.customAttrs{}",
      "generate_drawing.spec{}",
    ]) {
      assert.ok(seen.includes(expected), `the walk did not find ${expected}`);
    }
  });

  describe("sees a string that a tool could take as a path", () => {
    const tool = (name) => structuredClone(catalog.tools.find((t) => t.name === name));
    /** An object that takes the members it names and no other. */
    const object = (properties) => ({ type: "object", properties, additionalProperties: false });
    /** `export_scene` with `members` added to its input. */
    const withInput = (members, name = "export_scene") => {
      const copy = tool(name);
      Object.assign(copy.inputSchema.properties, members);
      return copy;
    };

    it("under a name nothing about a file", () => {
      assert.deepEqual(unlisted([withInput({ blob: { type: "string" } })]), ["export_scene.blob"]);
    });

    it("in an array of objects", () => {
      const extras = { type: "array", items: object({ where: { type: "string" } }) };
      assert.deepEqual(unlisted([withInput({ extras })]), ["export_scene.extras[].where"]);
    });

    it("in an object inside an object", () => {
      const extras = object({ inner: object({ x: { type: "string" } }) });
      assert.deepEqual(unlisted([withInput({ extras })]), ["export_scene.extras.inner.x"]);
    });

    it("in an array of arrays of strings", () => {
      const extras = { type: "array", items: { type: "array", items: { type: "string" } } };
      assert.deepEqual(unlisted([withInput({ extras })]), ["export_scene.extras[][]"]);
    });

    it("in a branch of anyOf, oneOf or allOf", () => {
      for (const union of ["anyOf", "oneOf", "allOf"]) {
        const extras = { [union]: [{ type: "number" }, object({ where: { type: "string" } })] };
        assert.deepEqual(unlisted([withInput({ extras })]), ["export_scene.extras.where"], union);
      }
    });

    it("behind a $ref, and in a $ref that refers to itself", () => {
      const copy = withInput({ extras: { $ref: "#/$defs/node" } });
      copy.inputSchema.$defs = {
        node: object({ label: { type: "string" }, next: { $ref: "#/$defs/node" } }),
      };
      assert.deepEqual(unlisted([copy]), ["export_scene.extras.label"]);
    });

    it("behind a $ref to a name that holds a slash or a tilde (RFC 6901)", () => {
      const copy = withInput({ extras: { $ref: "#/$defs/a~1b~0c" } });
      copy.inputSchema.$defs = { "a/b~c": object({ label: { type: "string" } }) };
      assert.deepEqual(unlisted([copy]), ["export_scene.extras.label"]);
    });

    it("as the value of an object whose members are not named", () => {
      const byName = { type: "object", additionalProperties: { type: "string" } };
      assert.deepEqual(unlisted([withInput({ byName })]), ["export_scene.byName{}"]);
    });

    it("as a value the schema does not describe", () => {
      assert.deepEqual(unlisted([withInput({ anything: {} })]), ["export_scene.anything"]);
      assert.deepEqual(unlisted([withInput({ free: { type: "object", properties: {}, additionalProperties: {} } })]), [
        "export_scene.free{}",
      ]);
      // An object that says nothing of its other members takes anything in them.
      assert.deepEqual(unlisted([withInput({ open: { type: "object", properties: {} } })]), ["export_scene.open{}"]);
      assert.deepEqual(unlisted([withInput({ bare: { type: "object" } })]), ["export_scene.bare{}"]);
    });

    it("in an array that does not say what it holds", () => {
      assert.deepEqual(unlisted([withInput({ paths: { type: "array" } })]), ["export_scene.paths[]"]);
    });

    it("by each keyword that says what a member, an item or an other value is", () => {
      const string = { type: "string" };
      const members = {
        patternProperties: { type: "object", patternProperties: { "^x": string }, additionalProperties: false },
        prefixItems: { type: "array", prefixItems: [string, { type: "number" }], items: false },
        tupleItems: { type: "array", items: [string, { type: "number" }] },
        contains: { type: "array", items: { type: "number" }, contains: string },
        additionalItems: { type: "array", items: [{ type: "number" }], additionalItems: string },
        unevaluatedItems: { type: "array", prefixItems: [{ type: "number" }], items: false, unevaluatedItems: string },
        unevaluatedProperties: { type: "object", properties: {}, additionalProperties: false, unevaluatedProperties: string },
        dependentSchemas: { type: "object", properties: {}, additionalProperties: false, dependentSchemas: { a: object({ where: string }) } },
        branches: { if: { const: "x" }, then: object({ yes: string }), else: object({ no: string }) },
      };
      assert.deepEqual(unlisted([withInput(members)]).sort(), [
        "export_scene.additionalItems[]",
        "export_scene.branches.no",
        "export_scene.branches.yes",
        "export_scene.contains[]",
        "export_scene.dependentSchemas.where",
        "export_scene.patternProperties{}",
        "export_scene.prefixItems[]",
        "export_scene.tupleItems[]",
        "export_scene.unevaluatedItems[]",
        "export_scene.unevaluatedProperties{}",
      ]);
    });

    it("as a string that may also be null", () => {
      assert.deepEqual(unlisted([withInput({ maybe: { type: ["string", "null"] } })]), ["export_scene.maybe"]);
    });

    it("but not in an enum, a constant, a number or an object that takes no other member", () => {
      const fixed = {
        mode: { type: "string", enum: ["a", "b"] },
        always: { const: "x" },
        count: { type: "integer" },
        when: { type: "string", format: "date-time" },
        shut: object({}),
      };
      assert.deepEqual(unlisted([withInput(fixed)]), []);
    });

    it("also in a tool that is not in the catalog", () => {
      const made = { name: "made_up", inputSchema: object({ target: { type: "string" } }) };
      assert.deepEqual(unlisted([made]), ["made_up.target"]);
    });
  });

  it("lists each string once, and only strings that the tools have", () => {
    const leaves = (name) => leavesOf(catalog.tools.find((t) => t.name === name) ?? { name, inputSchema: {} });
    const listed = [];
    for (const [table, rows] of [
      ["INPUTS", INPUTS],
      ["IDENTIFIERS", IDENTIFIERS],
      ["NOT_PATHS", Object.fromEntries(Object.entries(NOT_PATHS).map(([k, v]) => [k, Object.keys(v)]))],
      ["OUTPUTS", Object.fromEntries(Object.entries(OUTPUTS).map(([k, v]) => [k, [v.property]]))],
    ]) {
      for (const [name, list] of Object.entries(rows)) {
        for (const leaf of list) {
          assert.ok(leaves(name).has(leaf), `${table}: ${name} has no string ${leaf}`);
          listed.push(`${name}.${leaf}`);
        }
      }
    }
    assert.deepEqual(
      listed.filter((entry, i) => listed.indexOf(entry) !== i),
      [],
      "a string is listed as more than one thing",
    );
    for (const leaf of IDENTIFIER_NAMES) {
      assert.ok(
        catalog.tools.some((t) => leavesOf(t).has(leaf)),
        `IDENTIFIER_NAMES: no tool has a string ${leaf}`,
      );
    }
    const doubled = catalog.tools.flatMap((t) => (IDENTIFIERS[t.name] ?? []).filter((leaf) => IDENTIFIER_NAMES.includes(leaf)).map((leaf) => `${t.name}.${leaf}`));
    assert.deepEqual(doubled, [], "IDENTIFIERS repeats a name that IDENTIFIER_NAMES has");
  });

  it("gives every string that is not a path a reason", () => {
    for (const [name, leaves] of Object.entries(NOT_PATHS)) {
      for (const [leaf, reason] of Object.entries(leaves)) {
        assert.ok(typeof reason === "string" && reason.trim() !== "", `${name}.${leaf} has no reason`);
      }
    }
  });

  for (const [tool, row] of Object.entries(OUTPUTS)) {
    describe(tool, () => {
      /** The paths a call is made with for `target`: its name, and a symlink to it. */
      function pathsTo(target) {
        const ext = row.ext ?? "";
        const link = join(root, `link-${tool}-${Math.random().toString(36).slice(2)}${ext}`);
        symlinkSync(target, link);
        return [...(row.ext ? [] : [target]), link];
      }

      const targets = () => [
        ...SIDECARS.map((name) => file(name)),
        file("highlight_requests/request.json"),
        file("graph-0.json"),
        file("graph-0.sqlite"),
        ...(row.editsBody ? [] : [file("alpha.brep"), file("mesh.stl")]),
      ];

      it("refuses each file of the scene, by name and through a symlink, and changes nothing", async () => {
        fillScene();
        const before = snapshot();
        for (const target of targets()) {
          for (const path of pathsTo(target)) {
            const reply = await call(tool, row.args(path));
            assert.match(reply, /Nothing was written/, `${target} through ${path}: ${reply}`);
            assert.match(reply, /never writes over a file of the scene/, reply);
            assert.deepEqual(snapshot(), before, `${path} changed the scene`);
            assert.deepEqual(runs(), [], `${path}: work was done before the refusal`);
          }
        }
      });

      it("never writes into a second name of a file of the scene", async () => {
        fillScene();
        const before = snapshot();
        const hard = join(root, `hard-${tool}${row.ext ?? ""}`);
        linkSync(file("annotations.json"), hard);
        try {
          const reply = await call(tool, row.args(hard));
          // A tool that replaces a body's file as an edit renames over the name it is given, which
          // leaves the other names of the file as they were; any other tool refuses the name.
          if (!row.editsBody) assert.match(reply, /Nothing was written/, reply);
          assert.deepEqual(snapshot(), before);
          assert.equal(readFileSync(file("annotations.json"), "utf-8"), "SIDECAR annotations.json");
        } finally {
          rmSync(hard, { force: true });
        }
      });

      if (!row.makesDirectory) {
        it("refuses a path whose directory is not there, and makes none", async () => {
          const out = join(root, "no-such-directory", `out${row.ext ?? ".out"}`);
          const reply = await call(tool, row.args(out));
          assert.match(reply, /does not exist\. Nothing was written\./, reply);
          assert.ok(!reply.includes(".partial"), reply);
          assert.equal(existsSync(join(root, "no-such-directory")), false);
          assert.deepEqual(runs(), [], "work was done before the refusal");
        });
      }

      it("writes a file of the scene directory that is none of the scene's", async () => {
        const out = file(`made${row.ext ?? ".out"}`);
        const reply = await call(tool, row.args(out));
        assert.doesNotMatch(reply, /Nothing was written/, reply);
        assert.ok(existsSync(out), `${out} was not written: ${reply}`);
        assert.deepEqual(
          readdirSync(scene).filter((name) => name.endsWith(".partial")),
          [],
          "a file of the call's own was left behind",
        );
      });
    });
  }
});

describe("export_scene (SecondMouseAU/OCCTMCP#384)", () => {
  const gated = (call, change) => async () => {
    writeFileSync(join(gate, "hold"), "");
    const pending = call();
    await until(() => readdirSync(gate).some((name) => name.startsWith("started-")), "the export to start");
    await change();
    rmSync(join(gate, "hold"));
    return text(await pending);
  };

  it("writes the target only when the export is whole, and holds no lock while it runs", async () => {
    const out = join(root, "out.step");
    let lockWasFree = false;
    let targetWhileRunning = true;
    const reply = await gated(
      () => sceneTools.exportScene("step", out),
      async () => {
        targetWhileRunning = existsSync(out);
        // Another writer is not made to wait for a long export.
        const started = Date.now();
        await manifestStore.withSceneLock(() => {});
        lockWasFree = Date.now() - started < 2000;
      },
    )();
    assert.equal(targetWhileRunning, false, "the export was written to its target while it ran");
    assert.ok(lockWasFree, "another writer waited for the export");
    assert.match(reply, /^Exported 3 bodies/);
    assert.equal(readFileSync(out, "utf-8"), "EXPORTED");
  });

  it("is refused when its path becomes a body's file while the export runs", async () => {
    const out = file("made.step");
    const reply = await gated(
      () => sceneTools.exportScene("step", out),
      () => {
        writeFileSync(out, "THEIRS");
        edit((m) => m.bodies.push({ id: "made", file: "made.step", format: "step" }));
      },
    )();
    assert.equal(
      reply,
      `${out} became the file of body "made" while the tool ran. Nothing was written: run it again.`,
    );
    assert.equal(readFileSync(out, "utf-8"), "THEIRS");
    assert.deepEqual(readdirSync(scene).filter((name) => name.endsWith(".partial")), []);
  });

  it("is refused when its path becomes the manifest's through a link made while it runs", async () => {
    const out = join(root, "late.step");
    const reply = await gated(
      () => sceneTools.exportScene("step", out),
      () => symlinkSync(manifestFile(), out),
    )();
    assert.match(reply, /became manifest\.json, a file the scene keeps while the tool ran\. Nothing was written/);
    assert.equal(manifest().timestamp, "t");
    rmSync(out);
  });

  it("leaves nothing behind when the export fails", async () => {
    writeFileSync(join(gate, "fail"), "");
    const out = file("failed.step");
    const reply = await call("export_scene", { format: "step", outputPath: out });
    assert.match(reply, /^Export failed\./);
    assert.ok(reply.includes(`could not write ${out}`), reply);
    assert.ok(!reply.includes(".partial"), reply);
    assert.equal(existsSync(out), false);
    assert.deepEqual(readdirSync(scene).filter((name) => name.endsWith(".partial")), []);
  });

  it("leaves no directory it made when the export fails", async () => {
    writeFileSync(join(gate, "fail"), "");
    const out = join(root, "new-directory", "deeper", "failed.step");
    const reply = await call("export_scene", { format: "step", outputPath: out });
    assert.match(reply, /^Export failed\./);
    assert.equal(existsSync(join(root, "new-directory")), false, "a directory of the failed call was left");
  });

  it("moves the buffer file of a text glTF with it, and leaves no directory of its own", async () => {
    const out = join(root, "model.gltf");
    const reply = await call("export_scene", { format: "gltf", outputPath: out });
    assert.match(reply, /^Exported 3 bodies/);
    assert.equal(readFileSync(out, "utf-8"), "EXPORTED");
    assert.equal(readFileSync(join(root, "model.bin"), "utf-8"), "BUFFER");
    assert.deepEqual(readdirSync(root).filter((name) => name.endsWith(".partial")), []);
  });

  it("answers the unparsed manifest for a path in the scene directory, and writes nothing", async () => {
    writeFileSync(manifestFile(), "{ half");
    const reply = await call("export_scene", { format: "step", outputPath: file("out.step") });
    assert.match(reply, /^Manifest .* exists but could not be parsed .* It was not modified\.$/);
    assert.equal(existsSync(file("out.step")), false);
    assert.deepEqual(runs(), []);
  });

  it("makes the directory of a path that is not there", async () => {
    const out = join(root, "new-directory", "deeper", "out.step");
    const reply = await call("export_scene", { format: "step", outputPath: out });
    assert.match(reply, /^Exported 3 bodies/);
    assert.equal(readFileSync(out, "utf-8"), "EXPORTED");
    assert.deepEqual(readdirSync(dirname(out)), ["out.step"]);
  });
});
