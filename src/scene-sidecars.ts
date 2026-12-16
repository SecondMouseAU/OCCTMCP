/**
 * What a body leaves behind in the scene's sidecars when it goes or is renamed
 * (SecondMouseAU/OCCTMCP#393, #395, #399, #400).
 *
 * Only the Swift server writes `provenance.json`, `zones.json` and `annotations.json`, but a scene
 * directory can be used by both servers, so `remove_body`, `clear_scene`, `boolean_op` with
 * `removeInputs` (`dropSidecarRecords`) and `rename_body` (`renameSidecarRecords`) here change the
 * records of the body, by the Swift server's rules (`SceneSidecars.swift`, held equal by
 * tests/fixtures/removed-body-sidecars.json):
 *
 * - `provenance.json`: the record kept under the body's id; `clear_scene` deletes the file. A rename
 *   moves the record to the new id, and the records made from the body now say the new id.
 * - `zones.json`: every zone of the body; `clear_scene` empties the list. A rename gives the zones the
 *   new `bodyId`, and the new `zoneId` where it is the one a segmentation mints, `zone:<id>#<index>`.
 * - `annotations.json`: every dimension with an anchor on the body (`sel:<id>#...`, `pick:<id>#...`);
 *   `clear_scene` drops every dimension. A rename writes the new id into those anchors. Primitives
 *   belong to no body and stay: `remove_scene_annotation` removes them.
 *
 * Each file is changed as the Swift server's `SidecarFile` does: read, changed and written under its
 * own lock (`<name>.lock`, taken after the manifest's is let go and never together with it), nothing
 * is written when no record changes, and a file that is there and cannot be read is left as it is,
 * byte for byte, and named in a warning. A failure to change one file is a warning on the reply, not a
 * failed call: the manifest is already changed, and the other two files are still changed.
 *
 * What counts as a file that cannot be read is what the Swift server's decoders refuse, as far as
 * the shape of each record goes: the fields a record must have, and their types (`checkRecord`).
 * What is inside the fields (a zone's `fit`, a primitive's `params`) is not checked: this server
 * writes back what it read, not what it decoded, so it loses nothing it does not understand, and
 * the shared fixture's `unreadable` list holds the two servers to the same refusals.
 */

import { existsSync, readFileSync, rmSync } from "fs";
import { join } from "path";
import { lockManifest, replaceFile, SceneRefusal } from "./manifest-store.js";
import { idKey, sameId } from "./names.js";
import { outputDir } from "./paths.js";

/** How long a change waits for another writer's lock, as long as the Swift server's `SidecarFile`. */
const LOCK_WAIT_MS = 30_000;

/** A file that is there and cannot be read: it is not changed. */
class Unreadable extends Error {}

type Json = Record<string, unknown>;

