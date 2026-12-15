/**
 * How this server's tools write the scene (SecondMouseAU/OCCTMCP#355, #363).
 *
 * Other calls, and other servers on the same directory, can change the scene while a call is in
 * flight, so a manifest read earlier is never written back. The tool hands `updateManifest` its
 * change, which is made to the manifest as it is then, after checking again what the change depends
 * on. This is the Swift server's `ManifestStore.update`, with its lock and its messages.
 */

import { randomUUID } from "crypto";
import {
  existsSync,
  mkdirSync,
  readFileSync,
  realpathSync,
  renameSync,
  rmSync,
  statSync,
  unlinkSync,
  writeFileSync,
} from "fs";
import type { FileHandle } from "fs/promises";
import { basename, dirname, join, resolve, sep } from "path";
import { setTimeout as sleep } from "timers/promises";
import { manifestPath, outputDir } from "./paths.js";
import { pushSnapshot } from "./scene-history.js";
import { tryLock } from "./script-lock.js";

/** How long a write waits for another writer's `manifest.lock`, as long as the Swift server does. */
const LOCK_WAIT_MS = 30_000;

const NO_SCENE = "No scene loaded. Run execute_script first.";

type Scene = { timestamp: string; bodies: Array<{ id?: string; file: string }> };

/** A change that was not made. The message is the tool's answer. */
export class SceneRefusal extends Error {}

/**
 * The body `bodyId` of the scene being changed. A change takes what it copies from a source, such as
 * its colour and name, from this entry and not from the one read before the run.
 */
export function requireBody<S extends Scene>(scene: S, bodyId: string): S["bodies"][number] {
  const body = scene.bodies.find((b) => b.id === bodyId);
  if (!body) throw new SceneRefusal(`Body not found: ${bodyId}`);
  return body;
}

export function requireFreeId(scene: Scene, bodyId: string): void {
  if (scene.bodies.some((b) => b.id === bodyId)) {
    throw new SceneRefusal(`A body with id "${bodyId}" already exists.`);
  }
}

/**
 * For a change that replaces or deletes a body's file: the body must still name `file`, and the file
 * must still hold `madeFrom`, the bytes the result was made from. Otherwise what another call did to
 * the body would be lost.
 */
export function requireUnchanged<S extends Scene>(
  scene: S,
  bodyId: string,
  file: string,
  madeFrom: Buffer | null
): S["bodies"][number] {
  const body = requireBody(scene, bodyId);
  const path = join(outputDir(), file);
  const same =
    body.file === file &&
    madeFrom !== null &&
    existsSync(path) &&
    readFileSync(path).equals(madeFrom);
  if (!same) {
    throw new SceneRefusal(`Body "${bodyId}" changed while the tool ran. Nothing was written: run it again.`);
  }
  return body;
}

/** `path` with its symlinks followed and, where the volume ignores case, spelled as stored. */
export function storedPath(path: string): string {
  try {
    return realpathSync.native(path);
  } catch {
    // Nothing is there yet: go by the directory it would be in.
    const absolute = resolve(path);
    try {
      return join(realpathSync.native(dirname(absolute)), basename(absolute));
    } catch {
      return absolute;
    }
  }
}

function inodeOf(path: string): string | undefined {
  try {
    const { dev, ino } = statSync(path, { bigint: true });
    return `${dev}:${ino}`;
  } catch {
    return undefined;
  }
}

export function isInSceneDirectory(path: string): boolean {
  return storedPath(path).startsWith(storedPath(outputDir()) + sep);
}

/**
 * The bodies of `scene` whose file a write to `path` would land on, however `path` names it (#377).
 * With `hardLinks`, also those whose file is another name of the one at `path`, which a write into
 * the file changes and a rename over it does not.
 */
export function bodiesWrittenBy<S extends Scene>(
  scene: S,
  path: string,
  { hardLinks = false }: { hardLinks?: boolean } = {}
): S["bodies"] {
  const written = storedPath(path);
  const inode = hardLinks ? inodeOf(path) : undefined;
  return scene.bodies.filter((body) => {
    // A manifest another program wrote can hold a body with no file.
    if (typeof body.file !== "string") return false;
    const file = join(outputDir(), body.file);
    const stored = storedPath(file);
    // A missing file is matched without case: the volume cannot be asked.
    if (!existsSync(file)) return stored.toLowerCase() === written.toLowerCase();
    return stored === written || (inode !== undefined && inodeOf(file) === inode);
  });
}

/** Takes `manifest.lock`, or answers undefined where there is no flock(1) to take it with. */
async function lockManifest(path: string, waitMs: number): Promise<FileHandle | undefined> {
  const deadline = Date.now() + waitMs;
  for (;;) {
    try {
      const handle = await tryLock(path);
      if (handle) return handle;
    } catch (err) {
      if ((err as NodeJS.ErrnoException).code === "ENOENT") return undefined;
      throw err;
    }
    if (Date.now() >= deadline) throw new SceneRefusal(`Timed out waiting for the manifest lock ${path}.`);
    await sleep(20);
  }
}

