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
 *   through can go, and leaves what it points at. Nor if it is not inside the scene directory, or is
 *   one of the files the scene keeps (SecondMouseAU/OCCTMCP#391): a manifest another program wrote
 *   can name either as a body's file.
 */

import { existsSync, lstatSync, readlinkSync, realpathSync, statSync, unlinkSync } from "fs";
import { basename, dirname, isAbsolute, join, resolve, sep } from "path";
import { getSystemErrorMap } from "util";
import { outputDir } from "./paths.js";

type SceneFile = { id?: string; file: string };

/**
 * What of a manifest decides which files are the scene's. `graphs` is as loose as the manifests of
 * other programs are: an entry that is not a graph with a file is passed over.
 */
export type SceneFiles = { bodies: Array<SceneFile & { format?: string }>; graphs?: unknown[] };

/** The SQLite export beside a graph's file, which belongs to the graph. */
const companionOf = (file: string): string => file.replace(/\.[^./]*$/, "") + ".sqlite";

/** The entries of the manifest's graphs that name a file. */
function graphsOf(scene: SceneFiles | undefined): SceneFile[] {
  return (scene?.graphs ?? []).filter(
    (g): g is SceneFile => typeof g === "object" && g !== null && typeof (g as SceneFile).file === "string"
  );
}

/**
 * The files OCCTMCP and an embedding host keep in the scene directory, in lower case. The match
 * ignores case because the scene may sit on a volume that does. The Swift server's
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
  // A missing file is matched without case: the volume cannot be asked.
  if (!existsSync(path)) return stored.toLowerCase() === written.toLowerCase();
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
    if (namesFile(graph.file, written, inode) || namesFile(companionOf(graph.file), written, inode)) {
      return { kind: "graph", graph };
    }
  }
  const directory = storedPath(outputDir());
  const prefix = directory.toLowerCase() + sep;
  const lowered = written.toLowerCase();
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

/**
 * The place a directory entry is: its directory looked up as the kernel does, links followed and a
 * `..` after a link the parent of what the link points at, and its own name left as it is. `path`
 * is not tidied first, since `a/link/../x` is not `a/x`. Undefined when the directory is not there.
 */
function entry(path: string): string | undefined {
  let whole = path;
  while (whole.length > 1 && (whole.endsWith("/") || whole.endsWith(sep))) whole = whole.slice(0, -1);
  const directory = dirname(whole);
  let stored: string;
  try {
    stored = realpathSync.native(directory);
  } catch (err) {
    const { code } = err as NodeJS.ErrnoException;
    if (code === "ENOENT" || code === "ENOTDIR") return undefined;
    // It cannot be looked up for another reason: whatever is done to the entry says why.
    stored = storedPath(directory);
  }
  return (stored.endsWith(sep) ? stored : stored + sep) + basename(whole);
}

/** What places are compared by: in lower case, and one spelling of what a volume takes as one name. */
const keyOf = (place: string): string => place.normalize("NFC").toLowerCase();

/** The longest chain of links followed, as the kernel's own limit. */
const MAX_LINKS = 40;

/**
 * Every place that reading `path` goes through, in lower case: its own, each symlink it passes
 * through and the file it ends at.
 */
export function placesRead(path: string): string[] {
  const places: string[] = [];
  let current = path;
  for (let hop = 0; hop < MAX_LINKS; hop++) {
    const place = entry(current);
    if (place === undefined) break;
    places.push(keyOf(place));
    let target: string;
    try {
      target = readlinkSync(place);
    } catch {
      break;
    }
    current = isAbsolute(target) ? target : dirname(place) + sep + target;
  }
  return places;
}

/** A file `deleteUnnamed` did not delete, and why. */
export type Leftover = { file: string; reason: string };

/** Why a file outside the scene directory is not deleted. The Swift server's words, which a test holds equal. */
export const LEFT_OUTSIDE = "it is not inside the scene directory, so it was left alone";

/** Why a file the scene keeps is not deleted. The Swift server's words, which a test holds equal. */
export const LEFT_SIDECAR = "it is a file the scene keeps, so it was left alone";

/**
 * The sentences that say which files stayed, each led by a space so that they follow a tool's answer.
 * `owner` says whose files they are: "a removed body". The Swift server's `SceneFiles.leftoverNote`.
 */
export function leftoverNote(left: Leftover[], owner: string): string {
  return left
    .map(({ file, reason }) => ` Could not remove ${file === "" ? '""' : file}, a file of ${owner}: ${reason}.`)
    .join("");
}

/**
 * What `strerror` says of the errors a delete can meet, as the Swift server (macOS) words them. Node's
 * own text is libuv's, which differs ("name too long").
 */
const STRERROR: Readonly<Record<string, string>> = {
  EACCES: "Permission denied",
  EPERM: "Operation not permitted",
  EROFS: "Read-only file system",
  EBUSY: "Resource busy",
  EIO: "Input/output error",
  EISDIR: "Is a directory",
  ENOTEMPTY: "Directory not empty",
  ENAMETOOLONG: "File name too long",
  ELOOP: "Too many levels of symbolic links",
  EXDEV: "Cross-device link",
  EMFILE: "Too many open files",
  ENFILE: "Too many open files in system",
  ETXTBSY: "Text file busy",
};

/** What the system says of a failed delete, in the words `strerror` has for it: "Permission denied". */
function failureReason(err: unknown): string {
  const { code, errno, message } = err as NodeJS.ErrnoException;
  if (code !== undefined && STRERROR[code] !== undefined) return STRERROR[code];
  const text = (errno === undefined ? undefined : getSystemErrorMap().get(errno)?.[1]) ?? message;
  return text.charAt(0).toUpperCase() + text.slice(1);
}

/** Whether something is at the directory entry `place`, a link counting as what it is. */
function isThere(place: string): boolean {
  try {
    lstatSync(place);
    return true;
  } catch (err) {
    const { code } = err as NodeJS.ErrnoException;
    return code !== "ENOENT" && code !== "ENOTDIR";
  }
}

/** The device and file number of the directory entry `place`, a link counting as what it is. */
function entryInode(place: string): string | undefined {
  try {
    const { dev, ino } = lstatSync(place, { bigint: true });
    return `${dev}:${ino}`;
  } catch {
    return undefined;
  }
}

/**
 * Why the entry at `place` (as `entry` gives it) may not be deleted, undefined when it may.
 *
 * It is kept if it is not inside `scene` (the scene directory, as `storedPath` gives it), by the
 * directory it is in with links followed and not by its name: a link in the scene to a file outside
 * is an entry of the scene, and goes. A name that is the directory itself, or its parent, is not a
 * file inside it. It is also kept if it is a file the scene keeps: a sidecar, by its name or, where
 * the volume gives one file more names than that, by being the same entry; or anything inside a
 * directory that a viewport host reads. The files that a write refuses, `sceneFileAt`.
 */
function whyKept(place: string, scene: string): string | undefined {
  const name = basename(place);
  const directory = dirname(place);
  const inside = directory === scene || directory.startsWith(scene + sep);
  if (name === "" || name === "." || name === ".." || !inside) return LEFT_OUTSIDE;
  if (directory === scene) {
    if (SCENE_SIDECARS.has(name.toLowerCase())) return LEFT_SIDECAR;
    const own = entryInode(place);
    if (own !== undefined && [...SCENE_SIDECARS].some((sidecar) => entryInode(join(scene, sidecar)) === own)) {
      return LEFT_SIDECAR;
    }
  } else {
    const top = directory.slice(scene.length + 1).split(sep)[0].toLowerCase();
    if (HOST_DIRECTORIES.includes(top)) return LEFT_SIDECAR;
  }
  return undefined;
}

/**
 * Deletes each of `files` of the scene directory that no body or graph of `scene` reads through, by
 * where it really is and ignoring case, as the Swift server does (#375, #385). A file a body reads
 * through a symlink, or through a chain of them, is kept; a link no body reads through is removed
 * and leaves what it points at. `unlink` and not a recursive remove: a body with an empty file name
 * would name the scene directory.
 *
 * A file that is not inside the scene directory, or is one the scene keeps, is left alone, though a
 * manifest names it (#391). The entry that is checked is the one that is unlinked: the directory it
 * is in with its links followed, and its own name. A file named twice is named once.
 *
 * @returns The files that stayed though no body reads through them, with why. A file that is
 *   already gone is what was wanted, and is not one.
 */
export function deleteUnnamed(scene: SceneFiles, files: string[]): Leftover[] {
  const at = (file: string): string => {
    const directory = outputDir();
    return (directory.endsWith(sep) ? directory : directory + sep) + file;
  };
  // A graph's SQLite export is the graph's, as a write to it is refused.
  const named = [...scene.bodies, ...graphsOf(scene).flatMap((g) => [g, { file: companionOf(g.file) }])];
  const read = new Set(named.flatMap((b) => (typeof b.file === "string" ? placesRead(at(b.file)) : [])));
  const left: Leftover[] = [];
  const done = new Set<string>();
  const directory = storedPath(outputDir());
  for (const file of files) {
    // A manifest another program wrote can hold a body with no file, and this runs after the write.
    if (typeof file !== "string") continue;
    const place = entry(at(file));
    if (place === undefined || !isThere(place) || read.has(keyOf(place)) || done.has(keyOf(place))) continue;
    done.add(keyOf(place));
    const reason = whyKept(place, directory);
    if (reason !== undefined) {
      left.push({ file, reason });
      continue;
    }
    try {
      unlinkSync(place);
    } catch (err) {
      if ((err as NodeJS.ErrnoException).code !== "ENOENT") left.push({ file, reason: failureReason(err) });
    }
  }
  return left;
}
