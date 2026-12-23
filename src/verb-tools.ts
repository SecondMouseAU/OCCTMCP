import { readFile, writeFile, unlink, rename, rm, stat } from "fs/promises";
import { copyFileSync, existsSync, mkdirSync, renameSync } from "fs";
import { join, basename, extname, dirname } from "path";
import { tmpdir } from "os";
import { randomUUID } from "crypto";
import { outputDir, manifestPath } from "./paths.js";
import { limitedExec } from "./limited-exec.js";
import { resolveOcctkit } from "./occtkit.js";
import { stripVTControlCharacters } from "util";
import { claimOutput } from "./caller-output.js";
import { derivedIdRefusal, idRefusal, oneSpelling, REPLACE_OR_ADD } from "./id-arguments.js";
import { DEFAULT_PREFIX, defaultBodyId, importedNames, nextFreeName, renamedReport, type Renaming } from "./import-ids.js";
import { currentScene, requireBody, requireFreeId, requireUnchanged, SceneRefusal, updateManifest } from "./manifest-store.js";
import { fileKey, findById, hasId, idKey, sameFile, sameId } from "./names.js";
import { leftoverNote, type Leftover } from "./scene-files.js";
import { dropSidecarRecords } from "./scene-sidecars.js";

type ToolResult = { content: Array<{ type: "text"; text: string }> };

type Body = {
  id?: string;
  file: string;
  format?: string;
  name?: string;
  color?: number[];
  roughness?: number;
  metallic?: number;
};

type Manifest = {
  version: number;
  timestamp: string;
  description?: string;
  bodies: Body[];
  graphs?: unknown[];
  metadata?: unknown;
};

function text(t: string): ToolResult {
  return { content: [{ type: "text" as const, text: t }] };
}

async function readManifest(): Promise<Manifest | null> {
  if (!existsSync(manifestPath())) return null;
  return JSON.parse(await readFile(manifestPath(), "utf-8")) as Manifest;
}

function findBody(m: Manifest, bodyId: string): Body | null {
  return findById(m.bodies, bodyId) ?? null;
}

function bodyPath(b: Body): string {
  return join(outputDir(), b.file);
}

async function runVerbJSON(
  verb: string,
  request: Record<string, unknown>,
  timeoutMs = 120_000
): Promise<{ ok: true; stdout: string } | { ok: false; error: string; stderr: string }> {
  const oc = await resolveOcctkit();
  const reqPath = join(tmpdir(), `occtmcp-${verb}-${randomUUID()}.json`);
  await writeFile(reqPath, JSON.stringify(request), "utf-8");
  try {
    const { stdout } = await limitedExec.execFile(
      oc.command,
      [...oc.baseArgs, verb, reqPath],
      { cwd: oc.cwd, timeout: timeoutMs, maxBuffer: 50 * 1024 * 1024 }
    );
    return { ok: true, stdout: stdout.trim() };
  } catch (err: unknown) {
    const e = err as { stderr?: string; message?: string };
    return { ok: false, error: e.message ?? "unknown error", stderr: (e.stderr ?? "").trim() };
  } finally {
    await unlink(reqPath).catch(() => {});
  }
}

async function runVerbArgs(
  verb: string,
  args: string[],
  timeoutMs = 120_000
): Promise<{ ok: true; stdout: string } | { ok: false; error: string; stderr: string }> {
  const oc = await resolveOcctkit();
  try {
    const { stdout } = await limitedExec.execFile(
      oc.command,
      [...oc.baseArgs, verb, ...args],
      { cwd: oc.cwd, timeout: timeoutMs, maxBuffer: 50 * 1024 * 1024 }
    );
    return { ok: true, stdout: stdout.trim() };
  } catch (err: unknown) {
    const e = err as { stderr?: string; message?: string };
    return { ok: false, error: e.message ?? "unknown error", stderr: (e.stderr ?? "").trim() };
  }
}

function passthroughResult(
  verb: string,
  r: Awaited<ReturnType<typeof runVerbJSON>>
): ToolResult {
  if (!r.ok) {
    return text(`occtkit ${verb} failed.\n\n${r.error}\n${r.stderr}`);
  }
  return text(r.stdout);
}

/** A verb's answer, naming a caller's path where the verb names the file it was told to write instead. */
function namedAt(
  r: Awaited<ReturnType<typeof runVerbJSON>>,
  claim: { staged: string; path: string }
): Awaited<ReturnType<typeof runVerbJSON>> {
  const named = (t: string) => t.replaceAll(claim.staged, claim.path);
  return r.ok ? { ...r, stdout: named(r.stdout) } : { ...r, error: named(r.error), stderr: named(r.stderr) };
}

function freshBrepPath(stem: string): string {
  return join(outputDir(), `${stem}-${randomUUID().slice(0, 8)}.brep`);
}

// ── compute_metrics ────────────────────────────────────────────────────────

export async function computeMetrics(
  bodyId: string,
  metrics?: string[]
): Promise<ToolResult> {
  const m = await readManifest();
  if (!m) return text("No scene loaded. Run execute_script first.");
  const body = findBody(m, bodyId);
  if (!body) return text(`Body not found: ${bodyId}`);

  const req: Record<string, unknown> = { inputBrep: bodyPath(body) };
  if (metrics && metrics.length > 0) req.metrics = metrics;
  return passthroughResult("metrics", await runVerbJSON("metrics", req));
}

// ── query_topology ─────────────────────────────────────────────────────────

