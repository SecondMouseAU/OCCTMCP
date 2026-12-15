/**
 * The in-memory ring of earlier scenes that `compare_versions` diffs against. The Swift server's
 * `SceneHistory`.
 */

import { readFile } from "fs/promises";
import { existsSync } from "fs";
import { manifestPath } from "./paths.js";
import type { Manifest } from "./scene-tools.js";

const MAX_SNAPSHOTS = 10;

/** Earlier scenes, oldest first, as their manifests held them. */
export const history: Manifest[] = [];

export function pushSnapshot(m: Manifest): void {
  history.push(structuredClone(m));
  if (history.length > MAX_SNAPSHOTS) history.shift();
}

/**
 * Snapshot the current manifest into the history ring. No-op if the manifest
 * doesn't exist. Called by `executeScript` so each run leaves a checkpoint. A tool
 * that writes the manifest itself records the scene its change is made to, in
 * `updateManifest`.
 */
export async function snapshotScene(): Promise<void> {
  const mp = manifestPath();
  if (!existsSync(mp)) return;
  try {
    pushSnapshot(JSON.parse(await readFile(mp, "utf-8")));
  } catch {
    // ignore: a bad manifest at snapshot time is not the snapshotter's problem
  }
}

export function clearHistory(): void {
  history.length = 0;
}
