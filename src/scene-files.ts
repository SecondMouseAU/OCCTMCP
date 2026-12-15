/**
 * Which files of the scene directory belong to the scene (SecondMouseAU/OCCTMCP#384, #385).
 *
 * A file the manifest names is never overwritten or deleted by anything but the edit rules, so every
 * tool that writes to a caller's path, and every delete of a body's file, asks here. Paths are
 * compared by where they really are: links followed, the volume's spelling of a name, and a second
 * name of the same file. This is the Swift server's `SceneFiles` and `BodyFileEdit.storedPath`, with
 * the same rules.
 *
 * Two questions, two rules:
 *
 * - May a write land on `path`? Not if the file it ends at is a body's, a graph's or a sidecar's
 *   file, or another name of one of them (`sceneFileAt`).
 * - May the file `f` be deleted? Not if a body reads through it: `f` is the body's file, or a link on
 *   the way to it, or the file it ends at (`deleteUnnamed`). A link that a body does not read
 *   through can go, and leaves what it points at.
 */

import { existsSync, readlinkSync, realpathSync, statSync, unlinkSync } from "fs";
import { basename, dirname, isAbsolute, join, resolve, sep } from "path";
import { fileKey } from "./names.js";
import { outputDir } from "./paths.js";

type SceneFile = { id?: string; file: string };

/**
 * What of a manifest decides which files are the scene's. `graphs` is as loose as the manifests of
 * other programs are: an entry that is not a graph with a file is passed over.
 */
export type SceneFiles = { bodies: Array<SceneFile & { format?: string }>; graphs?: unknown[] };

/** The entries of the manifest's graphs that name a file. */
function graphsOf(scene: SceneFiles | undefined): SceneFile[] {
  return (scene?.graphs ?? []).filter(
    (g): g is SceneFile => typeof g === "object" && g !== null && typeof (g as SceneFile).file === "string"
  );
}

/**
 * The files OCCTMCP and an embedding host keep in the scene directory, in lower case. The match
 * ignores case because the scene may sit on a volume that does, and takes two spellings of a name
 * for one (`fileKey`, #392). The Swift server's
 * `SceneFiles.sidecars`, which a test holds equal.
 */
export const SCENE_SIDECARS: ReadonlySet<string> = new Set([
  "annotations.json",
  "annotations.lock",
  "zones.json",
  "zones.lock",
  "provenance.json",
  "provenance.lock",
  "selection.json",
  "host.lock",
  "host.json",
  "manifest.json",
  "manifest.lock",
]);

/** Directories of the scene directory that a viewport host reads: nothing is written inside them. */
export const HOST_DIRECTORIES: readonly string[] = ["highlight_requests"];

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

