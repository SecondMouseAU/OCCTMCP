/**
 * One lock around every `occtkit run`.
 *
 * `occtkit run` copies the caller's script into one workspace per user account, builds it and runs
 * it. Before OCCTSwiftScripts 1.7.3 it locked none of that, so two runs that overlap could run each
 * other's script (#343). This server starts a run only while it holds this lock: an advisory lock on a file beside that
 * workspace, so it holds between servers as well as within one. The kernel drops it when the
 * holder's file is closed, however its process ends, so a killed server leaves no lock behind.
 *
 * It is kept until the run's processes are gone: a run past its limit is ended, tree and all, before
 * the call returns, and a guard holding the lock's file ends the run of a server that is killed
 * (#350, `limited-exec.ts`). It does not cover an `occtkit run` that something else starts; from 1.7.3
 * `occtkit` queues those on its own lock (OCCTSwiftScripts#154), a different file, taken inside this
 * one.
 */

import { spawn } from "child_process";
import { constants } from "fs";
import { mkdir, open, type FileHandle } from "fs/promises";
import { userInfo } from "os";
import { dirname, join } from "path";
import { setTimeout as sleep } from "timers/promises";

/** How long a run waits for another server's to finish: longer than any one run may take. */
export const SCRIPT_LOCK_WAIT_MS = 900_000;

const POLL_MS = 100;

/** Another server held the lock for as long as this call would wait. */
export class ScriptLockTimeout extends Error {}

/** `O_EXLOCK` from macOS's `<sys/fcntl.h>`, which `fs.constants` does not carry. */
const O_EXLOCK = 0x20;

/**
 * The file the lock is on.
 *
 * `occtkit` finds its workspace from the account's home directory and not from `$HOME`, so this does
 * too: two servers started with different `$HOME`s still share the workspace.
 */
export function scriptLockPath(): string {
  return join(userInfo().homedir, ".occtswift-scripts", "runner-cache", "occtmcp-run.lock");
}

/** Takes the lock on `path` if it is free: this one, or `manifest.lock`. Closing the handle lets go. */
export async function tryLock(path: string): Promise<FileHandle | undefined> {
  if (process.platform === "darwin") {
    try {
      return await open(path, constants.O_RDWR | constants.O_CREAT | constants.O_NONBLOCK | O_EXLOCK);
    } catch (err) {
      if ((err as NodeJS.ErrnoException).code === "EAGAIN") return undefined;
      throw err;
    }
  }
  // Elsewhere flock(1) locks the file it is handed, and the lock stays with that open file after it exits.
  const handle = await open(path, "a");
  let code: number | null = null;
  try {
    code = await new Promise<number | null>((resolve, reject) => {
      spawn("flock", ["-n", "3"], { stdio: ["ignore", "ignore", "inherit", handle.fd] })
        .on("error", reject)
        .on("close", resolve);
    });
  } finally {
    if (code !== 0) await handle.close();
  }
  if (code === 0) return handle;
  if (code === 1) return undefined;
  throw new Error(`flock could not lock ${path} (exit code ${code}).`);
}

async function acquire(waitMs: number): Promise<FileHandle> {
  const path = scriptLockPath();
  await mkdir(dirname(path), { recursive: true });
  const deadline = Date.now() + waitMs;
  for (let attempt = 0; ; attempt++) {
    const handle = await tryLock(path);
    if (handle) return handle;
    if (Date.now() >= deadline) {
      throw new ScriptLockTimeout(
        `Another occtkit run held the script workspace for over ${waitMs / 1000} s (lock: ${path}). ` +
          "Run the tool again to retry."
      );
    }
    if (attempt === 0) {
      process.stderr.write(`[occtmcp] waiting for another occtkit run to finish (lock: ${path})\n`);
    }
    await sleep(POLL_MS);
  }
}

/** The end of this process's own line for the lock. */
let queue: Promise<unknown> = Promise.resolve();

/**
 * Runs `work`, one use of the script workspace, once nothing else holds it.
 *
 * Calls from this process take their turns in the order they are made; `waitMs` is how long a turn
 * then waits for another process. `work` is given the lock's open file, for the run's guard to hold.
 * It must not call this again: it would wait for itself.
 */
export function withScriptLock<T>(
  work: (lockFd?: number) => Promise<T>,
  waitMs = SCRIPT_LOCK_WAIT_MS
): Promise<T> {
  const turn = queue.then(async () => {
    // The WASI occtkit has no `run`, so there is no workspace to keep to oneself.
    if (process.env.OCCTMCP_OCCTKIT_WASM) return work();
    const handle = await acquire(waitMs);
    try {
      return await work(handle.fd);
    } finally {
      await handle.close();
    }
  });
  queue = turn.catch(() => {});
  return turn;
}