export async function queryTopology(
  bodyId: string,
  entity: "face" | "edge" | "vertex",
  filter?: Record<string, unknown>,
  limit?: number
): Promise<ToolResult> {
  const m = await readManifest();
  if (!m) return text("No scene loaded. Run execute_script first.");
  const body = findBody(m, bodyId);
  if (!body) return text(`Body not found: ${bodyId}`);

  const req: Record<string, unknown> = { inputBrep: bodyPath(body), entity };
  if (filter) req.filter = filter;
  if (limit !== undefined) req.limit = limit;
  return passthroughResult("query-topology", await runVerbJSON("query-topology", req));
}

// ── measure_distance ───────────────────────────────────────────────────────

export async function measureDistance(
  fromBodyId: string,
  toBodyId: string,
  fromRef?: string,
  toRef?: string,
  computeContacts?: boolean
): Promise<ToolResult> {
  const m = await readManifest();
  if (!m) return text("No scene loaded. Run execute_script first.");
  const a = findBody(m, fromBodyId);
  const b = findBody(m, toBodyId);
  if (!a) return text(`Body not found: ${fromBodyId}`);
  if (!b) return text(`Body not found: ${toBodyId}`);

  const req: Record<string, unknown> = { a: bodyPath(a), b: bodyPath(b) };
  if (fromRef !== undefined) req.fromRef = fromRef;
  if (toRef !== undefined) req.toRef = toRef;
  if (computeContacts !== undefined) req.computeContacts = computeContacts;
  return passthroughResult("measure-distance", await runVerbJSON("measure-distance", req));
}

// ── measure_deviation ────────────────────────────────────────────────────────

export async function measureDeviation(
  fromBodyId: string,
  toBodyId: string,
  deflection?: number,
  maxSamples?: number
): Promise<ToolResult> {
  const m = await readManifest();
  if (!m) return text("No scene loaded. Run execute_script first.");
  const a = findBody(m, fromBodyId);
  const b = findBody(m, toBodyId);
  if (!a) return text(`Body not found: ${fromBodyId}`);
  if (!b) return text(`Body not found: ${toBodyId}`);

  const req: Record<string, unknown> = { a: bodyPath(a), b: bodyPath(b) };
  if (deflection !== undefined) req.deflection = deflection;
  if (maxSamples !== undefined) req.maxSamples = maxSamples;
  const r = await runVerbJSON("measure-deviation", req);
  if (!r.ok) return text(`occtkit measure-deviation failed.\n\n${r.error}\n${r.stderr}`);
  // occtkit reports on BREP paths, not body ids, so the ids are re-attached: the Node
  // response then matches the Swift server's measure_deviation shape.
  try {
    const parsed = JSON.parse(r.stdout) as Record<string, unknown>;
    return text(JSON.stringify({ from: fromBodyId, to: toBodyId, ...parsed }, null, 2));
  } catch {
    return text(r.stdout);
  }
}

// ── check_thickness ────────────────────────────────────────────────────────

export async function checkThickness(
  bodyId: string,
  minAcceptable?: number,
  samplingDensity?: "coarse" | "medium" | "fine"
): Promise<ToolResult> {
  const m = await readManifest();
  if (!m) return text("No scene loaded. Run execute_script first.");
  const body = findBody(m, bodyId);
  if (!body) return text(`Body not found: ${bodyId}`);

  const req: Record<string, unknown> = { inputBrep: bodyPath(body) };
  if (minAcceptable !== undefined) req.minAcceptable = minAcceptable;
  if (samplingDensity !== undefined) req.samplingDensity = samplingDensity;
  return passthroughResult("check-thickness", await runVerbJSON("check-thickness", req, 240_000));
}

// ── analyze_clearance ──────────────────────────────────────────────────────

export async function analyzeClearance(
  bodyIds: string[],
  minClearance?: number,
  computeContacts?: boolean,
  maxContacts?: number
): Promise<ToolResult> {
  if (bodyIds.length < 2) return text(`analyze_clearance needs at least 2 body ids; got ${bodyIds.length}.`);
  const m = await readManifest();
  if (!m) return text("No scene loaded. Run execute_script first.");
  const paths: string[] = [];
  for (const id of bodyIds) {
    const b = findBody(m, id);
    if (!b) return text(`Body not found: ${id}`);
    paths.push(bodyPath(b));
  }

  const req: Record<string, unknown> = { inputs: paths };
  if (minClearance !== undefined) req.minClearance = minClearance;
  if (computeContacts !== undefined) req.computeContacts = computeContacts;
  if (maxContacts !== undefined) req.maxContacts = maxContacts;
  return passthroughResult("analyze-clearance", await runVerbJSON("analyze-clearance", req));
}

// ── generate_mesh ──────────────────────────────────────────────────────────

export async function generateMesh(
  bodyId: string,
  linearDeflection?: number,
  angularDeflection?: number,
  parallel?: boolean,
  returnGeometry?: boolean,
  outputPath?: string
): Promise<ToolResult> {
  // Never over a file of the scene (#384): the verb writes to one side, and the mesh is moved into
  // place once it is written.
  const claim = outputPath === undefined ? undefined : await claimOutput("generate_mesh", "outputPath", outputPath, { createsDirectory: true });
  if (typeof claim === "string") return text(claim);
  try {
    const m = await readManifest();
    if (!m) return text("No scene loaded. Run execute_script first.");
    const body = findBody(m, bodyId);
    if (!body) return text(`Body not found: ${bodyId}`);

    const req: Record<string, unknown> = { inputBrep: bodyPath(body) };
    if (linearDeflection !== undefined) req.linearDeflection = linearDeflection;
    if (angularDeflection !== undefined) req.angularDeflection = angularDeflection;
    if (parallel !== undefined) req.parallel = parallel;
    if (returnGeometry !== undefined) req.returnGeometry = returnGeometry;
    if (claim) req.outputPath = claim.stage();
    const r = await runVerbJSON("mesh", req, 240_000);
    if (claim && r.ok) {
      const refusal = await claim.publish();
      if (refusal !== undefined) return text(refusal);
    }
    return passthroughResult("mesh", claim ? namedAt(r, claim) : r);
  } finally {
    claim?.discard();
  }
}

