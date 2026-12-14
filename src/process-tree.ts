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
 * group that a process of the tree leads. A group that none of the tree leads is never taken whole:
 * the server's own group holds the server and its other children. The caller is never returned.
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
    for (const { pid, ppid, pgid, dead } of rows) {
      if (dead || pid <= 1 || pid === process.pid || found.has(pid)) continue;
      if (belongs(pid) || belongs(ppid) || belongs(pgid) || groups.has(pgid)) {
        found.add(pid);
        grew = true;
      }
    }
  }
  return [...found];
}

/** Every process on the machine: from `/proc` on Linux, where `ps` may be absent, else from `ps`. */
function listProcesses(): ProcessRow[] {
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
  const ps = spawnSync("/bin/ps", ["-A", "-o", "pid=,ppid=,pgid=,stat="], {
    encoding: "utf-8",
    maxBuffer: 32 * 1024 * 1024,
  });
  if (ps.status !== 0) throw new Error(`ps failed: ${ps.error?.message ?? ps.stderr}`);
  return ps.stdout.split("\n").flatMap((line) => {
    const [pid, ppid, pgid, state] = line.trim().split(/\s+/);
    if (!state) return [];
    return [{ pid: Number(pid), ppid: Number(ppid), pgid: Number(pgid), dead: state.startsWith("Z") }];
  });
}

function signal(pid: number, name: NodeJS.Signals): void {
  try {
    process.kill(pid, name);
  } catch {
    // already gone, or not ours to signal; the next listing says which
  }
}

/**
 * Kills the processes `pids`, those in the process groups `groups`, and everything they started, and
 * resolves once none of them is left running.
 *
 * It waits for as long as that takes, so that a caller holding the script lock keeps it until then.
 */
export async function killTree(pids: number[], groups: number[] = []): Promise<void> {
  if (pids.length === 0 && groups.length === 0) return;
  if (process.platform === "win32") {
    for (const pid of pids) spawnSync("taskkill", ["/pid", String(pid), "/t", "/f"], { stdio: "ignore" });
    return;
  }
  const members = new Set(pids);
  const owned = new Set(groups);
  const find = () => {
    const rows = listProcesses();
    // A member that has gone is forgotten, so that a later process given its id is not taken for it.
    const alive = new Set(rows.filter((r) => !r.dead).map((r) => r.pid));
    for (const pid of members) if (!alive.has(pid)) members.delete(pid);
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
    }
    for (let pass = 0, left = find(); left.length > 0; pass++, left = find()) {
      for (const pid of left) {
        members.add(pid);
        signal(pid, "SIGKILL");
      }
      if (pass === 500) process.stderr.write(`[occtmcp] still waiting for ${left.join(", ")} to end\n`);
      await sleep(20);
    }
  } catch (err) {
    // No process table: what was named is all that can be reached.
    process.stderr.write(`[occtmcp] could not list processes: ${(err as Error).message}\n`);
    for (const pid of members) signal(pid, "SIGKILL");
    for (const group of owned) signal(-group, "SIGKILL");
  }
}