function isObject(value: unknown): value is Json {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

/** What a field of a record is, as the Swift server's decoder needs it. */
type Kind = "string" | "integer" | "number" | "array" | "object" | "tagged";

/** What `Optional` fields may be besides their kind: absent, or null. */
const OPTIONAL = true;

function hasKind(value: unknown, kind: Kind): boolean {
  switch (kind) {
    case "string":
      return typeof value === "string";
    case "integer":
      // As Swift's `Int` reads it: 64 bits, so a number that rounds to 2^63 or more is not one.
      return typeof value === "number" && Number.isInteger(value) && value >= -(2 ** 63) && value < 2 ** 63;
    case "number":
      return typeof value === "number";
    case "array":
      return Array.isArray(value);
    case "object":
      return isObject(value);
    case "tagged":
      // An object with a string `kind`, which is what a Swift enum such as `TransformHint` is read from.
      return isObject(value) && typeof value.kind === "string";
  }
}

/**
 * Throws `Unreadable` unless `record` is an object with each of `fields` as its kind (an `OPTIONAL`
 * field may also be absent or null), which is what the Swift server's `Codable` type for it asks.
 */
function checkRecord(record: unknown, what: string, fields: Record<string, Kind | [Kind, typeof OPTIONAL]>): Json {
  if (!isObject(record)) throw new Unreadable(`${what} is not an object`);
  for (const [name, wanted] of Object.entries(fields)) {
    const [kind, optional] = Array.isArray(wanted) ? wanted : [wanted, false];
    const value = record[name];
    if (optional && (value === undefined || value === null)) continue;
    if (!hasKind(value, kind)) throw new Unreadable(`${what} has no ${kind} \`${name}\``);
  }
  return record;
}

/** What one sidecar needs to change the records of a body. */
type Sidecar = {
  name: "provenance" | "zones" | "annotations";
  /**
   * Drops the records of each of `bodyIds`, or of every body, from `document`. Answers whether any
   * went, and throws `Unreadable` for a document whose records it cannot tell apart.
   */
  drop(document: unknown, bodyIds: readonly string[] | undefined): boolean;
  /**
   * Gives the records of `from` to the body `to`, in `document`, after dropping those already under
   * `to`, which belong to a body that is gone (a rename is refused while the id is in use). Answers
   * whether anything changed, and throws `Unreadable` as `drop` does.
   */
  rename(document: unknown, from: string, to: string): boolean;
  /** Whether `clear_scene` deletes the file, as the Swift server does for `provenance.json`. */
  deletedWhenCleared: boolean;
};

const INT64_MIN = -(2n ** 63n);
const INT64_MAX = 2n ** 63n - 1n;

/** Whether `text` is an integer as Swift's `Int(_:)` reads it: an optional sign, ASCII digits, 64 bits. */
function readsAsInt(text: string): boolean {
  if (!/^[+-]?\d+$/.test(text)) return false;
  const value = BigInt(text);
  return value >= INT64_MIN && value <= INT64_MAX;
}

/**
 * What follows the id in `rawAnchor` when it is a selection or a picked point of the body `bodyId`,
 * as the Swift server reads it, and which of the two it is.
 */
function anchorTail(rawAnchor: string, bodyId: string): { kind: "sel" | "pick"; rest: string } | undefined {
  // Canonical equivalence, as the Swift server's `hasPrefix` reads it: the `#` after an id starts a
  // new character, so the form of the whole anchor is the form of its parts (SecondMouseAU/OCCTMCP#392).
  const anchor = rawAnchor.normalize("NFC");
  const id = idKey(bodyId);
  const sel = `sel:${id}#`;
  if (anchor.startsWith(sel)) {
    // What `TopologyAnchor.parse` accepts after the `#`: `body`, or `face[n]`, `edge[n]`, `vertex[n]`.
    const rest = anchor.slice(sel.length);
    if (rest === "body") return { kind: "sel", rest };
    const match = /^(face|edge|vertex)\[(.*)\]$/s.exec(rest);
    return match !== null && readsAsInt(match[2]) ? { kind: "sel", rest } : undefined;
  }
  const pick = `pick:${id}#`;
  if (anchor.startsWith(pick)) {
    const rest = anchor.slice(pick.length);
    return rest !== "" && !rest.includes("#") ? { kind: "pick", rest } : undefined;
  }
  return undefined;
}

/** Whether `anchor` is a selection or a picked point of the body `bodyId`, as the Swift server reads it. */
export function anchorNamesBody(rawAnchor: string, bodyId: string): boolean {
  return anchorTail(rawAnchor, bodyId) !== undefined;
}

/**
 * `anchor` with the body `bodyId` called `newBodyId`, or undefined when it names another body. Only
 * the id changes: `sel:a#face[1]` becomes `sel:b#face[1]`.
 */
export function renamedAnchor(rawAnchor: string, bodyId: string, newBodyId: string): string | undefined {
  const tail = anchorTail(rawAnchor, bodyId);
  return tail === undefined ? undefined : `${tail.kind}:${newBodyId}#${tail.rest}`;
}

/** Whether `id` is the id of any of `bodyIds`. */
function isAnyOf(id: string, bodyIds: readonly string[]): boolean {
  return bodyIds.some((bodyId) => sameId(id, bodyId));
}

/** The document as an object, or `Unreadable`. */
function objectOf(document: unknown): Json {
  if (!isObject(document)) throw new Unreadable("it is not a JSON object");
  return document;
}

/** The records of `provenance.json`, each checked. */
function provenanceRecords(document: unknown): Json {
  const records = objectOf(document);
  for (const [id, record] of Object.entries(records)) {
    checkRecord(record, `the record of "${id}"`, { sourceBodyId: "string", transform: "tagged" });
  }
  return records;
}

/** The zones of `zones.json`, each checked, and the document that holds them. */
function zoneRecords(document: unknown): { sidecar: Json; zones: Json[] } {
  const sidecar = objectOf(document);
  checkRecord(sidecar, "it", { version: "integer", zones: "array" });
  const zones = (sidecar.zones as unknown[]).map((zone) =>
    checkRecord(zone, "a zone", {
      zoneId: "string",
      bodyId: "string",
      index: "integer",
      triangleIndices: "array",
      areaMm2: "number",
      fit: "object",
      params: "object",
      meshSignature: "object",
    })
  );
  return { sidecar, zones };
}

/** The dimensions of `annotations.json`, each checked, with their anchors, and the document that holds them. */
function dimensionRecords(document: unknown): { sidecar: Json; dimensions: { record: Json; anchors: Json }[] } {
  const sidecar = objectOf(document);
  checkRecord(sidecar, "it", { version: "integer", dimensions: "array", primitives: "array" });
  const dimensions = (sidecar.dimensions as unknown[]).map((dimension) => {
    const record = checkRecord(dimension, "a dimension", {
      id: "string",
      kind: "string",
      anchors: "object",
      value: ["number", OPTIONAL],
      label: ["string", OPTIONAL],
      anchorPoints: ["array", OPTIONAL],
    });
    const anchors = record.anchors as Json;
    if (!Object.values(anchors).every((anchor) => typeof anchor === "string")) {
      throw new Unreadable("a dimension has an anchor that is not a string");
    }
    return { record, anchors };
  });
  return { sidecar, dimensions };
}

const SIDECARS: Sidecar[] = [
  {
    name: "provenance",
    deletedWhenCleared: true,
    drop(document, bodyIds) {
      const records = provenanceRecords(document);
      if (bodyIds === undefined) return Object.keys(records).length > 0;
      // A key is the body's when it is the same id up to canonical equivalence, as the Swift server's
      // dictionary takes it (SecondMouseAU/OCCTMCP#392).
      const owned = Object.keys(records).filter((id) => isAnyOf(id, bodyIds));
      for (const id of owned) delete records[id];
      return owned.length > 0;
    },
    rename(document, from, to) {
      const records = provenanceRecords(document);
      let changed = false;
      const moved = Object.keys(records).filter((id) => sameId(id, from));
      const stale = Object.keys(records).filter((id) => sameId(id, to));
      const record = moved.length > 0 ? records[moved[0]!] : undefined;
      for (const id of [...moved, ...stale]) {
        delete records[id];
        changed = true;
      }
      if (record !== undefined) records[to] = record;
      // The records made from the body now say the id it has.
      for (const made of Object.values(records)) {
        if (sameId((made as Json).sourceBodyId as string, from)) {
          (made as Json).sourceBodyId = to;
          changed = true;
        }
      }
      return changed;
    },
  },
  {
    name: "zones",
    deletedWhenCleared: false,
    drop(document, bodyIds) {
      const { sidecar, zones } = zoneRecords(document);
      const kept = zones.filter((zone) => bodyIds !== undefined && !isAnyOf(zone.bodyId as string, bodyIds));
      sidecar.zones = kept;
      return kept.length !== zones.length;
    },
    rename(document, from, to) {
      const { sidecar, zones } = zoneRecords(document);
      const kept = zones.filter((zone) => !sameId(zone.bodyId as string, to));
      let changed = kept.length !== zones.length;
      for (const zone of kept) {
        if (!sameId(zone.bodyId as string, from)) continue;
        // The id a segmentation mints follows the body; an id of another shape is kept.
        if (sameId(zone.zoneId as string, `zone:${from}#${zone.index}`)) zone.zoneId = `zone:${to}#${zone.index}`;
        zone.bodyId = to;
        changed = true;
      }
      sidecar.zones = kept;
      return changed;
    },
  },
  {
    name: "annotations",
    deletedWhenCleared: false,
    drop(document, bodyIds) {
      const { sidecar, dimensions } = dimensionRecords(document);
      const kept = dimensions.filter(
        ({ anchors }) =>
          bodyIds !== undefined &&
          !Object.values(anchors).some((anchor) => bodyIds.some((id) => anchorNamesBody(anchor as string, id)))
      );
      sidecar.dimensions = kept.map(({ record }) => record);
      return kept.length !== dimensions.length;
    },
    rename(document, from, to) {
      const { sidecar, dimensions } = dimensionRecords(document);
      const kept = dimensions.filter(
        ({ anchors }) => !Object.values(anchors).some((anchor) => anchorNamesBody(anchor as string, to))
      );
      let changed = kept.length !== dimensions.length;
      for (const { anchors } of kept) {
        for (const [role, anchor] of Object.entries(anchors)) {
          const renamed = renamedAnchor(anchor as string, from, to);
          if (renamed === undefined) continue;
          anchors[role] = renamed;
          changed = true;
        }
      }
      sidecar.dimensions = kept.map(({ record }) => record);
      return changed;
    },
  },
];

/**
 * The reason `path` cannot be changed, in the Swift server's words: `SidecarError.unreadable` for
 * `provenance.json` and `zones.json`, and `AnnotationsError.unreadable`, which words it a little
 * differently, for `annotations.json`. The fixture's `messages` holds both servers to them.
 */
function unreadable(sidecar: Sidecar, path: string, reason: string): string {
  if (sidecar.name === "annotations") {
    return `Annotations file ${path} exists but could not be read (${reason}). It was not modified.`;
  }
  return (
    `The ${sidecar.name} file ${path} exists but could not be read (${reason}). ` +
    "It was not modified. Fix or delete the file to go on."
  );
}

/**
 * Changes one sidecar with `edit`, which answers whether the records changed, and deletes the file
 * instead when `deleting` is set, once it has been read. Answers why it could not, or undefined.
 */
async function changeSidecar(
  sidecar: Sidecar,
  edit: (sidecar: Sidecar, document: unknown) => boolean,
  deleting: boolean
): Promise<string | undefined> {
  const directory = outputDir();
  const path = join(directory, `${sidecar.name}.json`);
  // Nothing to change in a file that is not there, and no lock file is made for it.
  if (!existsSync(path)) return undefined;
  let lock;
  try {
    lock = await lockManifest(join(directory, `${sidecar.name}.lock`), LOCK_WAIT_MS, sidecar.name);
    // Without flock(1) the file cannot be changed safely beside a Swift server that locks it.
    if (!lock) return `Could not lock ${sidecar.name}.json: there is no flock(1) to take ${sidecar.name}.lock with.`;
    let raw: string;
    try {
      raw = readFileSync(path, "utf-8");
    } catch (err) {
      // Deleted by another writer meanwhile, which is what was asked.
      if ((err as NodeJS.ErrnoException).code === "ENOENT") return undefined;
      return unreadable(sidecar, path, (err as Error).message);
    }
    let document: unknown;
    try {
      document = JSON.parse(raw);
      const changed = edit(sidecar, document);
      if (deleting) {
        rmSync(path, { force: true });
      } else if (changed) {
        replaceFile(path, JSON.stringify(document, null, 2));
      }
    } catch (err) {
      if (err instanceof Unreadable || err instanceof SyntaxError) return unreadable(sidecar, path, err.message);
      throw err;
    }
    return undefined;
  } catch (err) {
    if (err instanceof SceneRefusal) return err.message;
    return `Failed to write ${sidecar.name}.json: ${(err as Error).message}`;
  } finally {
    await lock?.close();
  }
}

/** Changes the three sidecars one after the other, and answers a warning for each that could not be. */
async function changeSidecars(
  verb: "clear" | "update",
  edit: (sidecar: Sidecar, document: unknown) => boolean,
  deleting: (sidecar: Sidecar) => boolean
): Promise<string> {
  let warnings = "";
  for (const sidecar of SIDECARS) {
    const why = await changeSidecar(sidecar, edit, deleting(sidecar));
    if (why !== undefined) warnings += ` Warning: failed to ${verb} ${sidecar.name}.json: ${why}`;
  }
  return warnings;
}

/**
 * Drops the records of each of the bodies `bodyIds`, or of every body when it is undefined, from the
 * three sidecars of the scene directory. Each file is read and written once, whatever the number of
 * bodies.
 *
 * Answers one warning, ready to end the tool's reply, for each file that could not be changed.
 */
export async function dropSidecarRecords(bodyIds: readonly string[] | undefined): Promise<string> {
  return changeSidecars(
    bodyIds === undefined ? "clear" : "update",
    (sidecar, document) => sidecar.drop(document, bodyIds),
    (sidecar) => bodyIds === undefined && sidecar.deletedWhenCleared
  );
}

/**
 * Moves the records of the body `bodyId` to its new id `newBodyId` in the three sidecars of the
 * scene directory, which is what `rename_body` does once the manifest has the new id.
 *
 * Answers one warning, ready to end the tool's reply, for each file that could not be changed.
 */
export async function renameSidecarRecords(bodyId: string, newBodyId: string): Promise<string> {
  return changeSidecars(
    "update",
    (sidecar, document) => sidecar.rename(document, bodyId, newBodyId),
    () => false
  );
}
