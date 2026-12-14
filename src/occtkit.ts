import { execFile } from "child_process";
import { existsSync } from "fs";
import { dirname, join } from "path";
import { fileURLToPath } from "url";
import { promisify } from "util";
import { unlink, writeFile } from "fs/promises";
import { limitedExec } from "./limited-exec.js";
import { SCRIPTS_PROJECT, scriptEnvironment, tempScriptPath } from "./paths.js";
import { ScriptLockTimeout, withScriptLock } from "./script-lock.js";

const execFileAsync = promisify(execFile);

export interface OcctkitInvocation {
  /** The executable to spawn. */
  command: string;
  /** Args prepended before the verb. Empty for PATH, `swift run …` for fallback. */
  baseArgs: string[];
  /** Working directory for the spawn (only set when using the sibling-repo fallback). */
  cwd?: string;
}

let cache: OcctkitInvocation | undefined;

/**
 * Invocation for a WASI build of occtkit (`OCCTMCP_OCCTKIT_WASM=<path to occtkit.wasm>`), run
 * through `wasi-run.js` on Node's own `node:wasi`. It lets the geometry verbs run where there is no
 * macOS `occtkit`, such as a Linux cloud session. The WASI build has no `run` (so no
 * `execute_script`), no `render-preview`, `graph-ml`, `graph-query` or `simplify-mesh`, and no
 * `--serve`; those tools fail with the verb's "Unknown subcommand" error.
 */
export function wasmInvocation(wasmPath: string): OcctkitInvocation {
  const runner = join(dirname(fileURLToPath(import.meta.url)), "wasi-run.js");
  return { command: process.execPath, baseArgs: ["--no-warnings", runner, wasmPath] };
}

async function onPath(): Promise<boolean> {
  try {
    await execFileAsync("which", ["occtkit"]);
    return true;
  } catch {
    return false;
  }
}

/**
 * Filter out noisy compiler warnings (OCCT bridge nullability warnings, etc.)
 * and keep only meaningful output: script print statements, build summary, errors.
 */
