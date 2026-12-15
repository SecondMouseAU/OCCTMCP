/**
 * The argument that gives an id to the body a tool is to make. The Swift server's `IDArguments`.
 */

import { sameId } from "./names.js";

/** What to do instead, for the tools that replace the source body when `outputBodyId` is left out. */
export const REPLACE_OR_ADD =
  "To replace the source body, leave `outputBodyId` out. To keep it and add the result as a new body, give it an id.";

/** The longest id, in UTF-8 bytes: a file name holds 255 and the tools add up to 24 around an id. */
export const MAX_ID_BYTES = 200;

/**
 * Why an id sent as an empty string is refused, or undefined when it was left out or holds something
 * (SecondMouseAU/OCCTMCP#373).
 *
 * An empty string is not a way to leave the argument out: the servers took it two ways, one editing
 * the source body in place and one adding a body whose id was "".
 */
export function emptyIdRefusal(
  id: string | undefined,
  tool: string,
  argument: string,
  instead: string
): string | undefined {
  if (id !== "") return undefined;
  return `${tool}: \`${argument}\` must not be empty. ${instead}`;
}

/**
 * Why `id` cannot be a body's id, or undefined when it can (SecondMouseAU/OCCTMCP#382).
 *
 * An id names the body's file (`<id>.brep`) and is the stem of the files and ids a tool makes from
 * it, so one that is a path, or that no file system takes the same way everywhere, is refused. The
 * first reason in this order is the one given, and the Swift server's `IDArguments.unusableReason`
 * gives the same reasons in the same order for the same ids (tests/fixtures/body-ids.json).
 */
export function unusableIdReason(id: string): string | undefined {
  if (id === "") return "it is empty";
  if (/^\p{White_Space}*$/u.test(id)) return "it is blank";
  if (id.startsWith(".")) return "it starts with a dot";
  for (const separator of ["/", "\\", ":"]) {
    if (id.includes(separator)) return `it contains "${separator}"`;
  }
  if (/[\u0000-\u001f\u007f-\u009f]/.test(id)) return "it contains a control character";
  if (Buffer.byteLength(id, "utf8") > MAX_ID_BYTES) return `it is longer than ${MAX_ID_BYTES} bytes`;
  return undefined;
}

/** What an id has to be, said after the reason an id is refused. */
export const ID_RULES =
  `An id names the body's file, so it must not be blank, start with a dot, contain "/", "\\" or ":", ` +
  `contain a control character, or be longer than ${MAX_ID_BYTES} bytes.`;

/**
 * The answer to the id a tool made for itself, because it was given none, when that id cannot be used
 * (SecondMouseAU/OCCTMCP#392), or undefined when it can.
 *
 * It is the rule an id the tool is given is held to (`unusableIdReason`), with the same reasons in the
 * same order. The ids it is made from are ids the scene already has, so each can be as long as the
 * rule allows and two joined can be more than a file name holds (`boolean_op`'s
 * `<op>-<aBodyId>-<bBodyId>`), and a tool that waited for the file system to say so failed after its
 * work, with an error about the file. The Swift server's `IDArguments.derivedRefusal`, with the same
 * words. The id is not repeated: it can be 400 bytes, or hold a control character.
 *
 * `made` says what the id is made from, up to the point where the answer says it cannot be used, and
 * `instead` says what to give, so that the caller is told which argument decides it.
 */
export function derivedIdRefusal(
  id: string,
  tool: string,
  made: string,
  instead: string
): string | undefined {
  const reason = unusableIdReason(id);
  if (reason === undefined) return undefined;
  return `${tool}: ${made} cannot be used as an id: ${reason}. ${ID_RULES} ${instead} Nothing was written.`;
}

/**
 * Why `id`, the argument `argument` of `tool`, is refused, or undefined when it was left out or can
 * be used: an empty string (#373), or one that cannot be a body's file (#382).
 *
 * Every tool that takes an id for a body it makes calls this before it reads the scene, so a refused
 * id writes nothing, in either server. The id is not repeated in the answer, so one that holds a
 * control character reads the same in both.
 */
export function idRefusal(
  id: string | undefined,
  tool: string,
  argument: string,
  instead: string
): string | undefined {
  const empty = emptyIdRefusal(id, tool, argument, instead);
  if (empty !== undefined || id === undefined) return empty;
  const reason = unusableIdReason(id);
  if (reason === undefined) return undefined;
  return `${tool}: \`${argument}\` cannot be used as an id: ${reason}. ${ID_RULES}`;
}

/**
 * The one value of an argument that has an older spelling, or why it is refused (#387). Sending both
 * is allowed when they agree, as `mirror_or_pattern`'s `outputBodyId` and `outputBodyIdPrefix`, and
 * neither wins silently when they do not.
 */
export function oneSpelling(
  tool: string,
  argument: string,
  value: string | undefined,
  olderArgument: string,
  olderValue: string | undefined
): { value: string | undefined } | { refusal: string } {
  // Two spellings of one id agree, as the Swift server's `!=` on a String has it (#392).
  if (value !== undefined && olderValue !== undefined && !sameId(value, olderValue)) {
    return {
      refusal:
        `${tool}: \`${argument}\` and \`${olderArgument}\` are two names for one argument, and the two differ. ` +
        `Send \`${argument}\` only.`,
    };
  }
  return { value: value ?? olderValue };
}
