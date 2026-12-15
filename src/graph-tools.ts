import { existsSync, realpathSync, renameSync } from "fs";
import { readFile, unlink } from "fs/promises";
import { randomUUID } from "crypto";
import { dirname, join } from "path";
import { limitedExec } from "./limited-exec.js";
import { resolveOcctkit } from "./occtkit.js";
import {
  bodiesWrittenBy,
  currentScene,
  isInSceneDirectory,
  requireUnchanged,
  SceneRefusal,
  storedPath,
  updateManifest,
  withSceneLock,
} from "./manifest-store.js";
import { outputDir } from "./paths.js";

type ToolResult = { content: Array<{ type: "text"; text: string }> };

/**
 * One-shot invocation of a pre-compiled occtkit verb (`graph-validate`,
 * `graph-compact`, `graph-dedup`, `graph-ml`, `feature-recognize`). These
 * verbs don't compile Swift at call time, so there's no cold-start to
 * amortise: a one-shot process is fine.
 *
 * On success the verb writes one JSON document to stdout. On failure it
 * writes a line like "Error: …" to stderr and exits non-zero.
 */
async function runVerb(
  verb: string,
  verbArgs: string[],
  timeoutMs = 60_000
): Promise<
  | { ok: true; stdout: string }
  | { ok: false; error: string; stderr: string }
> {
  const oc = await resolveOcctkit();
  try {
    const { stdout } = await limitedExec.execFile(
      oc.command,
      [...oc.baseArgs, verb, ...verbArgs],
      {
        cwd: oc.cwd,
        timeout: timeoutMs,
        maxBuffer: 50 * 1024 * 1024,
      }
    );
    return { ok: true, stdout: stdout.trim() };
  } catch (err: unknown) {
    const e = err as { stderr?: string; message?: string };
    return {
      ok: false,
      error: e.message ?? "unknown error",
      stderr: (e.stderr ?? "").trim(),
    };
  }
}

function requirePath(path: string, kind: string): ToolResult | null {
  if (!existsSync(path)) {
    return {
      content: [
        {
          type: "text" as const,
          text: `${kind} not found: ${path}\nCheck the path. Use export_model to list available files.`,
        },
      ],
    };
  }
  return null;
}

function formatVerbResult(
  verb: string,
  result: Awaited<ReturnType<typeof runVerb>>
): ToolResult {
  if (result.ok) {
    return { content: [{ type: "text" as const, text: result.stdout }] };
  }
  const tail = result.stderr ? `\n\n${result.stderr}` : "";
  return {
    content: [
      {
        type: "text" as const,
        text: `occtkit ${verb} failed.\n\n${result.error}${tail}`,
      },
    ],
  };
}

// ── graph_validate ──────────────────────────────────────────────────────────

export async function graphValidate(brepPath: string): Promise<ToolResult> {
  const missing = requirePath(brepPath, "BREP file");
  if (missing) return missing;
  return formatVerbResult("graph-validate", await runVerb("graph-validate", [brepPath]));
}

// ── graph_compact and graph_dedup ───────────────────────────────────────────

function text(t: string): ToolResult {
  return { content: [{ type: "text" as const, text: t }] };
}

/** Where a result that concerns the scene goes. */
type Target = {
  file: string;
  /** Set when the file is a body's: what the body names, and what the file held before the run. */
  body?: { id: string; file: string; madeFrom: Buffer };
};

/**
 * Where a BREP written to `outputPath` goes: nothing when it is no matter of the scene's, or why it
 * is not written at all. A body's file is taken as an in-place edit takes it (#377).
 */
