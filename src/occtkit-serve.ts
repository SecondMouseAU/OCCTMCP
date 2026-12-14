import { spawn, ChildProcess } from "child_process";
import { killChildTree, RunNotEnded, startRunGuard } from "./limited-exec.js";
import { resolveOcctkit } from "./occtkit.js";
import { scriptEnvironment } from "./paths.js";

export interface ServeEnvelope {
  ok: boolean;
  exit: number;
  stdout: string;
  stderr: string;
  error?: string;
}

interface PendingRequest {
  resolve: (env: ServeEnvelope) => void;
  reject: (err: Error) => void;
  timeoutId: NodeJS.Timeout;
}

/**
 * Long-lived `occtkit run --serve` child. Sends one JSONL request per call,
 * receives one envelope per response (post-OCCTSwiftScripts#5 framing).
 *
 * Strictly serial — the upstream serve loop processes lines one at a time,
 * so we queue requests and dispatch envelopes in FIFO order.
 *
 * On timeout: kills the child with everything it started, and only then rejects all pending requests;
 * the next call respawns (#350). On crash: rejects them.
 *
 * On a pre-fix occtkit (envelope shape doesn't match): marks serve as
 * unsupported for the rest of the session so callers stop trying.
 */
export class ServeProcess {
  private child?: ChildProcess;
  private buffer = "";
  private queue: PendingRequest[] = [];
  private supported = true;
  private spawning?: Promise<void>;
  /** Processes of an ended child that would not go, until the request's guard is told of them. */
  private unended: number[] = [];

  isSupported(): boolean {
    return this.supported;
  }

  /**
   * Has the serve child run one script.
   *
   * The child writes the same workspace as every other `occtkit run`, so the caller holds the script
   * lock (`withScriptLock`) from before this call until it has the answer (#343). `lockFd` is that
   * lock's open file, which the guard holds on to until this request's processes are gone should
   * this server be killed.
   */
  async send(scriptPath: string, timeoutMs = 120_000, lockFd?: number): Promise<ServeEnvelope> {
    if (!this.supported) {
      throw new Error("occtkit --serve marked unsupported earlier this session");
    }
    await this.ensureChild();
    const guard = await startRunGuard(lockFd);
    try {
      const child = this.child;
      if (!child) throw new Error("occtkit --serve exited before the request");
      guard.watch(child);
      return await this.request(child, scriptPath, timeoutMs);
    } finally {
      guard.leave(this.unended.splice(0));
      await guard.release();
    }
  }

  private request(child: ChildProcess, scriptPath: string, timeoutMs: number): Promise<ServeEnvelope> {
    return new Promise<ServeEnvelope>((resolve, reject) => {
      const timeoutId = setTimeout(() => {
        const idx = this.queue.findIndex((r) => r.resolve === resolve);
        if (idx >= 0) this.queue.splice(idx, 1);
        void this.failAfterKill(new Error(`occtkit --serve request timed out after ${timeoutMs}ms`), reject);
      }, timeoutMs);

      this.queue.push({ resolve, reject, timeoutId });
      const req = JSON.stringify({ args: [scriptPath] }) + "\n";
      child.stdin!.write(req);
    });
  }

  private async ensureChild(): Promise<void> {
    if (this.child && this.child.exitCode === null && !this.child.killed) return;

    // this.spawning is set synchronously (before the first await below), so a
    // second concurrent send() that reaches this method before the spawn
    // settles observes it already set and awaits the SAME promise instead of
    // racing its own spawn. Cleared via .finally() so a later respawn (after
    // the child dies) isn't permanently blocked by a one-time flag.
    if (!this.spawning) {
      this.spawning = this.spawnChild().finally(() => {
        this.spawning = undefined;
      });
    }
    return this.spawning;
  }

