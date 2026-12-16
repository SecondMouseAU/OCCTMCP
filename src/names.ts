/**
 * When two ids, or two file names, are one (SecondMouseAU/OCCTMCP#392).
 *
 * The Swift server compares strings by canonical equivalence: `"caf\u{e9}" == "cafe\u{301}"` is true
 * there, so `café` as one code point and as `e` plus a combining accent are one id. A volume such as
 * APFS takes the two spellings of a name as one file as well. A JavaScript `===` does neither, so
 * every place this server compares an id or a file name goes through one of these, and the Swift
 * server's `==` (ids) and `lowercased() ==` (file names) is what they match.
 *
 * Only the comparison is canonical. The manifest keeps the spelling the caller gave, and a reply
 * says it as it was sent.
 */

/** What two ids have in common when they are one id: the same text up to canonical equivalence. */
export function idKey(id: string): string {
  return id.normalize("NFC");
}

/**
 * What two file names have in common when they are the same name of a file, whatever the volume does
 * with case: the same text up to canonical equivalence. For a name that is compared as it is spelled.
 */
export function nameKey(name: string): string {
  return name.normalize("NFC");
}

/**
 * What two file names have in common when they are one file: the same text up to canonical
 * equivalence, ignoring case, because the scene may sit on a volume that does. The case is taken
 * first, a code point at a time as the Swift server's `lowercased()` does it: `toLowerCase()` on the
 * whole text gives a capital sigma that ends a word the final form, `ς`, and Swift gives `σ`.
 */
export function fileKey(name: string): string {
  return Array.from(name, (point) => point.toLowerCase()).join("").normalize("NFC");
}

/** Whether `a` and `b` are one id. An id that is not there is none. */
export function sameId(a: string | undefined, b: string | undefined): boolean {
  return a !== undefined && b !== undefined && idKey(a) === idKey(b);
}

/** The first of `bodies` with the id `id`, the way the Swift server's `body(withId:)` finds it. */
export function findById<T extends { id?: string }>(bodies: readonly T[], id: string): T | undefined {
  return bodies.find((body) => sameId(body.id, id));
}

/** Whether any of `bodies` has the id `id`. */
export function hasId(bodies: readonly { id?: string }[], id: string): boolean {
  return findById(bodies, id) !== undefined;
}

/**
 * Whether `a` and `b` are the same name of a file: spelled the same up to canonical equivalence. A
 * manifest another program wrote can hold a body with no file, and two of those are the same name.
 */
export function sameName(a: string | undefined, b: string | undefined): boolean {
  return a === b || (a !== undefined && b !== undefined && nameKey(a) === nameKey(b));
}

/** Whether `a` and `b` are one file of a volume that ignores case and the form of a name. */
export function sameFile(a: string | undefined, b: string | undefined): boolean {
  return a === b || (a !== undefined && b !== undefined && fileKey(a) === fileKey(b));
}