async function sceneTarget(outputPath: string): Promise<Target | string | undefined> {
  const read = await currentScene();
  const inScene = isInSceneDirectory(outputPath);
  // Without the manifest, no file in the scene directory is known to be safe to replace.
  if ("refusal" in read) return inScene ? read.refusal : undefined;
  const bodies = read.scene ? bodiesWrittenBy(read.scene, outputPath) : [];
  if (bodies.length === 0) {
    // A second name of a body's file is renamed over like a file in the scene, never written into.
    const aside =
      inScene || (read.scene !== undefined && bodiesWrittenBy(read.scene, outputPath, { hardLinks: true }).length > 0);
    // The path followed, so that a symlink stays a symlink.
    return aside ? { file: storedPath(outputPath) } : undefined;
  }
  for (const b of bodies as Array<{ id?: string; format?: string }>) {
    if (b.format !== undefined && !/^(brep|brp)$/i.test(b.format)) {
      return (
        `Body "${b.id}" has format "${b.format}". This tool edits brep bodies only, ` +
        "because it writes its result back as BREP."
      );
    }
  }
  const [body] = bodies;
  if (!body.id) return `${outputPath} is the file of a body with no id, so it was not written. Give another path.`;
  const file = join(outputDir(), body.file);
  try {
    // The path followed, so that a symlinked body file stays a symlink.
    const madeFrom = await readFile(file);
    return { file: realpathSync(file), body: { id: body.id, file: body.file, madeFrom } };
  } catch (err) {
    return `Failed to read BREP at ${outputPath}: ${(err as Error).message}`;
  }
}

/** The verb's report, naming `path` as its output rather than the file it was staged in. */
function reportedAt(stdout: string, path: string): string {
  try {
    return JSON.stringify({ ...(JSON.parse(stdout) as object), output: path }, null, 2);
  } catch {
    return stdout;
  }
}

/**
 * Runs a verb that rebuilds `brepPath` and writes it to `outputPath`. In the scene directory, or
 * over a body's file, the verb writes to one side and the result is moved into place under
 * `manifest.lock`, only while the scene still allows it.
 */
async function rewriteBrep(
  verb: "graph-compact" | "graph-dedup",
  brepPath: string,
  outputPath: string
): Promise<ToolResult> {
  const missing = requirePath(brepPath, "BREP file");
  if (missing) return missing;
  const target = await sceneTarget(outputPath);
  if (typeof target === "string") return text(target);
  if (!target) return formatVerbResult(verb, await runVerb(verb, [brepPath, outputPath]));

  const staged = join(dirname(target.file), `.graph-${randomUUID()}.brep`);
  try {
    const result = await runVerb(verb, [brepPath, staged]);
    if (!result.ok) {
      return formatVerbResult(verb, {
        ok: false,
        error: result.error.replaceAll(staged, outputPath),
        stderr: result.stderr.replaceAll(staged, outputPath),
      });
    }
    const publish = () => renameSync(staged, target.file);
    const body = target.body;
    const refusal = body
      ? await updateManifest((now) => {
          requireUnchanged(now, body.id, body.file, body.madeFrom);
          publish();
        })
      : await withSceneLock((now) => {
          const [claimed] = now ? bodiesWrittenBy(now, outputPath) : [];
          if (claimed) {
            throw new SceneRefusal(
              `${outputPath} became the file of body "${claimed.id ?? claimed.file}" while the tool ran. ` +
                "Nothing was written: run it again."
            );
          }
          publish();
        });
    return text(refusal ?? reportedAt(result.stdout, outputPath));
  } finally {
    await unlink(staged).catch(() => {});
  }
}

export async function graphCompact(
  brepPath: string,
  outputPath: string
): Promise<ToolResult> {
  return rewriteBrep("graph-compact", brepPath, outputPath);
}

export async function graphDedup(
  brepPath: string,
  outputPath: string
): Promise<ToolResult> {
  return rewriteBrep("graph-dedup", brepPath, outputPath);
}

// ── graph_ml ────────────────────────────────────────────────────────────────

export async function graphMl(
  brepPath: string,
  uvSamples?: number,
  edgeSamples?: number
): Promise<ToolResult> {
  const missing = requirePath(brepPath, "BREP file");
  if (missing) return missing;
  const args = [brepPath];
  if (uvSamples !== undefined) args.push("--uv-samples", String(uvSamples));
  if (edgeSamples !== undefined) args.push("--edge-samples", String(edgeSamples));
  return formatVerbResult("graph-ml", await runVerb("graph-ml", args, 180_000));
}

// ── feature_recognize ───────────────────────────────────────────────────────

export async function featureRecognize(brepPath: string): Promise<ToolResult> {
  const missing = requirePath(brepPath, "BREP file");
  if (missing) return missing;
  return formatVerbResult(
    "feature-recognize",
    await runVerb("feature-recognize", [brepPath])
  );
}
