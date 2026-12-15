/**
 * The ids `import_file` gives what it imports (SecondMouseAU/OCCTMCP#378).
 *
 * `occtkit import` names its bodies `<idPrefix>_0`, `_1` and so on, and `occtkit load-brep` names
 * its one body after the file or the prefix, whatever the scene already holds, so a second import of
 * a thing had the first one's ids. The Swift server numbers a second import past the first
 * (`SceneBodies.add`), and these do the same for the verbs' names.
 */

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

function parsed(stdout: string): Report | undefined {
  try {
    return JSON.parse(stdout) as Report;
  } catch {
    return undefined;
  }
}

/**
 * For `occtkit import`. When the scene has any id of the import, a body's or a tree node's, every
 * `<prefix>_<n>` of the import moves up by the smallest number that leaves all of them free. A STEP
 * assembly's nodes keep their order and stay apart, and none takes the id of another import's body,
 * the node with no body of its own included.
 */
export function shiftedNumbers(
  sceneIds: ReadonlySet<string>,
  bodyIds: string[],
  stdout: string
): Renaming {
  const move = (id: string, by: number) =>
    id.replace(NUMBERED, (_, prefix: string, n: string) => `${prefix}_${Number(n) + by}`);
  const nodeIds = everyNode(parsed(stdout)?.assembly?.components).map((node) => node.id ?? "");
  // Only an id with a number moves, so only those can be asked to come free.
  const numbered = [...bodyIds, ...nodeIds].filter((id) => NUMBERED.test(id));
  if (!numbered.some((id) => sceneIds.has(id))) return (id) => id;
  let by = 1;
  while (numbered.some((id) => sceneIds.has(move(id, by)))) by++;
  return (id) => move(id, by);
}

/** For `occtkit load-brep`, whose one id is a whole name: `<id>`, then `<id>_1`, `<id>_2`. */
export function nextFreeName(sceneIds: ReadonlySet<string>): Renaming {
  return (id) => {
    let name = id;
    for (let n = 1; sceneIds.has(name); n++) name = `${id}_${n}`;
    return name;
  };
}

/** The verb's report with each id as the scene got it. */
export function renamedReport(stdout: string, rename: Renaming): string {
  const report = parsed(stdout);
  if (!report) return stdout;
  const before = JSON.stringify(report);
  if (report.addedBodyIds) report.addedBodyIds = report.addedBodyIds.map(rename);
  if (report.bodyId !== undefined) report.bodyId = rename(report.bodyId);
  for (const node of everyNode(report.assembly?.components)) {
    if (node.id !== undefined) node.id = rename(node.id);
  }
  // Left as the verb printed it when no id changed.
  return JSON.stringify(report) === before ? stdout : JSON.stringify(report, null, 2);
}