// ── simplify_mesh ──────────────────────────────────────────────────────────

export async function simplifyMesh(
  bodyId: string,
  outputPath: string,
  options: {
    targetTriangleCount?: number;
    targetReduction?: number;
    preserveBoundary?: boolean;
    preserveTopology?: boolean;
    maxHausdorffDistance?: number;
    linearDeflection?: number;
    angularDeflection?: number;
  }
): Promise<ToolResult> {
  if (
    options.targetTriangleCount === undefined &&
    options.targetReduction === undefined
  ) {
    return text(
      "simplify_mesh requires exactly one of targetTriangleCount or targetReduction."
    );
  }
  if (
    options.targetTriangleCount !== undefined &&
    options.targetReduction !== undefined
  ) {
    return text(
      "simplify_mesh: pass exactly one of targetTriangleCount or targetReduction, not both."
    );
  }
  const ext = outputPath.toLowerCase();
  if (!ext.endsWith(".stl") && !ext.endsWith(".obj")) {
    return text(`simplify_mesh: outputPath must end in .stl or .obj (got ${outputPath}).`);
  }

  // Never over a file of the scene (#384): the verb writes to one side, and the mesh is moved into
  // place once it is written. The staged file keeps the name, so the format still goes by it.
  const claim = await claimOutput("simplify_mesh", "outputPath", outputPath, { createsDirectory: true });
  if (typeof claim === "string") return text(claim);
  try {
    const m = await readManifest();
    if (!m) return text("No scene loaded. Run execute_script first.");
    const body = findBody(m, bodyId);
    if (!body) return text(`Body not found: ${bodyId}`);

    const req: Record<string, unknown> = {
      inputBrep: bodyPath(body),
      outputPath: claim.stage(),
      ...options,
    };
    const r = await runVerbJSON("simplify-mesh", req, 240_000);
    if (r.ok) {
      const refusal = await claim.publish();
      if (refusal !== undefined) return text(refusal);
    }
    return passthroughResult("simplify-mesh", namedAt(r, claim));
  } finally {
    claim.discard();
  }
}

// ── transform_body and heal_shape ──────────────────────────────────────────

/** A verb's report, naming `path` as what it wrote rather than the file it was staged in. */
function reportedAt(stdout: string, path: string): string {
  try {
    return JSON.stringify({ ...(JSON.parse(stdout) as object), outputPath: path }, null, 2);
  } catch {
    return stdout;
  }
}

/**
 * Runs a verb that makes one BREP from a body's, and puts the result in the scene: over the body's
 * own file when `inPlace`, else in a new file, added as `outputBodyId` when there is one.
 *
 * In place, occtkit writes to one side and the result takes the body's file only as the change is
 * made, so a refused call changes nothing (#355).
 */
async function editBody(edit: {
  verb: "transform" | "heal";
  bodyId: string;
  body: Body;
  params: Record<string, unknown>;
  inPlace: boolean;
  outputBodyId: string | undefined;
  newFileStem: string;
  timeoutMs?: number;
}): Promise<{ refused: ToolResult } | { file: string; report: string }> {
  const { verb, bodyId, body, inPlace, outputBodyId } = edit;
  const inputPath = bodyPath(body);
  const outputPath = inPlace
    ? join(outputDir(), `.${verb}ing-${randomUUID()}.brep`)
    : freshBrepPath(edit.newFileStem);
  const madeFrom = inPlace ? await readFile(inputPath).catch(() => null) : null;

  let kept = false;
  try {
    const r = await runVerbJSON(verb, { inputBrep: inputPath, outputPath, ...edit.params }, edit.timeoutMs);
    if (!r.ok) return { refused: text(`occtkit ${verb} failed.\n\n${r.error}\n${r.stderr}`) };

    const refusal = await updateManifest<Manifest>((now) => {
      if (inPlace) {
        requireUnchanged(now, bodyId, body.file, madeFrom);
        renameSync(outputPath, inputPath);
        return;
      }
      const source = requireBody(now, bodyId);
      if (!outputBodyId) return;
      requireFreeId(now, outputBodyId);
      now.bodies.push({
        id: outputBodyId,
        file: basename(outputPath),
        format: "brep",
        color: source.color,
        roughness: source.roughness,
        metallic: source.metallic,
        name: source.name,
      });
    });
    if (refusal !== undefined) return { refused: text(refusal) };
    kept = true;
    return inPlace
      ? { file: body.file, report: reportedAt(r.stdout, inputPath) }
      : { file: basename(outputPath), report: r.stdout };
  } finally {
    // What did not go into the scene is not left in its directory.
    if (!kept) await unlink(outputPath).catch(() => {});
  }
}