export function inodeOf(path: string): string | undefined {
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

/** Whether `file` of the scene is the one at `written` (a stored path), or another name of it. */
function namesFile(file: string, written: string, inode: string | undefined): boolean {
  const path = join(outputDir(), file);
  const stored = storedPath(path);
  // A missing file is matched without case, and without the form of its name: the volume cannot be
  // asked (#392).
  if (!existsSync(path)) return fileKey(stored) === fileKey(written);
  return stored === written || (inode !== undefined && inodeOf(path) === inode);
}

/**
 * The bodies of `scene` whose file a write to `path` would land on, however `path` names it (#377).
 * With `hardLinks`, also those whose file is another name of the one at `path`, which a write into
 * the file changes and a rename over it does not.
 */
export function bodiesWrittenBy<S extends SceneFiles>(
  scene: S,
  path: string,
  { hardLinks = false }: { hardLinks?: boolean } = {}
): S["bodies"] {
  const written = storedPath(path);
  const inode = hardLinks ? inodeOf(path) : undefined;
  // A manifest another program wrote can hold a body with no file.
  return scene.bodies.filter((body) => typeof body.file === "string" && namesFile(body.file, written, inode));
}

/** What a write to a path would land on. */
export type SceneClaim =
  | { kind: "body"; body: SceneFiles["bodies"][number] }
  | { kind: "graph"; graph: SceneFile }
  | { kind: "sidecar"; name: string }
  | { kind: "host"; directory: string };

/** How a refusal names what `claim` is. */
export function describeClaim(claim: SceneClaim): string {
  switch (claim.kind) {
    case "body":
      return `the file of body "${claim.body.id ?? claim.body.file}"`;
    case "graph":
      return `the file of graph "${claim.graph.id ?? claim.graph.file}"`;
    case "sidecar":
      return `${claim.name}, a file the scene keeps`;
    case "host":
      return `inside ${claim.directory}/, which the viewport host reads`;
  }
}

/**
 * What a write to `path` would land on in the scene, undefined when it is none of the scene's files.
 *
 * A body's, a graph's (and the SQLite export beside it) or a sidecar's file, by the file it ends at
 * or, with `hardLinks`, by another name of one of them, and anything inside a host directory.
 * `scene` is undefined when there is no manifest, which leaves the sidecars and the host's
 * directories.
 */
export function sceneFileAt(
  scene: SceneFiles | undefined,
  path: string,
  { hardLinks = true }: { hardLinks?: boolean } = {}
): SceneClaim | undefined {
  const written = storedPath(path);
  const inode = hardLinks ? inodeOf(path) : undefined;
  for (const body of scene?.bodies ?? []) {
    if (typeof body.file === "string" && namesFile(body.file, written, inode)) return { kind: "body", body };
  }
  for (const graph of graphsOf(scene)) {
    const companion = graph.file.replace(/\.[^./]*$/, "") + ".sqlite";
    if (namesFile(graph.file, written, inode) || namesFile(companion, written, inode)) {
      return { kind: "graph", graph };
    }
  }
  const directory = storedPath(outputDir());
  const prefix = fileKey(directory) + sep;
  const lowered = fileKey(written);
  if (lowered.startsWith(prefix)) {
    const parts = lowered.slice(prefix.length).split(sep);
    if (parts.length === 1 && SCENE_SIDECARS.has(parts[0])) return { kind: "sidecar", name: parts[0] };
    const host = HOST_DIRECTORIES.find((name) => parts.length > 1 && parts[0] === name);
    if (host) return { kind: "host", directory: host };
  }
  if (inode !== undefined) {
    for (const name of SCENE_SIDECARS) {
      if (inodeOf(join(directory, name)) === inode) return { kind: "sidecar", name };
    }
  }
  return undefined;
}

/** The place a directory entry is: its directory's links followed, its own name left as it is. */
function entry(path: string): string {
  const absolute = resolve(path);
  return join(storedPath(dirname(absolute)), basename(absolute));
}

/** The longest chain of links followed, as the kernel's own limit. */
const MAX_LINKS = 40;

/**
 * Every place that reading `path` goes through, as `fileKey` has it (lower case, one form of a name):
 * its own, each symlink it passes through and the file it ends at.
 */
export function placesRead(path: string): string[] {
  const places: string[] = [];
  let current = resolve(path);
  for (let hop = 0; hop < MAX_LINKS; hop++) {
    const place = entry(current);
    places.push(fileKey(place));
    let target: string;
    try {
      target = readlinkSync(current);
    } catch {
      break;
    }
    current = isAbsolute(target) ? target : join(dirname(place), target);
  }
  return places;
}

/**
 * Deletes each of `files` of the scene directory that no body or graph of `scene` reads through, by
 * where it really is and ignoring case, as the Swift server does (#375, #385). A file a body reads
 * through a symlink, or through a chain of them, is kept; a link no body reads through is removed
 * and leaves what it points at. `unlink` and not a recursive remove: a body with an empty file name
 * would name the scene directory.
 */
export function deleteUnnamed(scene: SceneFiles, files: string[]): void {
  const read = new Set(
    [...scene.bodies, ...graphsOf(scene)].flatMap((b) =>
      typeof b.file === "string" ? placesRead(join(outputDir(), b.file)) : []
    )
  );
  for (const file of files) {
    // A manifest another program wrote can hold a body with no file, and this runs after the write.
    if (typeof file !== "string") continue;
    const path = join(outputDir(), file);
    if (read.has(fileKey(entry(path)))) continue;
    try {
      unlinkSync(path);
    } catch {
      // Already gone, or it will not go: the scene no longer names it.
    }
  }
}