export function filterBuildOutput(raw: string): string {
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

/**
 * The limit on building the workspace `occtkit run` compiles scripts in. The first build compiles
 * OCCTSwift and everything under it, which takes several minutes on a clean machine; a later run
 * takes seconds.
 */
export const WORKSPACE_BUILD_TIMEOUT_MS = 600_000;

/** The limits a script run through `occtkit run` works under; they are overridden only by tests. */
export interface ScriptLimits {
  /** Building the script workspace, which the first script run on a machine has to wait for. */
  buildTimeoutMs?: number;
  /** The script run itself. */
  runTimeoutMs?: number;
  /** Waiting for another server's run to let go of the workspace, which counts against neither. */
  lockWaitMs?: number;
}

const WORKSPACE_SCRIPT = 'import OCCTSwift\nprint("occtmcp: script workspace ready")\n';

let workspaceBuild: Promise<void> | undefined;

/**
 * Builds the script workspace once, under its own limit, so that a script run after it is only
 * compiling the script (#338). `occtkit run` builds and runs in one process, so the build is paid by
 * whichever script comes first: a throwaway one comes first here, and the caller's own limit then
 * covers only its own work.
 *
 * The build is remembered for the life of the process. Callers that arrive while it is running wait
 * for it, and a failed build is forgotten so that the next call tries again. The limits of the call that
 * starts a build are the ones that apply to it: a caller that waits does not get its own.
 */
export function ensureScriptWorkspace(
  timeoutMs = WORKSPACE_BUILD_TIMEOUT_MS,
  lockWaitMs?: number
): Promise<void> {
  // The WASI occtkit has no `run`, so it has no workspace; the script's own run reports that.
  if (process.env.OCCTMCP_OCCTKIT_WASM) return Promise.resolve();
  workspaceBuild ??= buildScriptWorkspace(timeoutMs, lockWaitMs).catch((err: unknown) => {
    workspaceBuild = undefined;
    throw err;
  });
  return workspaceBuild;
}

async function buildScriptWorkspace(timeoutMs: number, lockWaitMs?: number): Promise<void> {
  const scriptPath = tempScriptPath();
  await writeFile(scriptPath, WORKSPACE_SCRIPT, "utf-8");
  try {
    const oc = await resolveOcctkit();
    await withScriptLock(
      (lockFd) =>
        limitedExec.execFile(oc.command, [...oc.baseArgs, "run", scriptPath], {
          cwd: oc.cwd,
          env: scriptEnvironment(),
          timeout: timeoutMs,
          maxBuffer: 10 * 1024 * 1024,
          run: { lockFd },
        }),
      lockWaitMs
    );
  } catch (err: unknown) {
    if (err instanceof ScriptLockTimeout) throw err; // nothing was built, so no build failed
    const e = err as { killed?: boolean; stdout?: string; stderr?: string; message?: string };
    if (e.killed) {
      throw new Error(
        `Building the script workspace did not finish within ${timeoutMs / 1000} s. Run the tool again to retry.`
      );
    }
    const printed = [e.stdout, e.stderr].map((s) => filterBuildOutput(s ?? "")).filter(Boolean).join("\n");
    throw new Error(`Building the script workspace failed.\n\n${printed || e.message || "Unknown error"}`);
  } finally {
    await unlink(scriptPath).catch(() => {});
  }
}

let siblingBuild: Promise<unknown> | undefined;

/**
 * Builds the sibling checkout's `occtkit`, once, under the build's own limit.
 *
 * `swift run` would otherwise build it inside the first call's limit, which is far shorter, and a limit
 * ends the build with the call (#350). A failed build is forgotten, so that the next call tries again.
 */
function buildSiblingOcctkit(): Promise<unknown> {
  siblingBuild ??= limitedExec
    .execFile("swift", ["build", "-c", "release", "--product", "occtkit"], {
      cwd: SCRIPTS_PROJECT,
      timeout: WORKSPACE_BUILD_TIMEOUT_MS,
      maxBuffer: 10 * 1024 * 1024,
    })
    .catch((err: unknown) => {
      siblingBuild = undefined;
      const e = err as { stdout?: string; stderr?: string; message?: string };
      const printed = [e.stdout, e.stderr].map((s) => filterBuildOutput(s ?? "")).filter(Boolean).join("\n");
      throw new Error(`Building occtkit in ${SCRIPTS_PROJECT} failed.\n\n${printed || e.message}`);
    });
  return siblingBuild;
}

export async function resolveOcctkit(): Promise<OcctkitInvocation> {
  const wasm = process.env.OCCTMCP_OCCTKIT_WASM;
  if (wasm) {
    if (!existsSync(wasm)) {
      throw new Error(`OCCTMCP_OCCTKIT_WASM is set but ${wasm} does not exist.`);
    }
    // Not cached: the variable can change between calls (tests toggle it) and building this is cheap.
    return wasmInvocation(wasm);
  }

  if (cache) return cache;

  if (await onPath()) {
    cache = { command: "occtkit", baseArgs: [] };
    return cache;
  }

  if (existsSync(join(SCRIPTS_PROJECT, "Package.swift"))) {
    await buildSiblingOcctkit();
    cache = {
      command: "swift",
      baseArgs: ["run", "-c", "release", "occtkit"],
      cwd: SCRIPTS_PROJECT,
    };
    return cache;
  }

  throw new Error(
    "occtkit not found. Install one of:\n" +
      "  • `make install` from ~/Projects/OCCTSwiftScripts (puts occtkit on $PATH)\n" +
      "  • clone OCCTSwiftScripts to ~/Projects/OCCTSwiftScripts so `swift run occtkit` is available\n" +
      "Requires OCCTSwiftScripts >= v0.5.0-rc.1."
  );
}