export async function transformBody(
  bodyId: string,
  translate?: number[],
  rotateAxisAngle?: number[],
  rotateEulerXyz?: number[],
  scale?: number,
  inPlace?: boolean,
  outputBodyId?: string
): Promise<ToolResult> {
  // The arguments are checked before the scene is read, in the Swift server's order.
  const isInPlace = inPlace ?? !outputBodyId;
  // The new body needs a name (#361).
  if (!isInPlace && !outputBodyId) {
    return text("transform_body: `outputBodyId` is required when `inPlace` is false.");
  }
  const refused = idRefusal(outputBodyId, "transform_body", "outputBodyId", REPLACE_OR_ADD);
  if (refused !== undefined) return text(refused);
  // `inPlace` replaces the source and `outputBodyId` keeps it: neither wins silently (#366).
  if (inPlace && outputBodyId) {
    return text(
      "transform_body: `inPlace: true` and `outputBodyId` do not go together. To replace the source body, " +
        "leave `outputBodyId` out. To keep it and add the result as a new body, leave `inPlace` out or send `false`."
    );
  }

  const m = await readManifest();
  if (!m) return text("No scene loaded. Run execute_script first.");
  const body = findBody(m, bodyId);
  if (!body) return text(`Body not found: ${bodyId}`);
  if (!isInPlace && outputBodyId && hasId(m.bodies, outputBodyId)) {
    return text(`Output body id "${outputBodyId}" already exists.`);
  }

  const params: Record<string, unknown> = {};
  if (translate !== undefined) params.translate = translate;
  if (rotateAxisAngle !== undefined) params.rotateAxisAngle = rotateAxisAngle;
  if (rotateEulerXyz !== undefined) params.rotateEulerXyz = rotateEulerXyz;
  if (scale !== undefined) params.scale = scale;

  const edit = await editBody({
    verb: "transform",
    bodyId,
    body,
    params,
    inPlace: isInPlace,
    outputBodyId,
    newFileStem: `xform-${outputBodyId ?? bodyId}`,
  });
  if ("refused" in edit) return edit.refused;

  return text(
    `Transformed "${bodyId}" → ${isInPlace ? `(in place) ${edit.file}` : `new body "${outputBodyId}" → ${edit.file}`}\n\n${edit.report}`
  );
}

// ── boolean_op ─────────────────────────────────────────────────────────────

export async function booleanOp(
  op: "union" | "subtract" | "intersect" | "split",
  aBodyId: string,
  bBodyId: string,
  outputBodyId?: string,
  removeInputs?: boolean
): Promise<ToolResult> {
  const refused = idRefusal(
    outputBodyId,
    "boolean_op",
    "outputBodyId",
    "Give the result an id, or leave `outputBodyId` out for `<op>-<aBodyId>-<bBodyId>`."
  );
  if (refused !== undefined) return text(refused);
  const outId = outputBodyId ?? `${op}-${aBodyId}-${bBodyId}`;
  // The id made from the two inputs' ids is held to the rule too, before the scene is read (#392).
  const unusable =
    outputBodyId === undefined
      ? derivedIdRefusal(
          outId,
          "boolean_op",
          "`outputBodyId` was left out, and the id made for the result instead, `<op>-<aBodyId>-<bBodyId>`,",
          "Give the result an id with `outputBodyId`."
        )
      : undefined;
  if (unusable !== undefined) return text(unusable);
  const m = await readManifest();
  if (!m) return text("No scene loaded. Run execute_script first.");
  const a = findBody(m, aBodyId);
  const b = findBody(m, bBodyId);
  if (!a) return text(`Body not found: ${aBodyId}`);
  if (!b) return text(`Body not found: ${bBodyId}`);

  // An input's id is free for the result only when that input is removed.
  const freed = removeInputs ? [aBodyId, bBodyId] : [];
  if (hasId(m.bodies, outId) && !freed.some((id) => sameId(id, outId))) {
    return text(`Output body id "${outId}" already exists. Pass a different outputBodyId.`);
  }

  const outputPath = freshBrepPath(outId);
  const req = { op, a: bodyPath(a), b: bodyPath(b), outputPath };
  const inputs = [
    [aBodyId, a],
    [bBodyId, b],
  ] as const;
  // Read only for inputs the call will delete.
  const madeFrom = removeInputs
    ? await Promise.all(inputs.map(([, body]) => readFile(bodyPath(body)).catch(() => null)))
    : [];

  let kept = false;
  try {
    const r = await runVerbJSON("boolean", req);
    if (!r.ok) return text(`occtkit boolean failed.\n\n${r.error}\n${r.stderr}`);

    let left: Leftover[] = [];
    const refusal = await updateManifest<Manifest>((now, drop) => {
      // Every input is checked. The result takes its appearance from the first.
      const [first] = inputs.map(([id, body], n) =>
        removeInputs ? requireUnchanged(now, id, body.file, madeFrom[n] ?? null) : requireBody(now, id)
      );
      for (const id of freed) {
        const idx = now.bodies.findIndex((x) => sameId(x.id, id));
        if (idx >= 0) drop(now.bodies.splice(idx, 1)[0]!.file);
      }
      requireFreeId(now, outId);
      now.bodies.push({
        id: outId,
        file: basename(outputPath),
        format: "brep",
        color: first!.color,
        roughness: first!.roughness,
        metallic: first!.metallic,
        name: first!.name ? `${op} ${first!.name}` : undefined,
      });
    }, { onLeft: (stayed) => (left = stayed) });
    if (refusal !== undefined) return text(refusal);
    kept = true;

    // What a removed input leaves in the sidecars goes too, by the rule of remove_body (#399), once
    // the manifest, which is the scene, has changed: a call that failed above has left the records
    // alone. An input whose id the result takes is not gone: its id names the result, as after an
    // edit in place, and its records stay. A file that cannot be changed is a warning.
    const gone = removeInputs ? [aBodyId, bBodyId].filter((id) => !sameId(id, outId)) : [];
    const warnings = gone.length > 0 ? await dropSidecarRecords(gone) : "";

    return text(
      `Boolean ${op}(${aBodyId}, ${bBodyId}) → "${outId}" (${basename(outputPath)})${removeInputs ? "; inputs removed" : ""}.${leftoverNote(left, "a removed input")}${warnings}\n\n${r.stdout}`
    );
  } finally {
    if (!kept) await unlink(outputPath).catch(() => {});
  }
}

