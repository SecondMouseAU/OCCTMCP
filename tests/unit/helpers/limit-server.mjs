/**
 * An MCP server in the middle of a run, for a test to kill: a process of its own that makes one call
 * under the default limits. The argument picks which kind of `occtkit run` the call is waiting on.
 */

import { join } from "node:path";
import { useAccountHome } from "./account-home.mjs";

useAccountHome(process.env.FAKE_ACCOUNT_HOME);
const what = process.argv[2];
if (what === "one-shot") process.env.OCCTMCP_OCCTKIT_NO_SERVE = "1";

if (what === "export") {
  const { exportScene } = await import("../../../dist/scene-tools.js");
  await exportScene("step", join(process.env.OCCTMCP_OUTPUT_DIR, "out.step"));
} else {
  const { executeScript } = await import("../../../dist/tools.js");
  await executeScript("// script");
}
