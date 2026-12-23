import { readFile, writeFile, unlink } from "fs/promises";
import { existsSync } from "fs";
import { resolve } from "path";
import { claimOutput } from "./caller-output.js";
import { outputDir, manifestPath, scriptEnvironment, tempScriptPath } from "./paths.js";
import { ensureScriptWorkspace, resolveOcctkit, type ScriptLimits } from "./occtkit.js";
import { withScriptLock } from "./script-lock.js";
import { limitedExec } from "./limited-exec.js";
import { requireBody, SceneRefusal, updateManifest } from "./manifest-store.js";
import { idRefusal } from "./id-arguments.js";
import { hasId, idKey, sameId, sameName } from "./names.js";
import { leftoverNote, type Leftover } from "./scene-files.js";
import { dropSidecarRecords, renameSidecarRecords } from "./scene-sidecars.js";
import { clearHistory, history } from "./scene-history.js";

export { clearHistory, snapshotScene } from "./scene-history.js";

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

export type Manifest = {
  version: number;
  timestamp: string;
  description?: string;
  bodies: Body[];
  graphs?: Array<{ id: string; file: string; sourceBodyId?: string; stats?: object }>;
  metadata?: object;
};

// ── manifest helpers ────────────────────────────────────────────────────────

async function readManifest(): Promise<Manifest> {
  return JSON.parse(await readFile(manifestPath(), "utf-8")) as Manifest;
}

function noScene(): ToolResult {
  return {
    content: [
      {
        type: "text" as const,
        text: "No scene loaded. Run execute_script first.",
      },
    ],
  };
}

function text(t: string): ToolResult {
  return { content: [{ type: "text" as const, text: t }] };
}

// ── remove_body ─────────────────────────────────────────────────────────────

export async function removeBody(bodyId: string): Promise<ToolResult> {
  let file = "";
  let remaining = 0;
  let left: Leftover[] = [];
  const refusal = await updateManifest<Manifest>((now, drop) => {
    const body = requireBody(now, bodyId);
    now.bodies.splice(now.bodies.indexOf(body), 1);
    drop(body.file);
    file = body.file;
    remaining = now.bodies.length;
  }, { onLeft: (stayed) => (left = stayed) });
  if (refusal !== undefined) return text(refusal);

  // What the body leaves in the sidecars goes too, once the manifest, which is the scene, has changed
  // (#393, #395): a file that cannot be changed is a warning, as in the Swift server.
  const warnings = await dropSidecarRecords([bodyId]);
  const kept = leftoverNote(left, "a removed body");
  return text(`Removed body "${bodyId}" (file: ${file}). Remaining: ${remaining}.${kept}${warnings}`);
}

// ── clear_scene ─────────────────────────────────────────────────────────────

export async function clearScene(keepHistory: boolean): Promise<ToolResult> {
  let removedCount = 0;
  let left: Leftover[] = [];
  const refusal = await updateManifest<Manifest>((now, drop) => {
    removedCount = now.bodies.length;
    for (const body of now.bodies) drop(body.file);
    now.bodies = [];
    now.description = "(cleared)";
  }, { onLeft: (stayed) => (left = stayed) });
  if (refusal !== undefined) return text(refusal);

  const warnings = await dropSidecarRecords(undefined);
  if (!keepHistory) clearHistory();

  const kept = leftoverNote(left, "a removed body");
  return text(`Cleared ${removedCount} bodies from scene.${keepHistory ? "" : " History reset."}${kept}${warnings}`);
}

// ── rename_body ─────────────────────────────────────────────────────────────

