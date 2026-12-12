/**
 * Stands a tempdir in for the account's home directory, where the lock around `occtkit run` lives
 * (`src/script-lock.ts`). The server asks the OS for that directory, not `$HOME`, so a test that
 * runs a script has to answer for the OS, or it would create the lock in the real one.
 */

import os from "node:os";
import { syncBuiltinESMExports } from "node:module";

/** Returns the function that puts the real answer back. */
export function useAccountHome(dir) {
  const real = os.userInfo;
  os.userInfo = (options) => ({ ...real(options), homedir: dir });
  syncBuiltinESMExports();
  return () => {
    os.userInfo = real;
    syncBuiltinESMExports();
  };
}
