import { existsSync } from "fs";
import { readFile } from "fs/promises";
import { claimOutput } from "./caller-output.js";
import { limitedExec } from "./limited-exec.js";
import { resolveOcctkit } from "./occtkit.js";
import { requireUnchanged, storedPath, updateManifest } from "./manifest-store.js";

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

/** The verb's report, naming `path` as its output rather than the file it was staged in. */
function reportedAt(stdout: string, path: string): string {
  try {
    return JSON.stringify({ ...(JSON.parse(stdout) as object), output: path }, null, 2);
  } catch {
    return stdout;
  }
}

/**
 * Runs a verb that rebuilds `brepPath` and writes it to `outputPath`. The verb writes to one side
 * and the result is moved into place under `manifest.lock` where the path is in the scene
 * directory, only while the scene still allows it (#377, #384). A path that is a body's file takes
 * the result as an in-place edit does; one that is any other file of the scene is refused.
 */
async function rewriteBrep(
  verb: "graph-compact" | "graph-dedup",
  brepPath: string,
  outputPath: string
): Promise<ToolResult> {
  const missing = requirePath(brepPath, "BREP file");
  if (missing) return missing;
  const claim = await claimOutput(verb.replace("-", "_"), "output_path", outputPath, { editsBody: true });
  if (typeof claim === "string") return text(claim);
  try {
    const body = claim.body;
    let madeFrom: Buffer | undefined;
    if (body) {
      if (body.format !== undefined && !/^(brep|brp)$/i.test(body.format)) {
        return text(
          `Body "${body.id}" has format "${body.format}". This tool edits brep bodies only, ` +
            "because it writes its result back as BREP."
        );
      }
      if (!body.id) return text(`${outputPath} is the file of a body with no id, so it was not written. Give another path.`);
      try {
        // The path followed, so that the file is read as it is replaced.
        madeFrom = await readFile(storedPath(claim.path));
      } catch (err) {
        return text(`Failed to read BREP at ${outputPath}: ${(err as Error).message}`);
      }
    }
    const result = await runVerb(verb, [brepPath, claim.stage()]);
    if (!result.ok) {
      return formatVerbResult(verb, {
        ok: false,
        error: result.error.replaceAll(claim.staged, outputPath),
        stderr: result.stderr.replaceAll(claim.staged, outputPath),
      });
    }
    const refusal =
      body && madeFrom
        ? await updateManifest((now) => {
            requireUnchanged(now, body.id as string, body.file, madeFrom);
            claim.moveIn(now);
          })
        : await claim.publish();
    return text(refusal ?? reportedAt(result.stdout, outputPath));
  } finally {
    claim.discard();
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