  private async spawnChild(): Promise<void> {
    const oc = await resolveOcctkit();
    const args = [...oc.baseArgs, "run", "--serve"];
    // The environment is fixed here for the child's whole life; OCCTMCP_OUTPUT_DIR, which it carries,
    // is likewise set once for the life of the server.
    const child = spawn(oc.command, args, {
      cwd: oc.cwd,
      env: scriptEnvironment(),
      stdio: ["pipe", "pipe", "pipe"],
      // A session of its own, so that it is still there to be traced when the guard ends its tree. An
      // idle one ends when its stdin closes, as it does when this server does.
      detached: process.platform !== "win32",
    });
    this.child = child;
    this.buffer = "";

    // A child this server has given up on is no longer listened to.
    child.stdout!.on("data", (chunk: Buffer) => {
      if (this.child === child) this.onStdout(chunk);
    });
    child.stderr!.on("data", (chunk: Buffer) => {
      process.stderr.write(`[occtkit serve] ${chunk}`);
    });
    child.on("exit", (code, signal) => {
      if (this.child === child) this.onExit(code, signal);
    });
    child.on("error", (err) => {
      process.stderr.write(`[occtkit serve] spawn error: ${err.message}\n`);
    });
  }

  private onStdout(chunk: Buffer): void {
    this.buffer += chunk.toString("utf-8");
    let nl: number;
    while ((nl = this.buffer.indexOf("\n")) !== -1) {
      const line = this.buffer.slice(0, nl);
      this.buffer = this.buffer.slice(nl + 1);
      if (line.trim() === "") continue;
      this.dispatch(line);
    }
  }

  private dispatch(line: string): void {
    const pending = this.queue.shift();
    if (!pending) {
      process.stderr.write(`[occtkit serve] unsolicited line dropped: ${line.slice(0, 200)}\n`);
      return;
    }
    clearTimeout(pending.timeoutId);

    let parsed: unknown;
    try {
      parsed = JSON.parse(line);
    } catch {
      // The run may still be going, so it is ended like one past its limit.
      const unreadable = new Error(`occtkit serve emitted unparseable line: ${line.slice(0, 200)}`);
      void this.failAfterKill(unreadable, pending.reject);
      return;
    }
    if (
      typeof parsed !== "object" ||
      parsed === null ||
      typeof (parsed as { ok?: unknown }).ok !== "boolean"
    ) {
      // Pre-fix occtkit (or some other client) — disable for the session.
      this.supported = false;
      const unsupported = new Error(
        "occtkit --serve envelope is missing the `ok` field. " +
          "OCCTSwiftScripts predates the framing fix (#5); falling back to one-shot mode."
      );
      void this.failAfterKill(unsupported, pending.reject);
      return;
    }
    pending.resolve(parsed as ServeEnvelope);
  }

  private onExit(code: number | null, signal: NodeJS.Signals | null): void {
    const failed = this.queue.splice(0);
    for (const r of failed) {
      clearTimeout(r.timeoutId);
      r.reject(new Error(`occtkit --serve exited (code=${code} signal=${signal})`));
    }
    this.child = undefined;
    this.buffer = "";
  }

  /** Ends the child, then fails the request, saying so if the child's processes would not all end. */
  private async failAfterKill(error: Error, reject: (err: Error) => void): Promise<void> {
    const left = await this.killChild();
    reject(left.length === 0 ? error : new RunNotEnded(`${error.message}; process(es) ${left.join(", ")} would not end`));
  }

  /** Ends the child and everything it started. Anything else waiting on it fails once they are gone. */
  private async killChild(): Promise<number[]> {
    const child = this.child;
    if (!child) return [];
    this.child = undefined;
    this.buffer = "";
    const waiting = this.queue.splice(0);
    const left = await killChildTree(child, process.platform !== "win32");
    this.unended.push(...left);
    for (const r of waiting) {
      clearTimeout(r.timeoutId);
      r.reject(new Error("occtkit --serve was stopped"));
    }
    return left;
  }

  shutdown(): void {
    if (this.child?.stdin) this.child.stdin.end();
    // A request in flight is left to its guard, which has to find the child alive to trace what it
    // started. On Windows there is no guard.
    if (this.queue.length === 0 || process.platform === "win32") this.child?.kill("SIGTERM");
  }
}

let singleton: ServeProcess | undefined;

export function getServeProcess(): ServeProcess {
  if (!singleton) {
    singleton = new ServeProcess();
    process.on("exit", () => singleton?.shutdown());
  }
  return singleton;
}

export function serveDisabled(): boolean {
  return process.env.OCCTMCP_OCCTKIT_NO_SERVE === "1";
}