/**
 * The manifest's text and what it holds, or why it cannot be parsed.
 *
 * A writer outside this server may write into the file without the lock, so a read can catch it half
 * done. It is read again for about a second before it is called malformed.
 */
async function readScene<M extends Scene>(path: string): Promise<{ raw: string; scene: M } | { reason: string }> {
  for (let attempt = 0; ; attempt++) {
    const raw = readFileSync(path, "utf-8");
    try {
      return { raw, scene: JSON.parse(raw) as M };
    } catch (err) {
      if (attempt === 50) return { reason: (err as Error).message };
      await sleep(20);
    }
  }
}

function unparsed(path: string, reason: string): string {
  return `Manifest ${path} exists but could not be parsed (${reason}). It was not modified.`;
}

/** The scene as it is now, none when there is no manifest, or why the manifest cannot be parsed. */
export async function currentScene<M extends Scene>(): Promise<{ scene?: M } | { refusal: string }> {
  const path = manifestPath();
  if (!existsSync(path)) return {};
  const read = await readScene<M>(path);
  return "reason" in read ? { refusal: unparsed(path, read.reason) } : { scene: read.scene };
}

/**
 * Runs `work` under `manifest.lock` on the scene as it is, and writes no manifest: for a write to
 * another file that has to know which files the scene's bodies have.
 *
 * Answers why `work` refused, or undefined when it did its work.
 */
export async function withSceneLock<M extends Scene>(
  work: (scene: M | undefined) => void
): Promise<string | undefined> {
  let lock: FileHandle | undefined;
  try {
    lock = await lockManifest(join(dirname(manifestPath()), "manifest.lock"), LOCK_WAIT_MS);
    const read = await currentScene<M>();
    if ("refusal" in read) return read.refusal;
    work(read.scene);
    return undefined;
  } catch (err) {
    if (err instanceof SceneRefusal) return err.message;
    throw err;
  } finally {
    await lock?.close();
  }
}

/** Writes beside `path` and renames over it, so that a reader never sees half a manifest. */
function replaceFile(path: string, contents: string): void {
  const temporary = `${path}.${randomUUID()}.tmp`;
  try {
    writeFileSync(temporary, contents, "utf-8");
    renameSync(temporary, path);
  } finally {
    rmSync(temporary, { force: true });
  }
}

/**
 * Deletes each of `files` that no body of `scene` names, ignoring case as the Swift server does,
 * since the scene may sit on a volume that does.
 */
function deleteUnnamed(scene: Scene, files: string[]): void {
  // `?.` because a manifest another program wrote can hold a body with no file, and this runs after
  // the write.
  const named = new Set(scene.bodies.map((b) => b.file?.toLowerCase()));
  for (const file of files) {
    if (named.has(file?.toLowerCase())) continue;
    try {
      unlinkSync(join(outputDir(), file));
    } catch {
      // Already gone, or it will not go: the scene no longer names it.
    }
  }
}

/**
 * Reads the manifest, has `change` alter it, and replaces it, all under `manifest.lock`.
 *
 * `change` is synchronous, so no other call in this process runs between the read and the write. It
 * also moves any file that goes into the scene with the change, and passes `drop` the file of any
 * body it takes out. Those are deleted once the manifest is written, so a failed write costs no
 * file, and before the lock is let go, so that no writer has taken the name meanwhile: the Swift
 * server's `SceneBodies.add` writes over a file that no body names.
 *
 * With `newScene` a manifest that is not there is made from it, as an import into an empty directory
 * needs. Without it that is a refusal.
 *
 * Answers why nothing was written, or undefined when the change was made, in which case
 * `compare_versions` gets the scene it was made to.
 */
export async function updateManifest<M extends Scene>(
  change: (scene: M, drop: (file: string) => void) => void,
  { lockWaitMs = LOCK_WAIT_MS, newScene }: { lockWaitMs?: number; newScene?: () => M } = {}
): Promise<string | undefined> {
  const path = manifestPath();
  // Before the lock, whose file goes in the same directory.
  if (newScene) mkdirSync(dirname(path), { recursive: true });
  else if (!existsSync(path)) return NO_SCENE;
  let lock: FileHandle | undefined;
  try {
    lock = await lockManifest(join(dirname(path), "manifest.lock"), lockWaitMs);
    let scene: M;
    let replaced: string | undefined;
    if (existsSync(path)) {
      const read = await readScene<M>(path);
      if ("reason" in read) return unparsed(path, read.reason);
      scene = read.scene;
      replaced = read.raw;
    } else if (newScene) {
      scene = newScene();
    } else {
      return NO_SCENE;
    }
    const dropped: string[] = [];
    change(scene, (file) => dropped.push(file));
    scene.timestamp = new Date().toISOString();
    replaceFile(path, JSON.stringify(scene, null, 2));
    deleteUnnamed(scene, dropped);
    // Parsed again: `change` has altered `scene`, and the snapshot is of the scene before it.
    if (replaced !== undefined) pushSnapshot(JSON.parse(replaced));
    return undefined;
  } catch (err) {
    if (err instanceof SceneRefusal) return err.message;
    throw err;
  } finally {
    await lock?.close();
  }
}
