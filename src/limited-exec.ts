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
  /** Names processes of the run that this server could not end. */
  leave(pids: number[]): void;
  /**
   * The server has done with the run: resolves once the guard has let go of the lock's file, or, with
   * processes left to it, as soon as it has taken them over, keeping the file until they are gone.
   */
  release(): Promise<void>;
}

const NO_GUARD: RunGuard = { watch: () => {}, leave: () => {}, release: async () => {} };

/** A run had processes that would not end. Nothing else may use the workspace beside them. */
export class RunNotEnded extends Error {}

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
  const send = (message: GuardMessage, sent: () => void = () => {}) => {
    if (guard.connected) guard.send(message, sent);
  };
  let unwatch = () => {};
  const left: number[] = [];
  return {
    leave(pids) {
      left.push(...pids);
    },
    watch(child) {
      if (child.pid === undefined) return;
      const exited = () => send("exited");
      child.once("exit", exited);
      unwatch = () => child.off("exit", exited);
      send({ watch: child.pid });
    },
    async release() {
      unwatch();
      if (left.length === 0) {
        send("release");
        await gone;
        return;
      }
      // Closing the channel is what tells the guard to take over.
      send({ left }, () => guard.disconnect());
      guard.unref();
    },
  };
}

/**
 * Kills `child` and everything it started, and returns the ids of any that would not end. `ownsGroup`
 * says that it was spawned `detached`.
 */
export function killChildTree(child: ChildProcess, ownsGroup: boolean): Promise<number[]> {
  const { pid } = child;
  if (pid === undefined) return Promise.resolve([]);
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
  // A run gets a session of its own. A verb takes no lock and stays in the server's, where a signal to
  // the server's group still reaches it. One whose server alone is killed runs to its end, writing only
  // files of its own: the manifest, and a body edited in place, are the server's to write (#355).
  const ownsGroup = guard !== undefined && process.platform !== "win32";
  return new Promise<Output>((resolve, reject) => {
    const child = spawn(command, args, { cwd, env, detached: ownsGroup });
    guard?.watch(child);
    const chunks: Record<keyof Output, Buffer[]> = { stdout: [], stderr: [] };
    let stopping: Promise<void> | undefined;
    let unended: number[] = [];
    let timedOut = false;
    let overflow: string | undefined;
    let settled = false;

    const stop = () => {
      stopping ??= killChildTree(child, ownsGroup).then((pids) => {
        unended = pids;
        guard?.leave(pids);
        // What could not be ended or traced may still hold these; the answer does not wait for it.
        child.stdout?.destroy();
        child.stderr?.destroy();
        // A child that would not end never closes.
        if (pids.length > 0) void settle(child.exitCode, child.signalCode);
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
      let stderr = Buffer.concat(chunks.stderr).toString("utf-8");
      // As `execFile`: a child that had exited 0 succeeded, even if what it left held its pipes past
      // the limit.
      if (!error && !overflow && code === 0 && unended.length === 0) {
        resolve({ stdout, stderr });
        return;
      }
      let message = error?.message ?? overflow;
      if (unended.length > 0) {
        stderr += `\n${command} ran past its limit and process(es) ${unended.join(", ")} would not end.`;
      }
      message ??= `Command failed: ${command} ${args.join(" ")}\n${stderr}`;
      const Failure = unended.length > 0 ? RunNotEnded : Error;
      const errorCode = (error as NodeJS.ErrnoException | undefined)?.code ?? code;
      reject(Object.assign(new Failure(message), { code: errorCode, signal, killed: timedOut, stdout, stderr }));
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
