/**
 * Another MCP server on the same machine, as far as the lock can tell: a process of its own that
 * runs one script through `execute_script` and prints the result.
 */

import { useAccountHome } from "./account-home.mjs";

useAccountHome(process.env.FAKE_ACCOUNT_HOME);
const { executeScript } = await import("../../../dist/tools.js");
const { getServeProcess } = await import("../../../dist/occtkit-serve.js");

const result = await executeScript(`// script: ${process.argv[2]}`);
process.stdout.write(result.content[0].text);
getServeProcess().shutdown();
