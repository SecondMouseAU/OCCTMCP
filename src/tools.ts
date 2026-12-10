import { execFile } from "child_process";
import { readFile, readdir, writeFile, unlink } from "fs/promises";
import { existsSync } from "fs";
import { join } from "path";
import { promisify } from "util";
import { outputDir, manifestPath, tempScriptPath } from "./paths.js";
import { API_REFERENCE } from "./api-reference.js";
import { ensureScriptWorkspace, resolveOcctkit, type ScriptLimits } from "./occtkit.js";
import {
  getServeProcess,
  serveDisabled,
  type ServeEnvelope,
} from "./occtkit-serve.js";
import { snapshotScene } from "./scene-tools.js";

const execFileAsync = promisify(execFile);

/** The limit on one script run once the script workspace is built: compiling the script and running it. */
export const SCRIPT_RUN_TIMEOUT_MS = 120_000;

/** Source of the most recent script run in this MCP session, for `get_script`. */
let lastScriptCode: string | undefined;

/**
 * Filter out noisy compiler warnings (OCCT bridge nullability warnings, etc.)
 * and keep only meaningful output: script print statements, build summary, errors.
 */
function filterBuildOutput(raw: string): string {
  const lines = raw.split("\n");
  const kept: string[] = [];
  for (const line of lines) {
    // Skip OCCT bridge nullability warnings and their context
    if (
      line.includes("nullability type specifier") ||
      line.includes("insert '_Nullable'") ||
      line.includes("insert '_Nonnull'") ||
      line.includes("insert '_Null_unspecified'") ||
      line.includes("<module-includes>:") ||
      line.includes("in file included from <module-includes>") ||
      line.includes('#import "OCCTBridge.h"') ||
      // Skip pure line-number-only context lines from warnings
      /^\s*\d+\s*\|\s*$/.test(line) ||
      // Skip caret/note lines from warnings
      /^\s*\|.*(?:warning|note):/.test(line) ||
      /^\s*\|\s*[`|]-/.test(line)
    ) {
      continue;
    }
    kept.push(line);
  }
  return kept.join("\n").replace(/\n{3,}/g, "\n\n").trim();
}

// ── execute_script ──────────────────────────────────────────────────────────

type ToolResult = { content: Array<{ type: "text"; text: string }> };

export async function executeScript(
  code: string,
  description?: string,
  limits: ScriptLimits = {}
): Promise<ToolResult> {
  const scriptPath = tempScriptPath();
  await writeFile(scriptPath, code, "utf-8");
  lastScriptCode = code;
  const runTimeoutMs = limits.runTimeoutMs ?? SCRIPT_RUN_TIMEOUT_MS;

  try {
    // Built first, under its own limit, so the run limit covers only this script (#339). A failure
    // here is reported as the workspace's: the caller's script has not been compiled yet.
    try {
      await ensureScriptWorkspace(limits.buildTimeoutMs);
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      return { content: [{ type: "text" as const, text: `Script failed.\n\n${msg}` }] };
    }
    // Taken after the build, which can take minutes: other tools can change the scene meanwhile.
    await snapshotScene();

    if (!serveDisabled()) {
      const serve = getServeProcess();
      if (serve.isSupported()) {
        try {
          const env = await serve.send(scriptPath, runTimeoutMs);
          return await formatServeResult(env, description);
        } catch (err) {
          const msg = err instanceof Error ? err.message : String(err);
          process.stderr.write(
            `[occtmcp] serve mode failed (${msg}); falling back to one-shot occtkit run\n`
          );
        }
      }
    }
    return await executeOneShot(scriptPath, runTimeoutMs, description);
  } finally {
    await unlink(scriptPath).catch(() => {});
  }
}

async function formatServeResult(
  env: ServeEnvelope,
  description?: string
): Promise<ToolResult> {
  const combined = [env.stdout, env.stderr].filter(Boolean).join("\n");
  const filtered = filterBuildOutput(combined);
  if (env.ok) {
    let manifest = "";
    const mp = manifestPath();
    if (existsSync(mp)) {
      const raw = await readFile(mp, "utf-8");
      manifest = `\n\nManifest:\n${raw}`;
    }
    return {
      content: [
        {
          type: "text" as const,
          text: `Script executed successfully.${description ? ` (${description})` : ""}\n\nOutput:\n${filtered || "(no output)"}${manifest}`,
        },
      ],
    };
  }
  const errorTail = env.error ? (filtered ? `\n\n${env.error}` : env.error) : "";
  return {
    content: [
      {
        type: "text" as const,
        text: `Script failed.\n\n${filtered}${errorTail}`.trim() || "Unknown error",
      },
    ],
  };
}

async function executeOneShot(
  scriptPath: string,
  timeoutMs: number,
  description?: string
): Promise<ToolResult> {
  const oc = await resolveOcctkit();
  try {
    const { stdout, stderr } = await execFileAsync(
      oc.command,
      [...oc.baseArgs, "run", scriptPath],
      {
        cwd: oc.cwd,
        timeout: timeoutMs,
        maxBuffer: 10 * 1024 * 1024,
      }
    );

    const filteredStdout = filterBuildOutput(stdout || "");
    const filteredStderr = filterBuildOutput(stderr || "");
    const output = [filteredStdout, filteredStderr].filter(Boolean).join("\n").trim();

    let manifest = "";
    const mp = manifestPath();
    if (existsSync(mp)) {
      const raw = await readFile(mp, "utf-8");
      manifest = `\n\nManifest:\n${raw}`;
    }

    return {
      content: [
        {
          type: "text" as const,
          text: `Script executed successfully.${description ? ` (${description})` : ""}\n\nOutput:\n${output || "(no output)"}${manifest}`,
        },
      ],
    };
  } catch (err: unknown) {
    const error = err as { stdout?: string; stderr?: string; message?: string };
    const parts = [
      filterBuildOutput(error.stdout || ""),
      filterBuildOutput(error.stderr || ""),
    ].filter(Boolean);

    const output = parts.join("\n").trim() || error.message || "Unknown error";

    return {
      content: [
        {
          type: "text" as const,
          text: `Script failed.\n\n${output}`,
        },
      ],
    };
  }
}

// ── get_scene ───────────────────────────────────────────────────────────────

export async function getScene(): Promise<{
  content: Array<{ type: "text"; text: string }>;
}> {
  const mp = manifestPath();
  if (!existsSync(mp)) {
    return {
      content: [{ type: "text" as const, text: "No scene loaded. Run execute_script first." }],
    };
  }

  const raw = await readFile(mp, "utf-8");
  const manifest = JSON.parse(raw);

  // Also list files in output directory. The listing is the directory's, not the scene's:
  // only the manifest is the scene, and a replace can leave an earlier scene's files behind.
  const dir = outputDir();
  const files = existsSync(dir) ? (await readdir(dir)).sort() : [];
  const named = new Set<string>([
    ...((manifest.bodies ?? []) as Array<{ file?: string }>).map((b) => b.file ?? ""),
    ...((manifest.graphs ?? []) as Array<{ file?: string }>).map((g) => g.file ?? ""),
  ]);
  const unnamed = files.filter((f) => f !== "manifest.json" && !named.has(f));
  let listing =
    "Output directory contents (the directory's files, not the scene: only the manifest " +
    "above is the scene, and a host's own replace can leave an earlier scene's files " +
    `here, such as its body files and manifest.json.prev): ${files.join(", ")}`;
  if (unnamed.length > 0) {
    listing +=
      "\nNot named by the manifest (leftovers, or companion files such as output.step, " +
      "a graph's .sqlite and annotations.json): " +
      unnamed.join(", ");
  }

  return {
    content: [
      {
        type: "text" as const,
        text: `Current scene:\n${JSON.stringify(manifest, null, 2)}\n\n${listing}`,
      },
    ],
  };
}

// ── get_script ──────────────────────────────────────────────────────────────

export async function getScript(): Promise<{
  content: Array<{ type: "text"; text: string }>;
}> {
  if (lastScriptCode === undefined) {
    return {
      content: [
        {
          type: "text" as const,
          text: "No script has been executed in this session. Call execute_script first.",
        },
      ],
    };
  }
  return {
    content: [{ type: "text" as const, text: lastScriptCode }],
  };
}

// ── export_model ────────────────────────────────────────────────────────────

export async function exportModel(): Promise<{
  content: Array<{ type: "text"; text: string }>;
}> {
  const dir = outputDir();
  if (!existsSync(dir)) {
    return {
      content: [
        { type: "text" as const, text: "No output directory found. Run execute_script first." },
      ],
    };
  }

  const files = await readdir(dir);
  const modelFiles = files.filter(
    (f) =>
      f.endsWith(".step") ||
      f.endsWith(".brep") ||
      f.endsWith(".stl") ||
      f.endsWith(".obj") ||
      f.endsWith(".json")
  );

  if (modelFiles.length === 0) {
    return {
      content: [{ type: "text" as const, text: "No model files found in output." }],
    };
  }

  const paths = modelFiles.map((f) => join(dir, f));
  return {
    content: [
      {
        type: "text" as const,
        text: `Exported model files:\n${paths.join("\n")}`,
      },
    ],
  };
}

// ── get_api_reference ───────────────────────────────────────────────────────

export async function getApiReference(
  category: string
): Promise<{ content: Array<{ type: "text"; text: string }> }> {
  if (category === "all") {
    const all = Object.entries(API_REFERENCE)
      .map(([cat, ref]) => `## ${cat}\n${ref}`)
      .join("\n\n");
    return { content: [{ type: "text" as const, text: all }] };
  }

  const ref = API_REFERENCE[category];
  if (!ref) {
    return {
      content: [
        {
          type: "text" as const,
          text: `Unknown category: ${category}. Available: ${Object.keys(API_REFERENCE).join(", ")}`,
        },
      ],
    };
  }

  return { content: [{ type: "text" as const, text: ref }] };
}
