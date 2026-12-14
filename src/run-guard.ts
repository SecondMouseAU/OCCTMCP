/**
 * Ends one run of the script workspace if the server that started it goes away (#350).
 *
 *   node run-guard.js    (started by `startRunGuard`, with an IPC channel and the script lock's file)
 *
 * The run is in a session of its own, so that it is still whole when something ends the server, and
 * so a signal to the server's process group does not reach it. This process, in another session,
 * sees its channel to the server close, however the server ended, and kills the run with everything
 * it started. It also holds the script lock's open file, which keeps the lock until that is done.
 */

import { killTree } from "./process-tree.js";

/**
 * What the server says to its guard. `left` names processes the server could not end, before it closes
 * the channel to leave them to the guard.
 */
export type GuardMessage = { watch: number } | { left: number[] } | "exited" | "release";

let run: number | undefined;
let running = false;
let left: number[] = [];

process.stderr.on("error", () => {}); // the server's stderr may have gone with it

process.on("message", (message: GuardMessage) => {
  if (message === "release") process.exit(0);
  else if (message === "exited") running = false;
  else if ("left" in message) left = message.left;
  else {
    run = message.watch;
    running = true;
  }
});

process.on("disconnect", () => {
  const done = () => process.exit(0);
  // Once the run has exited its id may be anyone's, but its group is still its own. The guard never
  // gives up: the lock goes when it does.
  const pids = running && run !== undefined ? [run, ...left] : left;
  killTree(pids, run === undefined ? [] : [run], Infinity).then(done, done);
});

// The server waits for this before it starts the run: the listeners above are in place.
if (process.connected) process.send?.("ready", undefined, undefined, () => {});
else process.exit(0);
