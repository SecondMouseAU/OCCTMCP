/**
 * A file that a tool writes where its caller said (SecondMouseAU/OCCTMCP#384).
 *
 * A caller's path can be any path, the scene's files included, so every tool that writes to one goes
 * through `claimOutput`: it refuses a path that is a file of the scene (`sceneFileAt`), gives the
 * tool a file of its own to write instead, and moves that into place afterwards, taking
 * `manifest.lock` only for the look and the move and only where the path is in the scene directory.
 * Nothing is written to the path while the tool runs, so the lock is never held for a long write, a
 * reader never sees half of a file, and a path that becomes a body's file meanwhile is caught. An
 * output of several files (a text glTF and its buffer) is moved in one file after another, each
 * whole, after every path was looked at. This is the Swift server's `CallerOutput`.
 *
 * A tool that writes a path of its own choosing (a new body's file) does not belong here: it uses
 * `updateManifest`.
 */

import { randomUUID } from "crypto";
import { existsSync, mkdirSync, readdirSync, renameSync, rmSync, rmdirSync } from "fs";
import { basename, dirname, join, resolve } from "path";
import { currentScene, SceneRefusal, withSceneLock } from "./manifest-store.js";
import { sameId } from "./names.js";
import { describeClaim, isInSceneDirectory, sceneFileAt, storedPath, type SceneClaim, type SceneFiles } from "./scene-files.js";

export type CallerOutput = {
  /** The path the caller gave, made absolute against this server's working directory. */
  readonly path: string;
  /**
   * Where the tool writes instead: a file of this name in a directory made for this call, by
   * `stage()`.
   */
  readonly staged: string;
  /**
   * Makes the directory of `staged`, and the directory it is in (and the path's own, for a tool that
   * creates it), and answers `staged`.
   */
  stage(): string;
  /** Set when `path` is a body's file, for a tool that said it replaces one as an edit. */
  readonly body?: SceneFiles["bodies"][number];
  /**
   * Moves what the tool wrote into place, taking `manifest.lock` first when `path` is in the scene
   * directory. Answers why nothing was moved, or undefined when it was.
   */
  publish(): Promise<string | undefined>;
  /**
   * The move, for a caller that is already under `manifest.lock` with `scene` read there. Throws a
   * `SceneRefusal` when a path has become a file of the scene.
   */
  moveIn(scene: SceneFiles | undefined): void;
  /**
   * Removes what is left of the call's directory, and the directories `stage()` made for the path
   * if nothing was moved into them. Call it once the call is over, whatever came of it.
   */
  discard(): void;
};

/** The words of a refusal of a path that is a file of the scene. */
export function refusalOf(tool: string, argument: string, claim: SceneClaim): string {
  return (
    `${tool}: ${argument} is ${describeClaim(claim)}. A tool never writes over a file of the scene: ` +
    `give another ${argument}. Nothing was written.`
  );
}

/**
 * Claims `requested` for a tool's output: the path as a CallerOutput, or why the tool may not write
 * it. Make it before the tool's work, so that a call that cannot write is answered at once.
 *
 * A path whose directory is not there is refused, unless the tool says it makes the directory
 * (`createsDirectory`, as the Swift server's tools of that name do): nothing is made for a tool that
 * does not.
 *
 * With `editsBody` a path that is a body's file is allowed, for a tool that replaces the file as an
 * in-place edit does and makes the checks that takes (`requireUnchanged`); `body` is then set. Such
 * a tool renames over another name of the file, and a second name of a body's file is no matter to
 * it. Any other tool refuses a hard link as it refuses the file.
 */
export async function claimOutput(
  tool: string,
  argument: string,
  requested: string,
  { editsBody = false, createsDirectory = false }: { editsBody?: boolean; createsDirectory?: boolean } = {}
): Promise<CallerOutput | string> {
  const path = resolve(requested);
  const hardLinks = !editsBody;
  const read = await currentScene();
  // Without the manifest, no file in the scene directory is known to be safe to replace.
  if ("refusal" in read && isInSceneDirectory(path)) return read.refusal;
  const claim = sceneFileAt("scene" in read ? read.scene : undefined, path, { hardLinks });
  if (claim && !(editsBody && claim.kind === "body")) return refusalOf(tool, argument, claim);
  const claimedBody = claim?.kind === "body" ? claim.body : undefined;

  // The path followed, so that a symlink stays a symlink and the rename is on one volume.
  const target = storedPath(path);
  if (!createsDirectory && !existsSync(dirname(target))) {
    return `${tool}: the directory of ${argument}, ${dirname(path)}, does not exist. Nothing was written.`;
  }
  const area = join(dirname(target), `.${randomUUID()}.partial`);
  // The name the caller gave: a writer can go by its extension.
  const name = basename(path);
  // The directories of the path that `stage()` made, innermost first.
  const made: string[] = [];

  const moveIn = (scene: SceneFiles | undefined): void => {
    const moves = (existsSync(area) ? readdirSync(area) : []).map((file) => ({
      from: join(area, file),
      // The tool can write more than the one file: a text glTF names its buffer file after its output.
      to: file === name ? target : join(dirname(target), file),
    }));
    for (const { to } of moves) {
      const now = sceneFileAt(scene, to, { hardLinks });
      // A body's file is allowed only to the tool that said it edits that very body: a path that has
      // become another body's file since the claim was made is not.
      const isEdit = editsBody && now?.kind === "body" && claimedBody !== undefined && sameId(now.body.id, claimedBody.id);
      if (now && !isEdit) {
        throw new SceneRefusal(
          `${path} became ${describeClaim(now)} while the tool ran. Nothing was written: run it again.`
        );
      }
    }
    for (const { from, to } of moves) renameSync(from, to);
  };

  return {
    path,
    staged: join(area, name),
    stage() {
      for (let directory = dirname(target); !existsSync(directory); directory = dirname(directory)) {
        made.push(directory);
      }
      mkdirSync(area, { recursive: true });
      return join(area, name);
    },
    body: claimedBody,
    moveIn,
    async publish() {
      // Elsewhere nothing can take the path, but for a link in the scene to it, so no lock is taken.
      if (isInSceneDirectory(path)) return withSceneLock((scene) => moveIn(scene));
      try {
        const now = await currentScene();
        moveIn("scene" in now ? now.scene : undefined);
        return undefined;
      } catch (err) {
        if (err instanceof SceneRefusal) return err.message;
        throw err;
      }
    },
    discard() {
      rmSync(area, { recursive: true, force: true });
      for (const directory of made) {
        try {
          // Only an empty directory goes: one that took the file stays.
          rmdirSync(directory);
        } catch {
          return;
        }
      }
    },
  };
}