// ── mirror_or_pattern ──────────────────────────────────────────────────────

/**
 * How many instances a pattern makes, as its arguments say: one for a mirror, `count` for a linear
 * pattern and `totalCount` for a circular one. A call that sends neither is one the verb refuses, and
 * is taken as one so that the first id is still looked at.
 */
function instanceCount(kind: "mirror" | "linear" | "circular", params: PatternParams): number {
  const asked = kind === "linear" ? params.count : kind === "circular" ? params.totalCount : 1;
  return asked !== undefined && Number.isInteger(asked) && asked >= 1 ? asked : 1;
}

/**
 * The id the scene already has among `<prefix>-0` to `<prefix>-<count - 1>`, the lowest, or undefined.
 * Looked at by the scene's ids and not by the ones to be made, which a count of a million would make
 * a loop of.
 */
function takenInstance(scene: Manifest, prefix: string, count: number): string | undefined {
  const stem = `${idKey(prefix)}-`;
  let lowest: number | undefined;
  for (const body of scene.bodies) {
    const key = body.id === undefined ? "" : idKey(body.id);
    const number = key.startsWith(stem) ? key.slice(stem.length) : "";
    if (!/^(0|[1-9][0-9]*)$/.test(number) || Number(number) >= count) continue;
    if (lowest === undefined || Number(number) < lowest) lowest = Number(number);
  }
  return lowest === undefined ? undefined : `${prefix}-${lowest}`;
}

type PatternParams = {
  plane?: string;
  planeOrigin?: number[];
  planeNormal?: number[];
  direction?: number[];
  spacing?: number;
  count?: number;
  axisOrigin?: number[];
  axisDirection?: number[];
  totalCount?: number;
  totalAngle?: number;
};

export async function mirrorOrPattern(
  bodyId: string,
  kind: "mirror" | "linear" | "circular",
  params: PatternParams,
  outputBodyIdArgument?: string,
  outputBodyIdPrefix?: string
): Promise<ToolResult> {
  // `outputBodyIdPrefix` is this server's older name for `outputBodyId`, which the Swift server has.
  const spelled = oneSpelling(
    "mirror_or_pattern",
    "outputBodyId",
    outputBodyIdArgument,
    "outputBodyIdPrefix",
    outputBodyIdPrefix
  );
  if ("refusal" in spelled) return text(spelled.refusal);
  const outputBodyId = spelled.value;
  const refused = idRefusal(
    outputBodyId,
    "mirror_or_pattern",
    "outputBodyId",
    "Give the result an id, or leave `outputBodyId` out for `<kind>-<bodyId>`."
  );
  if (refused !== undefined) return text(refused);
  const prefix = outputBodyId ?? `${kind}-${bodyId}`;
  // The id made from the body's is held to the rule too, before the scene is read (#392).
  const unusable =
    outputBodyId === undefined
      ? derivedIdRefusal(
          prefix,
          "mirror_or_pattern",
          "`outputBodyId` was left out, and the id made for the result instead, `<kind>-<bodyId>`,",
          "Give the result an id with `outputBodyId`."
        )
      : undefined;
  if (unusable !== undefined) return text(unusable);
  const m = await readManifest();
  if (!m) return text("No scene loaded. Run execute_script first.");
  const body = findBody(m, bodyId);
  if (!body) return text(`Body not found: ${bodyId}`);

  // Instances are numbered from 0 and how many there are is in the arguments, so an id already used
  // is known before the run. All of them are checked again under the manifest lock when they are added.
  const taken = takenInstance(m, prefix, instanceCount(kind, params));
  if (taken !== undefined) {
    return text(`Output body id "${taken}" already exists. Pass a different outputBodyId.`);
  }

  const stagingDir = join(tmpdir(), `occtmcp-pattern-${randomUUID()}`);
  mkdirSync(stagingDir, { recursive: true });
  const sceneDir = outputDir();
  const made: Array<{ id: string; file: string }> = [];
  let kept = false;

  try {
    const req: Record<string, unknown> = {
      inputBrep: bodyPath(body),
      outputDir: stagingDir,
      kind,
      ...params,
    };

    const r = await runVerbJSON("pattern", req);
    if (!r.ok) return text(`occtkit pattern failed.\n\n${r.error}\n${r.stderr}`);

    let parsed: { outputPaths?: string[]; totalCount?: number };
    try {
      parsed = JSON.parse(r.stdout);
    } catch {
      return text(`Could not parse pattern output:\n\n${r.stdout}`);
    }
    const outputs = parsed.outputPaths ?? [];

    for (let i = 0; i < outputs.length; i++) {
      const stagedPath = outputs[i]!;
      const finalName = `${prefix}-${i}-${randomUUID().slice(0, 4)}.brep`;
      const finalPath = join(sceneDir, finalName);
      await rename(stagedPath, finalPath).catch(async () => {
        const data = await readFile(stagedPath);
        await writeFile(finalPath, data);
        await unlink(stagedPath).catch(() => {});
      });
      made.push({ id: `${prefix}-${i}`, file: finalName });
    }
    // All of them or, when the source has gone or one of the ids is taken, none.
    const refusal = await updateManifest<Manifest>((now) => {
      const source = requireBody(now, bodyId);
      made.forEach((instance, i) => {
        requireFreeId(now, instance.id);
        now.bodies.push({
          ...instance,
          format: "brep",
          color: source.color,
          roughness: source.roughness,
          metallic: source.metallic,
          name: source.name ? `${source.name} (${kind} ${i})` : undefined,
        });
      });
    });
    if (refusal !== undefined) return text(refusal);
    kept = true;
    const newIds = made.map((instance) => instance.id);

    return text(
      `Pattern ${kind} on "${bodyId}" → ${newIds.length} bodies: ${newIds.join(", ")}\n\n${r.stdout}`
    );
  } finally {
    // finally, not a tail call: an occtkit failure or malformed-JSON return above must
    // still remove stagingDir. rm (not unlink) since it's a directory (EPERM/EISDIR).
    await rm(stagingDir, { recursive: true, force: true }).catch(() => {});
    if (!kept) await Promise.all(made.map((b) => unlink(join(sceneDir, b.file)).catch(() => {})));
  }
}