export async function renameBody(
  bodyId: string,
  newBodyId: string
): Promise<ToolResult> {
  const refused = idRefusal(newBodyId, "rename_body", "newBodyId", "Give the body's new id.");
  if (refused !== undefined) return text(refused);
  const refusal = await updateManifest<Manifest>((now) => {
    const body = requireBody(now, bodyId);
    if (hasId(now.bodies, newBodyId)) {
      throw new SceneRefusal(`Cannot rename: a body with id "${newBodyId}" already exists.`);
    }
    body.id = newBodyId;
    // A graph made from the body now says the id it has, in the same write (#402).
    for (const graph of now.graphs ?? []) {
      if (typeof graph?.sourceBodyId === "string" && sameId(graph.sourceBodyId, bodyId)) graph.sourceBodyId = newBodyId;
    }
  });
  if (refusal !== undefined) return text(refusal);

  // What the sidecars hold under the old id moves to the new one, once the manifest, which is the
  // scene, has changed (#400): a file that cannot be changed is a warning, as in remove_body.
  const warnings = await renameSidecarRecords(bodyId, newBodyId);
  return text(`Renamed "${bodyId}" → "${newBodyId}".${warnings}`);
}

// ── set_appearance ──────────────────────────────────────────────────────────

export async function setAppearance(
  bodyId: string,
  color?: number[],
  opacity?: number,
  roughness?: number,
  metallic?: number,
  name?: string
): Promise<ToolResult> {
  const applied: Record<string, unknown> = {};
  const refusal = await updateManifest<Manifest>((now) => {
    const body = requireBody(now, bodyId);
    if (color !== undefined) {
      if (color.length !== 3 && color.length !== 4) {
        throw new SceneRefusal(`color must be [r,g,b] or [r,g,b,a]; got length ${color.length}.`);
      }
      const rgba = color.length === 3 ? [...color, body.color?.[3] ?? 1] : color;
      body.color = rgba;
      applied.color = rgba;
    }
    if (opacity !== undefined) {
      const c = body.color ?? [0.7, 0.7, 0.7, 1];
      c[3] = opacity;
      body.color = c;
      applied.opacity = opacity;
    }
    if (roughness !== undefined) {
      body.roughness = roughness;
      applied.roughness = roughness;
    }
    if (metallic !== undefined) {
      body.metallic = metallic;
      applied.metallic = metallic;
    }
    if (name !== undefined) {
      body.name = name;
      applied.name = name;
    }
    if (Object.keys(applied).length === 0) {
      throw new SceneRefusal(
        `No appearance fields provided. Pass at least one of: color, opacity, roughness, metallic, name.`
      );
    }
  });
  if (refusal !== undefined) return text(refusal);

  return text(
    `Updated appearance of "${bodyId}":\n${JSON.stringify(applied, null, 2)}`
  );
}

// ── compare_versions ────────────────────────────────────────────────────────

type Diff = {
  since: number;
  available: number;
  added: string[];
  removed: string[];
  appearanceChanged: Array<{ id: string; fields: string[] }>;
  fileChanged: string[];
  unchanged: string[];
};

/** What a body is known by in a diff: its id, spelled any canonically equal way (#392). */
function bodyKey(b: Body): string {
  return idKey(b.id ?? `__noid_${b.file}`);
}

/** The id as the manifest spells it, for the answer. */
function spelled(b: Body): string {
  return b.id ?? `__noid_${b.file}`;
}

function appearanceFields(b: Body): Record<string, unknown> {
  return {
    color: b.color,
    name: b.name,
    roughness: b.roughness,
    metallic: b.metallic,
  };
}

