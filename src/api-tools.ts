import { readFile, writeFile, unlink, stat } from "fs/promises";
import { existsSync, renameSync } from "fs";
import { join } from "path";
import { tmpdir } from "os";
import { randomUUID } from "crypto";
import { outputDir, manifestPath } from "./paths.js";
import { limitedExec } from "./limited-exec.js";
import { resolveOcctkit } from "./occtkit.js";
import { idRefusal, REPLACE_OR_ADD } from "./id-arguments.js";
import { claimOutput } from "./caller-output.js";
import { requireBody, requireFreeId, requireUnchanged, updateManifest } from "./manifest-store.js";
import { findById, sameId } from "./names.js";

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

async function runVerb(
  verb: string,
  verbArgs: string[],
  timeoutMs = 60_000
): Promise<{ ok: true; stdout: string } | { ok: false; error: string; stderr: string }> {
  const oc = await resolveOcctkit();
  try {
    const { stdout } = await limitedExec.execFile(
      oc.command,
      [...oc.baseArgs, verb, ...verbArgs],
      { cwd: oc.cwd, timeout: timeoutMs, maxBuffer: 50 * 1024 * 1024 }
    );
    return { ok: true, stdout: stdout.trim() };
  } catch (err: unknown) {
    const e = err as { stderr?: string; message?: string };
    return { ok: false, error: e.message ?? "unknown error", stderr: (e.stderr ?? "").trim() };
  }
}

// ── validate_geometry ──────────────────────────────────────────────────────

export async function validateGeometry(bodyId?: string): Promise<ToolResult> {
  const m = await readManifest();
  if (!m) return text("No scene loaded. Run execute_script first.");

  const targets = bodyId
    ? m.bodies.filter((b) => sameId(b.id, bodyId))
    : m.bodies.filter((b) => b.format === undefined || b.format === "brep");

  if (bodyId && targets.length === 0) return text(`Body not found: ${bodyId}`);
  if (targets.length === 0) return text("No BREP bodies in scene.");

  const dir = outputDir();
  const reports: Array<Record<string, unknown>> = [];
  for (const b of targets) {
    const path = join(dir, b.file);
    if (!existsSync(path)) {
      reports.push({ id: b.id, file: b.file, error: "BREP file missing" });
      continue;
    }
    const r = await runVerb("graph-validate", [path]);
    if (!r.ok) {
      reports.push({ id: b.id, file: b.file, error: r.error, stderr: r.stderr });
      continue;
    }
    try {
      const parsed = JSON.parse(r.stdout) as Record<string, unknown>;
      reports.push({ id: b.id, file: b.file, ...parsed });
    } catch {
      reports.push({ id: b.id, file: b.file, raw: r.stdout });
    }
  }

  return text(JSON.stringify({ bodies: reports }, null, 2));
}

// ── recognize_features ─────────────────────────────────────────────────────

type FeatureKind = "pocket" | "hole";

export async function recognizeFeatures(
  bodyId: string,
  kinds?: FeatureKind[]
): Promise<ToolResult> {
  const m = await readManifest();
  if (!m) return text("No scene loaded. Run execute_script first.");

  const body = findBody(m, bodyId);
  if (!body) return text(`Body not found: ${bodyId}`);

  const path = join(outputDir(), body.file);
  if (!existsSync(path)) return text(`BREP file missing: ${path}`);

  const r = await runVerb("feature-recognize", [path]);
  if (!r.ok) return text(`feature-recognize failed.\n\n${r.error}\n${r.stderr}`);

  let parsed: { pockets?: unknown[]; holes?: unknown[] };
  try {
    parsed = JSON.parse(r.stdout);
  } catch {
    return text(`Could not parse feature-recognize output:\n\n${r.stdout}`);
  }

  const wantPockets = !kinds || kinds.includes("pocket");
  const wantHoles = !kinds || kinds.includes("hole");

  const out: Record<string, unknown> = { bodyId };
  if (wantPockets) out.pockets = parsed.pockets ?? [];
  if (wantHoles) out.holes = parsed.holes ?? [];

  return text(JSON.stringify(out, null, 2));
}