// ── heal_shape ─────────────────────────────────────────────────────────────

export async function healShape(
  bodyId: string,
  options?: {
    tolerance?: number;
    maxTolerance?: number;
    minTolerance?: number;
    fixSmallEdges?: boolean;
    fixSmallFaces?: boolean;
    fixGaps?: boolean;
    fixSelfIntersection?: boolean;
    fixOrientation?: boolean;
    unifyDomain?: boolean;
  },
  outputBodyId?: string
): Promise<ToolResult> {
  const refused = idRefusal(outputBodyId, "heal_shape", "outputBodyId", REPLACE_OR_ADD);
  if (refused !== undefined) return text(refused);
  const m = await readManifest();
  if (!m) return text("No scene loaded. Run execute_script first.");
  const body = findBody(m, bodyId);
  if (!body) return text(`Body not found: ${bodyId}`);

  const isInPlace = !outputBodyId || sameId(outputBodyId, bodyId);
  if (!isInPlace && outputBodyId && hasId(m.bodies, outputBodyId)) {
    return text(`Output body id "${outputBodyId}" already exists.`);
  }

  const edit = await editBody({
    verb: "heal",
    bodyId,
    body,
    params: { ...(options ?? {}) },
    inPlace: isInPlace,
    outputBodyId,
    newFileStem: `heal-${outputBodyId}`,
    timeoutMs: 240_000,
  });
  if ("refused" in edit) return edit.refused;

  return text(
    `Healed "${bodyId}" → ${isInPlace ? `(in place) ${edit.file}` : `new body "${outputBodyId}"`}\n\n${edit.report}`
  );
}

/**
 * A name for a body file called `file` that no file in the scene directory has, and no body of
 * `scene` names, ignoring case as the Swift server does.
 */
function freeBodyFile(scene: Manifest, file: string): string {
  const taken =
    existsSync(join(outputDir(), file)) ||
    scene.bodies.some((b) => typeof b.file === "string" && sameFile(b.file, file));
  if (!taken) return file;
  const ext = extname(file);
  return `${basename(file, ext)}-${randomUUID().slice(0, 8)}${ext}`;
}

/** Moves a file, or copies it where the two are on different volumes. */
function moveFile(from: string, to: string): void {
  try {
    renameSync(from, to);
  } catch {
    copyFileSync(from, to);
  }
}

/**
 * What `occtkit` printed, with the colour codes OCCT's own messages carry taken out: they are for a
 * terminal, and a caller reads them as noise (#387).
 */
function plain(output: string): string {
  return stripVTControlCharacters(output);
}

/**
 * How an import names its bodies. `read_brep` keeps the id it was given, and a taken one is refused,
 * as the Swift server does. `import_file` gives what it makes the first name from `prefix` that is
 * free, as the Swift server does (#378).
 */
type Naming = { given: true } | { prefix: string };

/**
 * load-brep / import write a manifest in their --emit-manifest dir. They are pointed at a staging
 * dir, and the bodies they emit there are added to the scene as it is when the run has ended: the
 * ids and file names are checked, the files moved in and the manifest written in one change under
 * `manifest.lock` (#363).
 */