function diffManifests(prev: Manifest, curr: Manifest, since: number): Diff {
  const prevById = new Map(prev.bodies.map((b) => [bodyKey(b), b]));
  const currById = new Map(curr.bodies.map((b) => [bodyKey(b), b]));

  const added: string[] = [];
  const removed: string[] = [];
  const appearanceChanged: Array<{ id: string; fields: string[] }> = [];
  const fileChanged: string[] = [];
  const unchanged: string[] = [];

  for (const [k, b] of currById) {
    if (!prevById.has(k)) {
      added.push(spelled(b));
      continue;
    }
    const pb = prevById.get(k)!;
    const fields: string[] = [];
    const pa = appearanceFields(pb);
    const ca = appearanceFields(b);
    for (const f of ["color", "name", "roughness", "metallic"]) {
      if (JSON.stringify(pa[f]) !== JSON.stringify(ca[f])) fields.push(f);
    }
    if (!sameName(pb.file, b.file)) {
      fileChanged.push(spelled(b));
    }
    if (fields.length > 0) {
      appearanceChanged.push({ id: spelled(b), fields });
    }
    if (fields.length === 0 && sameName(pb.file, b.file)) {
      unchanged.push(spelled(b));
    }
  }

  for (const [k, b] of prevById) {
    if (!currById.has(k)) removed.push(spelled(b));
  }

  return { since, available: 0, added, removed, appearanceChanged, fileChanged, unchanged };
}

export async function compareVersions(since: number): Promise<ToolResult> {
  if (!existsSync(manifestPath())) return noScene();

  const current = await readManifest();
  const idx = history.length - since;
  if (idx < 0 || idx >= history.length) {
    return text(
      `Not enough history: requested ${since} runs back, only ${history.length} snapshots available. ` +
        `Make at least ${since} state changes (execute_script or scene-mutation tools) before comparing.`
    );
  }
  const prev = history[idx];
  const diff = diffManifests(prev, current, since);
  diff.available = history.length;
  return text(JSON.stringify(diff, null, 2));
}

// ── export_scene ────────────────────────────────────────────────────────────

const EXPORTERS: Record<string, (varName: string, urlVar: string) => string> = {
  step: (s, u) => `try Exporter.writeSTEP(shape: ${s}, to: ${u})`,
  iges: (s, u) => `try Exporter.writeIGES(shape: ${s}, to: ${u})`,
  brep: (s, u) => `try Exporter.writeBREP(shape: ${s}, to: ${u})`,
  stl: (s, u) => `try Exporter.writeSTL(shape: ${s}, to: ${u})`,
  obj: (s, u) => `try Exporter.writeOBJ(shape: ${s}, to: ${u})`,
  gltf: (s, u) => `try Exporter.writeGLTF(shape: ${s}, to: ${u}, binary: false)`,
  glb: (s, u) => `try Exporter.writeGLTF(shape: ${s}, to: ${u}, binary: true)`,
};

