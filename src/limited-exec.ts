/**
 * Starts the `occtkit` processes that work under a limit (#350). Past it, everything the process
 * started is killed with it, and the call answers only once all of them are gone.
 *
 * `execFile`'s own limit signals the one process, which left the `swift build` or script that
 * `occtkit run` had started to carry on, and to write the scene later.
 */

import { spawn, type ChildProcess } from "child_process";
import { dirname, join } from "path";
import { fileURLToPath } from "url";
import { killTree } from "./process-tree.js";
import type { GuardMessage } from "./run-guard.js";

const GUARD = join(dirname(fileURLToPath(import.meta.url)), "run-guard.js");

/** A process that ends a run if this server cannot. */
export interface RunGuard {
  /** Names the run, a child spawned `detached`, to end if this server goes away. */
  watch(child: ChildProcess): void;
  /** The run is over: resolves once the guard has ended and let go of the lock's file. */
  release(): Promise<void>;
}

const NO_GUARD: RunGuard = { watch: () => {}, release: async () => {} };

/**
 * Starts the guard for one run made under the script lock, whose open file is `lockFd`.
 *
 * On Windows there is none: a server killed there leaves what its run started.
 */
export async function startRunGuard(lockFd?: number): Promise<RunGuard> {
  if (process.platform === "win32") return NO_GUARD;
  const lock = lockFd === undefined ? [] : [lockFd];
  const guard = spawn(process.execPath, [GUARD], {
    detached: true,
    stdio: ["ignore", "ignore", "inherit", "ipc", ...lock],
  });
  const gone = new Promise<false>((resolve) => {
    guard.once("exit", () => resolve(false));
    guard.on("error", () => resolve(false));
  });
  const ready = new Promise<true>((resolve) => guard.once("message", () => resolve(true)));
  if (!(await Promise.race([ready, gone]))) {
    process.stderr.write("[occtmcp] the run guard did not start; this run goes unguarded\n");
    return NO_GUARD;
  }
  const send = (message: GuardMessage) => {
    if (guard.connected) guard.send(message, () => {});
  };
  let unwatch = () => {};
  return {
    watch(child) {
      if (child.pid === undefined) return;
      const exited = () => send("exited");
      child.once("exit", exited);
      unwatch = () => child.off("exit", exited);
      send({ watch: child.pid });
    },
    async release() {
      unwatch();
      send("release");
      await gone;
    },
  };
}

/** Kills `child` and everything it started. `ownsGroup` says that it was spawned `detached`. */
export function killChildTree(child: ChildProcess, ownsGroup: boolean): Promise<void> {
  const { pid } = child;
  if (pid === undefined) return Promise.resolve();
  // An id that has been reaped may be anyone's by now; a group it led is still its own.
  const running = child.exitCode === null && child.signalCode === null;
  return killTree(running ? [pid] : [], ownsGroup ? [pid] : []);
}

export interface LimitedExecOptions {
  cwd?: string;
  env?: NodeJS.ProcessEnv;
  timeout: number;
  maxBuffer: number;
  /** Set for `occtkit run`: what it starts is ended even if this server is killed first. */
  run?: { lockFd?: number };
}

type Output = { stdout: string; stderr: string };

function collect(
  command: string,
  args: string[],
  { cwd, env, timeout, maxBuffer }: LimitedExecOptions,
  guard: RunGuard | undefined
): Promise<Output> {
  // A run gets a session of its own. A verb starts nothing of its own and stays in the server's, where
  // a signal to the server's group still reaches it.
  const ownsGroup = guard !== undefined && process.platform !== "win32";
  return new Promise<Output>((resolve, reject) => {
    const child = spawn(command, args, { cwd, env, detached: ownsGroup });
    guard?.watch(child);
    const chunks: Record<keyof Output, Buffer[]> = { stdout: [], stderr: [] };
    let stopping: Promise<void> | undefined;
    let timedOut = false;
    let overflow: string | undefined;
    let settled = false;

    const stop = () => {
      stopping ??= killChildTree(child, ownsGroup).then(() => {
        // What could not be traced may still hold these open; the answer does not wait for it.
        child.stdout?.destroy();
        child.stderr?.destroy();
      });
    };
    const timer = setTimeout(() => {
      timedOut = true;
      stop();
    }, timeout);

    for (const name of ["stdout", "stderr"] as const) {
      let size = 0;
      child[name]?.on("data", (chunk: Buffer) => {
        size += chunk.length;
        if (size <= maxBuffer) chunks[name].push(chunk);
        else {
          overflow ??= `${name} maxBuffer length exceeded`;
          stop();
        }
      });
    }

    const settle = async (code: number | null, signal: NodeJS.Signals | null, error?: Error) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      await stopping;
      const stdout = Buffer.concat(chunks.stdout).toString("utf-8");
      const stderr = Buffer.concat(chunks.stderr).toString("utf-8");
      if (!error && !stopping && code === 0) {
        resolve({ stdout, stderr });
        return;
      }
      const message = error?.message ?? overflow ?? `Command failed: ${command} ${args.join(" ")}\n${stderr}`;
      reject(Object.assign(new Error(message), { code, signal, killed: timedOut, stdout, stderr }));
    };
    child.on("error", (error) => void settle(null, null, error));
    child.on("close", (code, signal) => void settle(code, signal));
  });
}

/** An object, so that a test can see or change what each call is given. */
export const limitedExec = {
  /** As a promisified `execFile`, except that a limit passed takes the whole process tree. */
  async execFile(command: string, args: string[], options: LimitedExecOptions): Promise<Output> {
    const guard = options.run && (await startRunGuard(options.run.lockFd));
    try {
      return await collect(command, args, options, guard);
    } finally {
      await guard?.release();
    }
  },
};