// ── apply_feature ──────────────────────────────────────────────────────────

/** The `kind`s FeatureReconstructor accepts. The kernel decides; this is the list an error names. */
const FEATURE_KINDS = ["hole", "fillet", "chamfer", "extrude", "revolve", "thread", "boolean"];
const FEATURE_KIND_LIST = FEATURE_KINDS.map((k) => `"${k}"`).join(", ");

/**
 * The id given to a feature sent without one. The reconstructor records neither success nor failure
 * for a feature with no id, so a feature it could not apply looked applied (#351).
 */
const ANONYMOUS_FEATURE_ID = "@feature";

type SkippedFeature = { reason?: string; detail?: string };

/** Why nothing was done, from the reconstructor's one `skipped` entry. */
function featureRefusal(skip: SkippedFeature, kind: string): string {
  if (skip.reason === "unsupported" && !FEATURE_KINDS.includes(kind)) {
    return `Unknown feature kind "${kind}". \`feature.kind\` takes one of ${FEATURE_KIND_LIST}.`;
  }
  return `apply_feature did not apply the ${kind}: ${skip.detail ?? skip.reason}. The body is unchanged.`;
}

/** The `[x, y, z]` fields the reconstructor reads, by kind. */
const VECTOR_FIELDS = new Map([
  ["hole", ["axis_point", "axis_direction"]],
  ["extrude", ["plane_origin", "plane_normal"]],
  ["revolve", ["axis_origin", "axis_direction"]],
]);

/** What was sent, as a refusal names it. */
function sent(value: unknown): string {
  if (value === null) return "null";
  if (Array.isArray(value)) return `an array of ${value.length} value${value.length === 1 ? "" : "s"}`;
  return typeof value === "object" ? "an object" : `a ${typeof value}`;
}

/** Why `value` is not `count` numbers, or undefined when it is. */
function numbersRefusal(name: string, value: unknown, count: number, expected: string): string | undefined {
  let got = sent(value);
  if (Array.isArray(value) && value.length === count) {
    const other = value.findIndex((item) => typeof item !== "number");
    if (other < 0) return undefined;
    got = `an array holding ${sent(value[other])}`;
  }
  return `apply_feature: \`${name}\` must be ${expected}, got ${got}.`;
}

/**
 * Why a point or direction cannot be sent on, or undefined. The reconstructor indexes these arrays
 * without checking their length and ignores the extra values of a long one (#354). A missing one is
 * `fieldRefusal`'s to report.
 */
function arrayRefusal(feature: Record<string, unknown>, kind: string): string | undefined {
  const vectors = VECTOR_FIELDS.get(kind);
  if (!vectors) return undefined;
  for (const key of vectors) {
    const value = feature[key];
    if (value === undefined || value === null) continue;
    const refusal = numbersRefusal(`feature.${key}`, value, 3, "an array of three numbers");
    if (refusal) return refusal;
  }
  const points = feature.profile_points_2d;
  if (kind === "hole" || points === undefined || points === null) return undefined;
  if (!Array.isArray(points)) {
    return `apply_feature: \`feature.profile_points_2d\` must be an array of [x, y] points, got ${sent(points)}.`;
  }
  for (const [i, point] of points.entries()) {
    const refusal = numbersRefusal(`feature.profile_points_2d[${i}]`, point, 2, "a point [x, y]");
    if (refusal) return refusal;
  }
  return undefined;
}

type FeatureField = [key: string, type: "array" | "number" | "string", optional?: "optional"];

/**
 * The fields the reconstructor reads, by kind, in the order it reads them. Its decoder runs in
 * `occtkit`, whose error names no field, so this repeats its list. A test holds both servers to
 * `tests/fixtures/apply-feature-fields.json` (#357).
 */
