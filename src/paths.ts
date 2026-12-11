import { homedir, tmpdir } from "os";
import { join, resolve } from "path";
import { existsSync } from "fs";
import { randomUUID } from "crypto";

/** Root of the OCCTSwiftScripts project — used as a fallback when occtkit is not on $PATH. */
export const SCRIPTS_PROJECT = join(homedir(), "Projects", "OCCTSwiftScripts");

/** Path for a fresh per-call script tempfile. */
export function tempScriptPath(): string {
  return join(tmpdir(), `occtmcp-script-${randomUUID()}.swift`);
}

/** Output directory — env override > iCloud Drive > local fallback. */
export function outputDir(): string {
  const override = process.env.OCCTMCP_OUTPUT_DIR;
  if (override) return override;

  const icloud = join(
    homedir(),
    "Library/Mobile Documents/com~apple~CloudDocs/OCCTSwiftScripts/output"
  );
  const local = join(homedir(), ".occtswift-scripts/output");

  // Check if iCloud container exists (parent of OCCTSwiftScripts)
  const icloudParent = join(
    homedir(),
    "Library/Mobile Documents/com~apple~CloudDocs"
  );
  if (existsSync(icloudParent)) {
    return icloud;
  }
  return local;
}

/**
 * The environment for an `occtkit run` child.
 *
 * The script it runs reads `OCCTSWIFT_OUTPUT_DIR`, not `OCCTMCP_OUTPUT_DIR`, so an override is handed
 * down under that name (#344), as an absolute path: the script runs in the workspace's directory, not
 * this process's. Without an override the environment is passed on as it is, and the child resolves
 * its own default. That is the one `outputDir` resolves unless `OCCTSWIFT_OUTPUT_DIR` is set, or
 * `$HOME` is not the account's home directory.
 */
export function scriptEnvironment(): NodeJS.ProcessEnv {
  const override = process.env.OCCTMCP_OUTPUT_DIR;
  if (!override) return process.env;
  return { ...process.env, OCCTSWIFT_OUTPUT_DIR: resolve(override) };
}

/** Path to the manifest.json trigger file. */
export function manifestPath(): string {
  return join(outputDir(), "manifest.json");
}