async function mergeStagedImport(
  verb: "load-brep" | "import",
  req: Record<string, unknown>,
  timeoutMs: number,
  naming: Naming
): Promise<ToolResult> {
  const staging = join(tmpdir(), `occtmcp-${verb}-${randomUUID()}`);
  mkdirSync(staging, { recursive: true });
  req.emitManifest = staging;
  const sceneDir = outputDir();
  const placed: string[] = [];
  let kept = false;

  try {
    const r = await runVerbJSON(verb, req, timeoutMs);
    if (!r.ok) return text(plain(`occtkit ${verb} failed.\n\n${r.error}\n${r.stderr}`));
    const stdout = plain(r.stdout);

    const stagedManifestPath = join(staging, "manifest.json");
    if (!existsSync(stagedManifestPath)) {
      return text(`${verb} did not emit a manifest at ${stagedManifestPath}.\n\n${stdout}`);
    }
    const staged = JSON.parse(await readFile(stagedManifestPath, "utf-8")) as Manifest;

    const importedIds: string[] = [];
    let rename: Renaming = (id) => id;
    const refusal = await updateManifest<Manifest>(
      (now) => {
        // As the scene is before this import adds to it, so a name is the same each time it is asked.
        const sceneIds = new Set(now.bodies.flatMap((b) => (b.id ? [b.id] : [])));
        const sceneKeys = new Set([...sceneIds].map(idKey));
        const sceneFiles = new Set(
          now.bodies.flatMap((b) => (typeof b.file === "string" ? [fileKey(b.file)] : []))
        );
        // A name is taken by a body's id and by a body's file, as `SceneBodies.add` has it. Ids that are
        // canonically equal are one id, and so are the names of one file (#392).
        const isTaken = (name: string) => sceneKeys.has(idKey(name)) || sceneFiles.has(fileKey(`${name}.brep`));
        if ("prefix" in naming) {
          const stagedIds = staged.bodies.flatMap((b) => (b.id ? [b.id] : []));
          rename =
            verb === "import"
              ? importedNames(isTaken, sceneIds, naming.prefix, stagedIds, stdout)
              : nextFreeName(isTaken);
        }
        for (const sb of staged.bodies) {
          const id = sb.id && rename(sb.id);
          if (id && "given" in naming && sceneKeys.has(idKey(id))) {
            throw new SceneRefusal(`Body id "${id}" already exists. Pass a different bodyId.`);
          }
          if (id) requireFreeId(now, id);
          // A renumbered body's file is named for the id it got.
          const file = freeBodyFile(now, id === sb.id ? sb.file : `${id}${extname(sb.file)}`);
          // Listed before the move, so that a copy that fails part way is removed too.
          placed.push(join(sceneDir, file));
          moveFile(join(staging, sb.file), join(sceneDir, file));
          now.bodies.push({ ...sb, id, file });
          if (id) importedIds.push(id);
        }
      },
      { newScene: () => ({ version: 1, timestamp: "", bodies: [] }) }
    );
    if (refusal !== undefined) return text(refusal);
    kept = true;

    return text(`Imported ${importedIds.length} bodies via ${verb}: ${importedIds.join(", ")}.\n\n${renamedReport(stdout, rename)}`);
  } finally {
    // finally, not a tail call: an occtkit failure or missing-manifest return above
    // must still remove the whole staging dir, not just the manifest file inside it.
    await rm(staging, { recursive: true, force: true }).catch(() => {});
    if (!kept) await Promise.all(placed.map((path) => unlink(path).catch(() => {})));
  }
}

// ── read_brep ──────────────────────────────────────────────────────────────

export async function readBrep(
  inputPath: string,
  bodyId?: string,
  color?: string,
  allowInvalid?: boolean
): Promise<ToolResult> {
  const refused = idRefusal(bodyId, "read_brep", "bodyId", "Give the body an id, or leave `bodyId` out.");
  if (refused !== undefined) return text(refused);
  if (!existsSync(inputPath)) return text(`BREP file not found: ${inputPath}`);
  // The id the Swift server gives: the file's name without its extension. One made from a file's name
  // is held to the same rule as one that was sent, before the verb runs (#382).
  const id = bodyId ?? defaultBodyId(inputPath);
  const unusable =
    bodyId === undefined
      ? derivedIdRefusal(
          id,
          "read_brep",
          "`bodyId` was left out, and the id made for the body instead, the file's name without its extension,",
          "Give the body an id with `bodyId`."
        )
      : undefined;
  if (unusable !== undefined) return text(unusable);
  // An id the scene has is found before the verb runs, as the Swift server does. It is decided again
  // under the manifest lock when the body is added (#392).
  const now = await currentScene<Manifest>();
  if ("refusal" in now) return text(now.refusal);
  if (hasId(now.scene?.bodies ?? [], id)) {
    return text(`Body id "${id}" already exists. Pass a different bodyId.`);
  }
  const req: Record<string, unknown> = { inputBrep: inputPath, id };
  if (color !== undefined) req.color = color;
  if (allowInvalid !== undefined) req.allowInvalid = allowInvalid;
  return mergeStagedImport("load-brep", req, 60_000, { given: true });
}

// ── import_file ────────────────────────────────────────────────────────────

export async function importFile(
  inputPath: string,
  format?: "auto" | "step" | "iges" | "stl" | "obj" | "brep",
  idPrefix?: string,
  preserveAssembly?: boolean,
  healOnImport?: boolean,
  allowInvalid?: boolean
): Promise<ToolResult> {
  const refused = idRefusal(idPrefix, "import_file", "idPrefix", "Give a prefix, or leave `idPrefix` out.");
  if (refused !== undefined) return text(refused);
  if (!existsSync(inputPath)) return text(`File not found: ${inputPath}`);

  // occtkit's `import` verb only handles STEP / IGES / STL / OBJ; BREP has its
  // own `load-brep` verb. Route BREP (explicit format or .brep/.brp extension)
  // there so import_file is a single entry point for all of them.
  const ext = extname(inputPath).slice(1).toLowerCase();
  const isAutoFormat = format === undefined || format === "auto";
  const isBrep = format === "brep" || (isAutoFormat && (ext === "brep" || ext === "brp"));
  const prefix = idPrefix ?? DEFAULT_PREFIX;
  if (isBrep) {
    const brepReq: Record<string, unknown> = { inputBrep: inputPath, id: prefix };
    if (allowInvalid !== undefined) brepReq.allowInvalid = allowInvalid;
    return mergeStagedImport("load-brep", brepReq, 60_000, { prefix });
  }

  const req: Record<string, unknown> = { inputPath, idPrefix: prefix };
  if (format !== undefined) req.format = format;
  if (preserveAssembly !== undefined) req.preserveAssembly = preserveAssembly;
  if (healOnImport !== undefined) req.healOnImport = healOnImport;
  // A mesh is an open shell, which the verb's validity check refuses, so the Swift server skips the
  // check for STL and OBJ whatever `allowInvalid` says (#387).
  const resolved = isAutoFormat ? ext : format;
  const isMesh = resolved === "stl" || resolved === "obj";
  if (isMesh || allowInvalid !== undefined) req.allowInvalid = isMesh || allowInvalid === true;
  return mergeStagedImport("import", req, 240_000, { prefix });
}

