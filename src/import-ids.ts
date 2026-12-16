/**
 * The ids `import_file` and `read_brep` give what they import (SecondMouseAU/OCCTMCP#378,
 * SecondMouseAU/OCCTMCP#387).
 *
 * `occtkit import` names its bodies `<idPrefix>_0`, `_1` and so on, and `occtkit load-brep` names
 * its one body after the file or the prefix, whatever the scene already holds, so a second import of
 * a thing had the first one's ids. The Swift server names a body `<idPrefix>`, then `<idPrefix>_1`,
 * `<idPrefix>_2` (`SceneBodies.add`), and these do the same for the verbs' names. A STEP assembly
 * read with `preserveAssembly`, which only this server offers, keeps the verb's numbers.
 */

import { basename, extname } from "path";
import { idKey } from "./names.js";

/** The prefix of an import's ids when `idPrefix` is left out, the Swift server's too. */
export const DEFAULT_PREFIX = "imported";

/** Gives the id that a staged id goes into the scene under. */
export type Renaming = (id: string) => string;

/** A node of `occtkit import`'s STEP assembly tree. One with no shape has no body. */
type Node = { id?: string; children?: Node[] };

/** What the two verbs report that names an id. */
type Report = { addedBodyIds?: string[]; bodyId?: string; assembly?: { components?: Node[] } | null };

const NUMBERED = /^(.*)_(\d+)$/s;

function everyNode(nodes: Node[] = []): Node[] {
  return nodes.flatMap((node) => [node, ...everyNode(node.children)]);
}

/**
 * The verb's report and where it is in what the verb printed. OCCT writes messages of its own to
 * stdout, coloured, around the report (reading an OBJ does), and a message may hold braces. So the
 * report is the first JSON between two braces that reports a body.
 */
function found(stdout: string): { report: Report; start: number; end: number } | undefined {
  for (let start = stdout.indexOf("{"); start >= 0; start = stdout.indexOf("{", start + 1)) {
    let close = stdout.lastIndexOf("}");
    for (; close > start; close = stdout.lastIndexOf("}", close - 1)) {
      try {
        const report = JSON.parse(stdout.slice(start, close + 1)) as Report;
        if (report.addedBodyIds || report.bodyId !== undefined) {
          return { report, start, end: close + 1 };
        }
      } catch {
        // A brace of a message, or one inside the report.
      }
    }
  }
  return undefined;
}

/**
 * For `occtkit import`. When the scene has any id of the import, a body's or a tree node's, every
 * `<prefix>_<n>` of the import moves up by the smallest number that leaves all of them free. A STEP
 * assembly's nodes keep their order and stay apart, and none takes the id of another import's body,
 * the node with no body of its own included. An id is the scene's however it is spelled: ids that
 * are canonically equal are one (#392).
 */
export function shiftedNumbers(
  sceneIds: ReadonlySet<string>,
  bodyIds: string[],
  stdout: string
): Renaming {
  const known = new Set([...sceneIds].map(idKey));
  const move = (id: string, by: number) =>
    id.replace(NUMBERED, (_, prefix: string, n: string) => `${prefix}_${Number(n) + by}`);
  const nodeIds = everyNode(found(stdout)?.report.assembly?.components).map((node) => node.id ?? "");
  // Only an id with a number moves, so only those can be asked to come free.
  const numbered = [...bodyIds, ...nodeIds].filter((id) => NUMBERED.test(id));
  if (!numbered.some((id) => known.has(idKey(id)))) return (id) => id;
  let by = 1;
  while (numbered.some((id) => known.has(idKey(move(id, by))))) by++;
  return (id) => move(id, by);
}

/**
 * A whole name, as the Swift server gives one: `<name>`, then `<name>_1`, `<name>_2`, the first that
 * is not taken. A name is taken by a body's id, and by a body's file, which a name would be written
 * over (compared without regard to case, as a volume may).
 */
export function nextFreeName(isTaken: (name: string) => boolean): Renaming {
  return (id) => {
    let name = id;
    for (let n = 1; isTaken(name); n++) name = `${id}_${n}`;
    return name;
  };
}

/**
 * The names a scene gives what `occtkit import` made, for an import with `prefix`. A single body is
 * `<prefix>_0` to the verb and `<prefix>` to the Swift server, so it takes the name the Swift server
 * would; a STEP assembly's tree keeps the verb's numbers, moved up together. Without
 * `preserveAssembly` the verb makes exactly one body, `<prefix>_0` (`Commands/Import.swift`), so no
 * other id needs a new name.
 */
export function importedNames(
  isTaken: (name: string) => boolean,
  sceneIds: ReadonlySet<string>,
  prefix: string,
  bodyIds: string[],
  stdout: string
): Renaming {
  if (found(stdout)?.report.assembly) return shiftedNumbers(sceneIds, bodyIds, stdout);
  const free = nextFreeName(isTaken);
  return (id) => (id === `${prefix}_0` ? free(prefix) : id);
}

/**
 * The id `read_brep` gives a BREP when no `bodyId` is sent: the file's name without its extension, or
 * `imported` when that is empty. `occtkit load-brep` cuts the name at its first dot instead, so a
 * file called `plate.v2.brep` was `plate` here and is `plate.v2` in the Swift server.
 */
export function defaultBodyId(path: string): string {
  const name = basename(path);
  const ext = extname(name);
  // A name that ends in a dot has no extension to remove.
  const stem = ext === "." ? name : basename(name, ext);
  return stem === "" ? DEFAULT_PREFIX : stem;
}

/** What the verb printed, with each id in its report as the scene got it. */
export function renamedReport(stdout: string, rename: Renaming): string {
  const at = found(stdout);
  if (!at) return stdout;
  const { report, start, end } = at;
  const before = JSON.stringify(report);
  if (report.addedBodyIds) report.addedBodyIds = report.addedBodyIds.map(rename);
  if (report.bodyId !== undefined) report.bodyId = rename(report.bodyId);
  for (const node of everyNode(report.assembly?.components)) {
    if (node.id !== undefined) node.id = rename(node.id);
  }
  // Left as the verb printed it when no id changed.
  if (JSON.stringify(report) === before) return stdout;
  return stdout.slice(0, start) + JSON.stringify(report, null, 2) + stdout.slice(end);
}