const FEATURE_FIELDS = new Map<string, FeatureField[]>([
  ["hole", [["axis_point", "array"], ["axis_direction", "array"], ["diameter", "number"], ["depth", "number", "optional"]]],
  ["extrude", [["profile_points_2d", "array"], ["plane_origin", "array"], ["plane_normal", "array"], ["length", "number"]]],
  ["revolve", [["profile_points_2d", "array"], ["axis_origin", "array"], ["axis_direction", "array"], ["angle_deg", "number", "optional"]]],
  ["thread", [["hole_ref", "string"], ["thread_spec", "string"], ["length", "number", "optional"]]],
  ["fillet", [["radius", "number"]]],
  ["chamfer", [["distance", "number"]]],
  ["boolean", [["op", "string"], ["left", "string"], ["right", "string"]]],
]);

/** The boolean `op`s. For any other the reconstructor reads no operands and says it is unknown. */
const BOOLEAN_OPS: unknown[] = ["union", "subtract", "intersect"];

/**
 * Why a field is missing or a number or string is something else, or undefined. What an array holds
 * is `arrayRefusal`'s to check.
 */
function fieldRefusal(feature: Record<string, unknown>, kind: string): string | undefined {
  const fields: FeatureField[] = [["id", "string", "optional"], ...(FEATURE_FIELDS.get(kind) ?? [])];
  for (const [key, type, optional] of fields) {
    const value = feature[key];
    if (value === undefined || value === null) {
      if (optional) continue;
      return `apply_feature: \`feature.${key}\` is required for kind "${kind}".`;
    }
    if (type !== "array" && typeof value !== type) {
      // As the Swift server names it: an array without its length.
      const got = Array.isArray(value) ? "an array" : sent(value);
      return `apply_feature: \`feature.${key}\` must be a ${type}, got ${got}.`;
    }
    if (key === "op" && !BOOLEAN_OPS.includes(value)) return undefined;
  }
  return undefined;
}

