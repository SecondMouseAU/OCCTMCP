/**
 * What a removed body leaves behind in the scene's sidecars (SecondMouseAU/OCCTMCP#393, #395).
 *
 * Only the Swift server writes `provenance.json`, `zones.json` and `annotations.json`, but a scene
 * directory can be used by both servers, so `remove_body` and `clear_scene` here drop the records of
 * what is gone, by the Swift server's rule (`SceneSidecars.swift`, held equal by
 * tests/fixtures/removed-body-sidecars.json):
 *
 * - `provenance.json`: the record kept under the body's id; `clear_scene` deletes the file.
 * - `zones.json`: every zone of the body; `clear_scene` empties the list.
 * - `annotations.json`: every dimension with an anchor on the body (`sel:<id>#...`, `pick:<id>#...`);
 *   `clear_scene` drops every dimension. Primitives belong to no body and stay: `remove_scene_annotation`
 *   removes them.
 *
 * Each file is changed as the Swift server's `SidecarFile` does: read, changed and written under its
 * own lock (`<name>.lock`, taken after the manifest's is let go and never together with it), nothing
 * is written when no record goes, and a file that is there and cannot be read is left as it is, byte
 * for byte, and named in a warning. A failure to clean one file is a warning on the reply, not a
 * failed call: the manifest is already changed, and the other two files are still cleaned.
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

/** What one sidecar needs to drop the records of a body. */
type Sidecar = {
  name: "provenance" | "zones" | "annotations";
  /**
   * Drops the records of `bodyId`, or of every body, from `document`. Answers whether any went, and
   * throws `Unreadable` for a document whose records it cannot tell apart.
   */
  drop(document: unknown, bodyId: string | undefined): boolean;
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

/** Whether `anchor` is a selection or a picked point of the body `bodyId`, as the Swift server reads it. */
export function anchorNamesBody(rawAnchor: string, bodyId: string): boolean {
  // Canonical equivalence, as the Swift server's `hasPrefix` reads it: the `#` after an id starts a
  // new character, so the form of the whole anchor is the form of its parts (SecondMouseAU/OCCTMCP#392).
  const anchor = rawAnchor.normalize("NFC");
  const id = idKey(bodyId);
  const sel = `sel:${id}#`;
  if (anchor.startsWith(sel)) {
    // What `TopologyAnchor.parse` accepts after the `#`: `body`, or `face[n]`, `edge[n]`, `vertex[n]`.
    const rest = anchor.slice(sel.length);
    if (rest === "body") return true;
    const match = /^(face|edge|vertex)\[(.*)\]$/s.exec(rest);
    return match !== null && readsAsInt(match[2]);
  }
  const pick = `pick:${id}#`;
  if (anchor.startsWith(pick)) {
    const rest = anchor.slice(pick.length);
    return rest !== "" && !rest.includes("#");
  }
  return false;
}

/** The document as an object, or `Unreadable`. */
function objectOf(document: unknown): Json {
  if (!isObject(document)) throw new Unreadable("it is not a JSON object");
  return document;
}

const SIDECARS: Sidecar[] = [
  {
    name: "provenance",
    deletedWhenCleared: true,
    drop(document, bodyId) {
      const records = objectOf(document);
      for (const [id, record] of Object.entries(records)) {
        checkRecord(record, `the record of "${id}"`, { sourceBodyId: "string", transform: "tagged" });
      }
      if (bodyId === undefined) return Object.keys(records).length > 0;
      // A key is the body's when it is the same id up to canonical equivalence, as the Swift server's
      // dictionary takes it (SecondMouseAU/OCCTMCP#392).
      const owned = Object.keys(records).filter((id) => sameId(id, bodyId));
      for (const id of owned) delete records[id];
      return owned.length > 0;
    },
  },
  {
    name: "zones",
    deletedWhenCleared: false,
    drop(document, bodyId) {
      const sidecar = objectOf(document);
      checkRecord(sidecar, "it", { version: "integer", zones: "array" });
      const zones = sidecar.zones as unknown[];
      const kept = zones.filter((zone) => {
        const { bodyId: owner } = checkRecord(zone, "a zone", {
          zoneId: "string",
          bodyId: "string",
          index: "integer",
          triangleIndices: "array",
          areaMm2: "number",
          fit: "object",
          params: "object",
          meshSignature: "object",
        });
        return bodyId !== undefined && !sameId(owner as string, bodyId);
      });
      sidecar.zones = kept;
      return kept.length !== zones.length;
    },
  },
  {
    name: "annotations",
    deletedWhenCleared: false,
    drop(document, bodyId) {
      const sidecar = objectOf(document);
      checkRecord(sidecar, "it", { version: "integer", dimensions: "array", primitives: "array" });
      const dimensions = sidecar.dimensions as unknown[];
      const kept = dimensions.filter((dimension) => {
        const { anchors } = checkRecord(dimension, "a dimension", {
          id: "string",
          kind: "string",
          anchors: "object",
          value: ["number", OPTIONAL],
          label: ["string", OPTIONAL],
          anchorPoints: ["array", OPTIONAL],
        });
        const roles = Object.values(anchors as Json);
        if (!roles.every((anchor) => typeof anchor === "string")) {
          throw new Unreadable("a dimension has an anchor that is not a string");
        }
        if (bodyId === undefined) return false;
        return !roles.some((anchor) => anchorNamesBody(anchor as string, bodyId));
      });
      sidecar.dimensions = kept;
      return kept.length !== dimensions.length;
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

/** Drops the records from one sidecar. Answers why it could not, or undefined. */
async function changeSidecar(sidecar: Sidecar, bodyId: string | undefined): Promise<string | undefined> {
  const directory = outputDir();
  const path = join(directory, `${sidecar.name}.json`);
  // Nothing to drop from a file that is not there, and no lock file is made for it.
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
      const changed = sidecar.drop(document, bodyId);
      if (bodyId === undefined && sidecar.deletedWhenCleared) {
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

/**
 * Drops the records of the body `bodyId`, or of every body when it is undefined, from the three
 * sidecars of the scene directory.
 *
 * Answers one warning, ready to end the tool's reply, for each file that could not be changed.
 */
export async function dropSidecarRecords(bodyId: string | undefined): Promise<string> {
  let warnings = "";
  for (const sidecar of SIDECARS) {
    const why = await changeSidecar(sidecar, bodyId);
    if (why !== undefined) {
      warnings += ` Warning: failed to ${bodyId === undefined ? "clear" : "update"} ${sidecar.name}.json: ${why}`;
    }
  }
  return warnings;
}