// ── inspect_assembly ──────────────────────────────────────────────────────

export async function inspectAssembly(
  bodyId?: string,
  inputPath?: string,
  depth?: number
): Promise<ToolResult> {
  // Neither wins silently (#373).
  if (bodyId !== undefined && inputPath !== undefined) {
    return text(
      "inspect_assembly: `bodyId` and `inputPath` do not go together. To inspect a scene body's own file, " +
        "leave `inputPath` out. To inspect a file on disk, leave `bodyId` out."
    );
  }
  let path: string;
  if (inputPath !== undefined) {
    if (!existsSync(inputPath)) return text(`File not found: ${inputPath}`);
    path = inputPath;
  } else if (bodyId !== undefined) {
    const m = await readManifest();
    if (!m) return text("No scene loaded. Run execute_script first.");
    const body = findBody(m, bodyId);
    if (!body) return text(`Body not found: ${bodyId}`);
    path = bodyPath(body);
  } else {
    return text("inspect_assembly requires either bodyId or inputPath.");
  }

  const req: Record<string, unknown> = { inputPath: path };
  if (depth !== undefined) req.depth = depth;
  return passthroughResult("inspect-assembly", await runVerbJSON("inspect-assembly", req));
}

// ── set_assembly_metadata ─────────────────────────────────────────────────

type AssemblyMetadata = {
  title?: string;
  drawnBy?: string;
  material?: string;
  weight?: number;
  revision?: string;
  partNumber?: string;
  customAttrs?: Record<string, string>;
};

export async function setAssemblyMetadata(
  inputPath: string,
  outputPath: string,
  scope: "document" | "component" | undefined,
  componentId: number | undefined,
  metadata: AssemblyMetadata
): Promise<ToolResult> {
  // Never over a file of the scene (#384): the verb writes to one side, and the document is moved
  // into place once it is written.
  const claim = await claimOutput("set_assembly_metadata", "outputPath", outputPath, { createsDirectory: true });
  if (typeof claim === "string") return text(claim);
  try {
    if (!existsSync(inputPath)) return text(`File not found: ${inputPath}`);

    const req: Record<string, unknown> = { inputPath, outputPath: claim.stage(), ...metadata };
    if (scope !== undefined) req.scope = scope;
    if (componentId !== undefined) req.componentId = componentId;

    const r = await runVerbJSON("set-metadata", req);
    if (!r.ok) {
      return text(
        `occtkit set-metadata failed.\n\n${r.error}\n${r.stderr}`.replaceAll(claim.staged, claim.path)
      );
    }
    const refusal = await claim.publish();
    if (refusal !== undefined) return text(refusal);

    let size = 0;
    try {
      size = (await stat(claim.path)).size;
    } catch {
      // ignore
    }
    return text(`Wrote metadata → ${claim.path} (${size} bytes).\n\n${r.stdout.replaceAll(claim.staged, claim.path)}`);
  } finally {
    claim.discard();
  }
}

// ── render_preview ─────────────────────────────────────────────────────────

export async function renderPreview(
  outputPath: string,
  bodyIds?: string[],
  options?: {
    camera?: string;
    cameraPosition?: number[];
    cameraTarget?: number[];
    cameraUp?: number[];
    width?: number;
    height?: number;
    displayMode?: string;
    background?: string;
  }
): Promise<ToolResult> {
  // Never over a file of the scene (#384): the verb writes to one side, and the picture is moved
  // into place once it is written.
  const claim = await claimOutput("render_preview", "outputPath", outputPath, { createsDirectory: true });
  if (typeof claim === "string") return text(claim);
  try {
    const m = await readManifest();
    if (!m) return text("No scene loaded. Run execute_script first.");

    const targets = bodyIds && bodyIds.length > 0
      ? bodyIds.map((id) => {
          const b = findBody(m, id);
          if (!b) throw new Error(`Body not found: ${id}`);
          return bodyPath(b);
        })
      : m.bodies.map(bodyPath);

    if (targets.length === 0) return text("No bodies to render.");

    const req: Record<string, unknown> = {
      inputs: targets,
      outputPath: claim.stage(),
      ...(options ?? {}),
    };

    const r = await runVerbJSON("render-preview", req, 120_000);
    if (!r.ok) {
      return text(
        `occtkit render-preview failed.\n\n${r.error}\n${r.stderr}`.replaceAll(claim.staged, claim.path)
      );
    }
    const refusal = await claim.publish();
    if (refusal !== undefined) return text(refusal);

    let size = 0;
    try {
      size = (await stat(claim.path)).size;
    } catch {
      // ignore
    }
    return text(`Rendered → ${claim.path} (${size} bytes).\n\n${r.stdout.replaceAll(claim.staged, claim.path)}`);
  } finally {
    claim.discard();
  }
}