function swiftStringLiteral(s: string): string {
  return '"' + s.replace(/\\/g, "\\\\").replace(/"/g, '\\"') + '"';
}

/** The limit on one export once the script workspace is built: compiling the script and writing the file. */
export const EXPORT_RUN_TIMEOUT_MS = 180_000;

/** The scene's bodies an export takes, or the result that says why it takes none. */
async function bodiesToExport(bodyIds?: string[]): Promise<Body[] | ToolResult> {
  if (!existsSync(manifestPath())) return noScene();

  const m = await readManifest();
  let bodies = m.bodies;
  if (bodyIds && bodyIds.length > 0) {
    // Ids that are canonically equal are one id (#392).
    const idSet = new Set(bodyIds.map(idKey));
    bodies = bodies.filter((b) => b.id !== undefined && idSet.has(idKey(b.id)));
    const found = new Set(bodies.map((b) => idKey(b.id as string)));
    const missing = bodyIds.filter((id) => !found.has(idKey(id)));
    if (missing.length > 0) {
      return text(`Body ids not found in scene: ${missing.join(", ")}`);
    }
  }
  if (bodies.length === 0) {
    return text("No bodies to export.");
  }
  return bodies;
}

/** The Swift script that loads `bodies` and writes them, as one compound, to `outputPath`. */
function exportScript(
  bodies: Body[],
  outputPath: string,
  exporter: (varName: string, urlVar: string) => string
): string {
  const dir = outputDir();
  const loadLines = bodies.map((b, i) => {
    // Absolute: the script runs in the workspace's directory, not this process's.
    const path = swiftStringLiteral(resolve(dir, b.file));
    return `let s${i} = try Shape.loadBREP(fromPath: ${path})`;
  });
  const arr = bodies.map((_, i) => `s${i}`).join(", ");
  const compoundOrSingle =
    bodies.length === 1 ? "let exportShape = s0" :
      `guard let exportShape = Shape.compound([${arr}]) else {\n    fputs("Failed to build compound\\n", stderr); exit(1)\n}`;
  const outUrl = swiftStringLiteral(outputPath);
  const exportCall = exporter("exportShape", `URL(fileURLWithPath: ${outUrl})`);

  return [
    "import OCCTSwift",
    "import Foundation",
    "",
    ...loadLines,
    compoundOrSingle,
    exportCall,
    `print("Wrote ${outputPath}")`,
    "",
  ].join("\n");
}

export async function exportScene(
  format: string,
  requestedPath: string,
  bodyIds?: string[],
  limits: ScriptLimits = {}
): Promise<ToolResult> {
  const fmt = format.toLowerCase();
  const exporter = EXPORTERS[fmt];
  if (!exporter) {
    return text(
      `Unknown format: ${format}. Supported: ${Object.keys(EXPORTERS).join(", ")}.`
    );
  }
  // An export is not an edit of a body, so it never writes over a file of the scene (#377, #384).
  // The script writes to a file of its own beside the path, and the result is moved into place under
  // `manifest.lock` only once it is written, so no other writer waits for the export.
  const claim = await claimOutput("export_scene", "outputPath", requestedPath, { createsDirectory: true });
  if (typeof claim === "string") return text(claim);
  const outputPath = claim.path;

  const scriptPath = tempScriptPath();
  try {
    // Checked before anything is built or waited for, so a call that cannot work is answered at once.
    const asCalled = await bodiesToExport(bodyIds);
    if (!Array.isArray(asCalled)) return asCalled;

    await ensureScriptWorkspace(limits.buildTimeoutMs, limits.lockWaitMs);
    const oc = await resolveOcctkit();
    return await withScriptLock(async (lockFd) => {
      // Read again in this call's turn: a script run it waited for may have replaced the scene.
      const bodies = await bodiesToExport(bodyIds);
      if (!Array.isArray(bodies)) return bodies;
      await writeFile(scriptPath, exportScript(bodies, claim.stage(), exporter), "utf-8");

      const { stdout, stderr } = await limitedExec.execFile(
        oc.command,
        [...oc.baseArgs, "run", scriptPath],
        {
          cwd: oc.cwd,
          env: scriptEnvironment(),
          timeout: limits.runTimeoutMs ?? EXPORT_RUN_TIMEOUT_MS,
          maxBuffer: 10 * 1024 * 1024,
          run: { lockFd },
        }
      );
      const refusal = await claim.publish();
      if (refusal !== undefined) return text(refusal);
      let fileSize = 0;
      if (existsSync(outputPath)) {
        const { statSync } = await import("fs");
        fileSize = statSync(outputPath).size;
      }
      const named = (out: string | undefined) => (out ?? "").replaceAll(claim.staged, outputPath).trim();
      const tail = named(stderr);
      return text(
        `Exported ${bodies.length} bodies → ${outputPath} (${format}, ${fileSize} bytes).\n` +
          (named(stdout) ? `\n${named(stdout)}` : "") +
          (tail ? `\n\nstderr:\n${tail}` : "")
      );
    }, limits.lockWaitMs);
  } catch (err: unknown) {
    const e = err as { stdout?: string; stderr?: string; message?: string };
    const out = [e.stdout?.trim(), e.stderr?.trim()].filter(Boolean).join("\n");
    return text(`Export failed.\n\n${(out || e.message || "Unknown error").replaceAll(claim.staged, outputPath)}`);
  } finally {
    await unlink(scriptPath).catch(() => {});
    claim.discard();
  }
}

// ── helpers exposed for tests/diagnostics ──────────────────────────────────

export const __test = { history };
