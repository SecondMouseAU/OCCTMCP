/** Another server's hold on a scene's `manifest.lock`. */

import { spawn } from "node:child_process";

/**
 * Holds `path` with flock(2), as the Swift server's ManifestStore does, until the answered function
 * is called.
 */
export async function holdLock(path) {
  const holder = spawn("python3", [
    "-c",
    "import fcntl,sys\nf=open(sys.argv[1],'a')\nfcntl.flock(f,fcntl.LOCK_EX)\nprint('held',flush=True)\nsys.stdin.read()",
    path,
  ]);
  await new Promise((resolve, reject) => {
    holder.stdout.once("data", resolve);
    holder.once("error", reject);
    holder.once("exit", (code) => reject(new Error(`the lock holder exited ${code}`)));
  });
  return () =>
    new Promise((resolve) => {
      holder.removeAllListeners("exit");
      holder.once("exit", resolve);
      holder.stdin.end();
    });
}
