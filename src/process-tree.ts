/**
 * Ends a process together with everything it started (#350).
 *
 * `occtkit run` builds and runs the script with `swift build` and `swift run`, and it, SwiftPM and a
 * script's own `Process` calls each start a subprocess in a process group of its own, so a signal to
 * one group does not reach the rest. The processes are found by their parent ids instead, and all of
 * them are stopped before any is killed: once a parent has died, its children can no longer be traced
 * to the tree. A process whose parent had already exited, and which is not in a group of the tree,
 * cannot be found.
 *
 * Windows has neither process groups nor a stop signal; `taskkill /t` walks the tree there.
 */

import { spawnSync } from "child_process";
import { readdirSync, readFileSync } from "fs";
import { setTimeout as sleep } from "timers/promises";

export interface ProcessRow {
  pid: number;
  ppid: number;
  pgid: number;
  /** Exited and waiting to be reaped: it runs nothing and can write nothing. */
  dead: boolean;
}

/**
 * The live processes of `rows` that belong to a tree, known by some of its `members` and by the
 * process `groups` that are its own.
 *
 * A process belongs if it is a member, if its parent belongs, or if it is in one of `groups` or in a
 * group that a process of the tree leads, whether that leader is running or waits to be reaped. A
 * group that none of the tree leads is never taken whole: the server's own group holds the server and
 * its other children. The caller is never returned.
 */
export function selectTree(
  rows: ProcessRow[],
  members: ReadonlySet<number>,
  groups: ReadonlySet<number>
): number[] {
  const found = new Set<number>();
  const belongs = (pid: number) => members.has(pid) || found.has(pid);
  let grew = true;
  while (grew) {
    grew = false;
    for (const { pid, ppid, pgid } of rows) {
      if (pid <= 1 || pid === process.pid || found.has(pid)) continue;
      if (belongs(pid) || belongs(ppid) || belongs(pgid) || groups.has(pgid)) {
        found.add(pid);
        grew = true;
      }
    }
  }
  const exited = new Set(rows.filter((r) => r.dead).map((r) => r.pid));
  return [...found].filter((pid) => !exited.has(pid));
}

/** The programs that list processes where there is no `/proc`; an object so that a test can break one. */
export const listers = { ps: "/bin/ps", pgrep: "/usr/bin/pgrep" };

/**
 * The processes a tree may be among: all of them, from `/proc` on Linux (where `ps` may be absent)
 * and from `ps` elsewhere.
 */
function listProcesses(members: ReadonlySet<number>, groups: ReadonlySet<number>): ProcessRow[] {
  if (process.platform === "linux") {
    const rows: ProcessRow[] = [];
    for (const name of readdirSync("/proc")) {
      if (!/^\d+$/.test(name)) continue;
      let stat: string;
      try {
        stat = readFileSync(`/proc/${name}/stat`, "utf-8");
      } catch {
        continue; // gone since the listing
      }
      // "pid (command) state ppid pgrp ...", where the command may hold spaces and parentheses.
      const [state, ppid, pgid] = stat.slice(stat.lastIndexOf(")") + 2).split(" ");
      rows.push({ pid: Number(name), ppid: Number(ppid), pgid: Number(pgid), dead: state === "Z" });
    }
    return rows;
  }
  const ps = spawnSync(listers.ps, ["-A", "-o", "pid=,ppid=,pgid=,stat="], {
    encoding: "utf-8",
    maxBuffer: 32 * 1024 * 1024,
  });
  if (ps.status !== 0) return listWithPgrep(members, groups);
  return ps.stdout.split("\n").flatMap((line) => {
    const [pid, ppid, pgid, state] = line.trim().split(/\s+/);
    if (!state) return [];
    return [{ pid: Number(pid), ppid: Number(ppid), pgid: Number(pgid), dead: state.startsWith("Z") }];
  });
}

/**
 * For a sandbox that will not start `ps`, which is setuid: `pgrep` lists only the children or the group
 * of one process, so the tree is asked for outwards from what is known of it.
 */
