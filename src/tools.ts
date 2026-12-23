import { readFile, readdir, writeFile, unlink } from "fs/promises";
import { existsSync } from "fs";
import { join } from "path";
import { outputDir, manifestPath, scriptEnvironment, tempScriptPath } from "./paths.js";
import { API_REFERENCE } from "./api-reference.js";
import { ScriptLockTimeout, withScriptLock } from "./script-lock.js";
import { limitedExec, RunNotEnded } from "./limited-exec.js";
import {
  ensureScriptWorkspace,
  filterBuildOutput,
  resolveOcctkit,
  type ScriptLimits,
} from "./occtkit.js";
import {
  getServeProcess,
  serveDisabled,
  type ServeEnvelope,
} from "./occtkit-serve.js";
import { nameKey } from "./names.js";
import { snapshotScene } from "./scene-history.js";
import { dropReplacedSceneRecords, markScene, type SceneMark } from "./scene-sidecars.js";

/** The limit on one script run once the script workspace is built: compiling the script and running it. */
export const SCRIPT_RUN_TIMEOUT_MS = 120_000;

/** The lock files the Swift server keeps in the scene directory, which `get_scene` leaves out of its listing. */
const SIDECAR_LOCKS = new Set([
  "manifest.lock",
  "annotations.lock",
  "zones.lock",
  "provenance.lock",
]);

/** Source of the most recent script run in this MCP session, for `get_script`. */
let lastScriptCode: string | undefined;

// ── execute_script ──────────────────────────────────────────────────────────

type ToolResult = { content: Array<{ type: "text"; text: string }> };

/** The result for a script that never got to run. */
function notRun(err: unknown): ToolResult {
  const msg = err instanceof Error ? err.message : String(err);
  return { content: [{ type: "text" as const, text: `Script failed.\n\n${msg}` }] };
}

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
    // No occtkit at all is the tool's own error, not a failed script, so it is thrown from here.
    await resolveOcctkit();
    // Built first, under its own limit, so the build is not inside the run limit (#339). A failure
    // here is reported as the workspace's: the caller's script has not been compiled yet.
    try {
      await ensureScriptWorkspace(limits.buildTimeoutMs, limits.lockWaitMs);
    } catch (err) {
      return notRun(err);
    }
    // The workspace is this call's alone from here until its run has been reported, the one-shot
    // fallback included (#343). Reading the manifest is inside too, so it is this run's.
    return await withScriptLock(async (lockFd) => {
      // Taken after the waits, which can take minutes: other tools can change the scene meanwhile.
      await snapshotScene();
      // What the scene is before the run, to tell afterwards whether the run replaced it (#403).
      const before = markScene();

      if (!serveDisabled()) {
        const serve = getServeProcess();
        if (serve.isSupported()) {
          try {
            const env = await serve.send(scriptPath, runTimeoutMs, lockFd);
            return await formatServeResult(env, before, description);
          } catch (err) {
            // A second run beside processes that would not end is what the lock is there to prevent.
            // The run may have written its manifest before it was given up on.
            if (err instanceof RunNotEnded) return warned(notRun(err), await sidecarWarnings(before));
            const msg = err instanceof Error ? err.message : String(err);
            process.stderr.write(
              `[occtmcp] serve mode failed (${msg}); falling back to one-shot occtkit run\n`
            );
          }
        }
      }
      return await executeOneShot(scriptPath, runTimeoutMs, lockFd, before, description);
    }, limits.lockWaitMs);
  } catch (err) {
    if (err instanceof ScriptLockTimeout) return notRun(err);
    throw err;
  } finally {
    await unlink(scriptPath).catch(() => {});
  }
}

/**
 * What the sidecars could not be cleaned of once a run has ended, as a `Warnings:` section, or an
 * empty string. A run that replaced the scene leaves the records of the bodies that are gone, which
 * go here, whether the script then failed or not: the scene is the manifest the run wrote (#403).
 */
async function sidecarWarnings(before: SceneMark): Promise<string> {
  const warnings = await dropReplacedSceneRecords(before);
  return warnings.length === 0 ? "" : `\n\nWarnings:\n${warnings.join("\n")}`;
}

/** `result` with `warnings` after its text. */
function warned(result: ToolResult, warnings: string): ToolResult {
  return { content: [{ type: "text" as const, text: result.content[0]!.text + warnings }] };
}

async function formatServeResult(
  env: ServeEnvelope,
  before: SceneMark,
  description?: string
): Promise<ToolResult> {
  const combined = [env.stdout, env.stderr].filter(Boolean).join("\n");
  const filtered = filterBuildOutput(combined);
  const warnings = await sidecarWarnings(before);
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
          text: `Script executed successfully.${description ? ` (${description})` : ""}\n\nOutput:\n${filtered || "(no output)"}${warnings}${manifest}`,
        },
      ],
    };
  }
  const errorTail = env.error ? (filtered ? `\n\n${env.error}` : env.error) : "";
  return {
    content: [
      {
        type: "text" as const,
        text: (`Script failed.\n\n${filtered}${errorTail}`.trim() || "Unknown error") + warnings,
      },
    ],
  };
}

async function executeOneShot(
  scriptPath: string,
  timeoutMs: number,
  lockFd: number | undefined,
  before: SceneMark,
  description?: string
): Promise<ToolResult> {
  const oc = await resolveOcctkit();
  try {
    const { stdout, stderr } = await limitedExec.execFile(
      oc.command,
      [...oc.baseArgs, "run", scriptPath],
      {
        cwd: oc.cwd,
        env: scriptEnvironment(),
        timeout: timeoutMs,
        maxBuffer: 10 * 1024 * 1024,
        run: { lockFd },
      }
    );

    const filteredStdout = filterBuildOutput(stdout || "");
    const filteredStderr = filterBuildOutput(stderr || "");
    const output = [filteredStdout, filteredStderr].filter(Boolean).join("\n").trim();
    const warnings = await sidecarWarnings(before);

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
          text: `Script executed successfully.${description ? ` (${description})` : ""}\n\nOutput:\n${output || "(no output)"}${warnings}${manifest}`,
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
          text: `Script failed.\n\n${output}${await sidecarWarnings(before)}`,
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
  const files = existsSync(dir)
    ? (await readdir(dir)).filter((f) => !SIDECAR_LOCKS.has(f)).sort()
    : [];
  // A file is the one the manifest names however its name is spelled: the directory lists a name the
  // way the volume stores it (#392).
  const named = new Set<string>([
    ...((manifest.bodies ?? []) as Array<{ file?: string }>).map((b) => nameKey(b.file ?? "")),
    ...((manifest.graphs ?? []) as Array<{ file?: string }>).map((g) => nameKey(g.file ?? "")),
  ]);
  const unnamed = files.filter((f) => f !== "manifest.json" && !named.has(nameKey(f)));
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