export async function applyFeature(
  bodyId: string,
  feature: Record<string, unknown>,
  outputBodyId?: string
): Promise<ToolResult> {
  const refused = idRefusal(outputBodyId, "apply_feature", "outputBodyId", REPLACE_OR_ADD);
  if (refused !== undefined) return text(refused);
  const m = await readManifest();
  if (!m) return text("No scene loaded. Run execute_script first.");

  const body = findBody(m, bodyId);
  if (!body) return text(`Body not found: ${bodyId}`);

  const dir = outputDir();
  const inputPath = join(dir, body.file);
  if (!existsSync(inputPath)) return text(`BREP file missing: ${inputPath}`);

  const kind = feature.kind;
  if (typeof kind !== "string") {
    return text(`\`feature.kind\` is required: one of ${FEATURE_KIND_LIST}.`);
  }
  const badField = arrayRefusal(feature, kind) ?? fieldRefusal(feature, kind);
  if (badField) return text(badField);

  const inPlace = !outputBodyId || sameId(outputBodyId, bodyId);
  if (!inPlace && findBody(m, outputBodyId)) {
    return text(`Output body id "${outputBodyId}" already exists.`);
  }
  // In place the result replaces the body's own file, whatever it is called and wherever it is.
  const targetFile = inPlace ? body.file : `applied-${outputBodyId}-${randomUUID().slice(0, 8)}.brep`;
  const targetPath = join(dir, targetFile);
  // occtkit writes its result even when it skipped the feature, so it writes to one side and the
  // file is moved into place only once the report says the feature was applied.
  const stagedStem = `.applying-${randomUUID()}`;
  const stagedPath = join(dir, `${stagedStem}.brep`);

  const request = {
    outputDir: dir,
    outputName: stagedStem,
    inputBrep: inputPath,
    features: [{ ...feature, id: feature.id ?? ANONYMOUS_FEATURE_ID }],
  };

  const requestPath = join(tmpdir(), `occtmcp-reconstruct-${randomUUID()}.json`);
  await writeFile(requestPath, JSON.stringify(request), "utf-8");
  // Read only for an in-place call, which replaces the file.
  const madeFrom = inPlace ? await readFile(inputPath).catch(() => null) : null;

  try {
    const r = await runVerb("reconstruct", [requestPath], 120_000);
    if (!r.ok) return text(`reconstruct failed.\n\n${r.error}\n${r.stderr}`);

    let report: {
      shape?: string;
      fulfilled?: string[];
      skipped?: SkippedFeature[];
      annotations?: unknown[];
    };
    try {
      report = JSON.parse(r.stdout);
    } catch {
      return text(`Could not parse reconstruct output:\n\n${r.stdout}`);
    }

    // One feature was submitted, so a skip means nothing was done.
    const skip = report.skipped?.[0];
    if (skip) return text(featureRefusal(skip, kind));

    if (!report.shape) return text("Reconstruct returned null shape.");

    if (!existsSync(stagedPath)) {
      return text(`Reconstruct reported success but output file is missing: ${stagedPath}`);
    }

    // Made to the scene as it is now, not as it was before the run (#355).
    const refusal = await updateManifest<Manifest>((now) => {
      if (inPlace) {
        requireUnchanged(now, bodyId, body.file, madeFrom);
      } else {
        const source = requireBody(now, bodyId);
        requireFreeId(now, outputBodyId);
        now.bodies.push({
          id: outputBodyId,
          file: targetFile,
          format: "brep",
          color: source.color,
          roughness: source.roughness,
          metallic: source.metallic,
          name: source.name,
        });
      }
      renameSync(stagedPath, targetPath);
    });
    if (refusal !== undefined) return text(refusal);
    report.shape = targetPath;

    return text(
      `Applied feature ${JSON.stringify(feature)} to "${bodyId}".\n\n` +
        `Output: ${inPlace ? `(in place) ${body.file}` : `new body "${outputBodyId}" → ${targetFile}`}\n\n` +
        JSON.stringify(report, null, 2)
    );
  } finally {
    await unlink(requestPath).catch(() => {});
    await unlink(stagedPath).catch(() => {});
  }
}

// ── generate_drawing ───────────────────────────────────────────────────────

export async function generateDrawing(
  bodyId: string,
  outputPath: string,
  spec: Record<string, unknown>
): Promise<ToolResult> {
  // Never over a file of the scene (#384): the verb writes to one side, and the drawing is moved
  // into place once it is written.
  const claim = await claimOutput("generate_drawing", "outputPath", outputPath);
  if (typeof claim === "string") return text(claim);
  try {
    const m = await readManifest();
    if (!m) return text("No scene loaded. Run execute_script first.");

    const body = findBody(m, bodyId);
    if (!body) return text(`Body not found: ${bodyId}`);

    const inputPath = join(outputDir(), body.file);
    if (!existsSync(inputPath)) return text(`BREP file missing: ${inputPath}`);

    const fullSpec = { ...spec, shape: inputPath, output: claim.stage() };
    const specPath = join(tmpdir(), `occtmcp-drawing-${randomUUID()}.json`);
    await writeFile(specPath, JSON.stringify(fullSpec), "utf-8");

    try {
      const r = await runVerb("drawing-export", [specPath], 120_000);
      if (!r.ok) {
        return text(
          `drawing-export failed.\n\n${r.error}\n${r.stderr}`.replaceAll(claim.staged, claim.path)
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

      return text(
        `Drawing exported → ${claim.path} (${size} bytes).\n\n${r.stdout.replaceAll(claim.staged, claim.path)}`
      );
    } finally {
      await unlink(specPath).catch(() => {});
    }
  } finally {
    claim.discard();
  }
}