function listWithPgrep(members: ReadonlySet<number>, groups: ReadonlySet<number>): ProcessRow[] {
  const rows = new Map<number, ProcessRow>();
  const row = (pid: number) => {
    const known = rows.get(pid) ?? { pid, ppid: 0, pgid: 0, dead: false };
    rows.set(pid, known);
    return known;
  };
  const list = (by: "-P" | "-g", id: number): number[] => {
    const run = spawnSync(listers.pgrep, [by, String(id)], { encoding: "utf-8" });
    // 1 is "none matched"; anything else is no listing at all.
    if (run.status !== 0 && run.status !== 1) throw new Error(`neither ps nor pgrep ran`);
    return run.stdout.split("\n").filter(Boolean).map(Number);
  };
  for (const pid of members) if (exists(pid)) row(pid);
  // `pgrep -g 0` would be the caller's own group, so ids that are no process's are never asked for.
  const ask = new Set([...members, ...groups].filter((id) => id > 1));
  for (const id of ask) {
    for (const pid of list("-g", id)) {
      row(pid).pgid = id;
      ask.add(pid);
    }
    for (const pid of list("-P", id)) {
      row(pid).ppid = id;
      ask.add(pid);
    }
  }
  return [...rows.values()];
}

function exists(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    return (err as NodeJS.ErrnoException).code === "EPERM";
  }
}

function signal(pid: number, name: NodeJS.Signals): void {
  try {
    process.kill(pid, name);
  } catch {
    // already gone, or not ours to signal; the next listing says which
  }
}

/** How long a server waits for killed processes to go before it leaves them to the run's guard. */
export const killWait = { ms: 30_000 };

/**
 * Kills the processes `pids`, those in the process groups `groups`, and everything they started, and
 * resolves once none of them is left running.
 *
 * Returns the ids of any still running after `waitMs`, such as one that may not be signalled; a
 * caller holding the script lock must not treat their run as over.
 */
export async function killTree(
  pids: number[],
  groups: number[] = [],
  waitMs = killWait.ms
): Promise<number[]> {
  if (pids.length === 0 && groups.length === 0) return [];
  if (process.platform === "win32") {
    for (const pid of pids) spawnSync("taskkill", ["/pid", String(pid), "/t", "/f"], { stdio: "ignore" });
    return [];
  }
  const members = new Set(pids);
  const owned = new Set(groups);
  const deadline = Date.now() + waitMs;
  const find = () => {
    const rows = listProcesses(members, owned);
    // A member that has gone is forgotten, so that a later process given its id is not taken for it.
    const present = new Set(rows.map((r) => r.pid));
    for (const pid of members) if (!present.has(pid)) members.delete(pid);
    return selectTree(rows, members, owned);
  };
  try {
    // Stop first. Each pass can turn up processes started since the last, until none is running.
    const stopped = new Set<number>();
    for (let fresh = find(); fresh.length > 0; fresh = find().filter((pid) => !stopped.has(pid))) {
      for (const pid of fresh) {
        members.add(pid);
        stopped.add(pid);
        signal(pid, "SIGSTOP");
      }
      if (Date.now() >= deadline) break;
    }
    for (let pause = 20, left = find(); left.length > 0; left = find()) {
      for (const pid of left) {
        members.add(pid);
        signal(pid, "SIGKILL");
      }
      if (Date.now() >= deadline) {
        process.stderr.write(`[occtmcp] could not end process(es) ${left.join(", ")}\n`);
        return left;
      }
      await sleep(pause);
      pause = Math.min(pause * 1.5, 500);
    }
  } catch (err) {
    // No process table: what was named is all that can be reached. The guard could list no better, so
    // leaving these to it would hold the lock no longer.
    process.stderr.write(
      `[occtmcp] could not list processes (${(err as Error).message}); ` +
        "ended only what could be named, so something the run started may still be running\n"
    );
    for (const pid of members) signal(pid, "SIGKILL");
    for (const group of owned) signal(-group, "SIGKILL");
  }
  return [];
}
