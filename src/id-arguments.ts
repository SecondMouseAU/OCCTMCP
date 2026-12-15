/**
 * The argument that gives an id to the body a tool is to make. The Swift server's `IDArguments`.
 */

/** What to do instead, for the tools that replace the source body when `outputBodyId` is left out. */
export const REPLACE_OR_ADD =
  "To replace the source body, leave `outputBodyId` out. To keep it and add the result as a new body, give it an id.";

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
