#!/usr/bin/env python3
"""Drive a packaged occtmcp-server over stdio, and fail unless it works (SecondMouseAU/OCCTMCP#328).

Usage: scripts/smoke-server.py --version X.Y.Z --brep FILE SERVER

It checks the version the server reports, that tools are listed, that a BREP loads and renders to a
PNG, and that the server exits cleanly. Everything it writes goes to a temporary directory.
"""

import argparse
import json
import os
import queue
import subprocess
import sys
import tempfile
import threading

PNG_MAGIC = b"\x89PNG\r\n\x1a\n"
TIMEOUT_SECONDS = 180


class Failure(Exception):
    pass


class Server:
    def __init__(self, path, work, errors):
        env = {"HOME": work, "PATH": "/usr/bin:/bin", "OCCTMCP_OUTPUT_DIR": work}
        self.process = subprocess.Popen(
            [path], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=errors, env=env, cwd=work
        )
        self.lines = queue.Queue()
        threading.Thread(target=self._read, daemon=True).start()
        self.last_id = 0

    def _read(self):
        for line in self.process.stdout:
            self.lines.put(line)
        self.lines.put(None)

    def send(self, message):
        try:
            self.process.stdin.write((json.dumps({"jsonrpc": "2.0", **message}) + "\n").encode())
            self.process.stdin.flush()
        except OSError as error:
            raise Failure(f"the server stopped reading: {error}") from error

    def request(self, method, params=None):
        self.last_id += 1
        self.send({"id": self.last_id, "method": method, "params": params or {}})
        called = f"{method} {params['name']}" if method == "tools/call" else method
        while True:
            try:
                line = self.lines.get(timeout=TIMEOUT_SECONDS)
            except queue.Empty:
                raise Failure(f"no answer to {called} in {TIMEOUT_SECONDS} s") from None
            if line is None:
                # A negative status is the number of the signal that killed it.
                try:
                    status = self.process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    status = "unknown"
                raise Failure(f"the server ended while answering {called} (status {status})")
            try:
                answer = json.loads(line)
            except ValueError:
                raise Failure(f"the server wrote a line that is not JSON: {line[:200]!r}") from None
            if answer.get("id") == self.last_id:
                if "error" in answer:
                    raise Failure(f"{method} failed: {answer['error']}")
                return answer["result"]

    def tool(self, name, arguments):
        result = self.request("tools/call", {"name": name, "arguments": arguments})
        if result.get("isError"):
            text = " ".join(item.get("text", "") for item in result.get("content", []))
            raise Failure(f"{name} answered an error: {text[:500]}")


def drive(server, version, brep, work):
    info = server.request(
        "initialize",
        {"protocolVersion": "2025-03-26", "capabilities": {}, "clientInfo": {"name": "smoke", "version": "0"}},
    )["serverInfo"]
    if info.get("version") != version:
        raise Failure(f"the server reports version {info.get('version')}, not {version}")
    server.send({"method": "notifications/initialized"})
    names = [tool["name"] for tool in server.request("tools/list")["tools"]]
    missing = {"read_brep", "render_preview"} - set(names)
    if missing:
        raise Failure(f"tools missing from the list: {sorted(missing)}")

    server.tool("read_brep", {"inputPath": brep, "bodyId": "smoke"})
    png = os.path.join(work, "preview.png")
    server.tool("render_preview", {"bodyIds": ["smoke"], "outputPath": png})
    try:
        with open(png, "rb") as handle:
            data = handle.read()
    except OSError:
        raise Failure("render_preview wrote no file") from None
    if not data.startswith(PNG_MAGIC):
        raise Failure("render_preview wrote a file that is not a PNG")

    server.process.stdin.close()
    try:
        status = server.process.wait(timeout=30)
    except subprocess.TimeoutExpired:
        raise Failure("the server did not exit when its input closed") from None
    if status != 0:
        raise Failure(f"the server exited with status {status}")
    return len(names), len(data)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--version", required=True)
    parser.add_argument("--brep", required=True)
    parser.add_argument("server")
    arguments = parser.parse_args()

    with tempfile.TemporaryDirectory() as work, tempfile.TemporaryFile() as errors:
        server = Server(os.path.abspath(arguments.server), work, errors)
        try:
            tools, bytes_written = drive(server, arguments.version, os.path.abspath(arguments.brep), work)
        except Failure as failure:
            errors.seek(0)
            tail = errors.read().decode(errors="replace")[-2000:]
            print(f"smoke-server: {failure}", file=sys.stderr)
            if tail:
                print(f"smoke-server: the server's stderr ends:\n{tail}", file=sys.stderr)
            return 1
        finally:
            if server.process.poll() is None:
                server.process.kill()
                server.process.wait()
    print(f"smoke-server: version {arguments.version}, {tools} tools, rendered {bytes_written} bytes")
    return 0


if __name__ == "__main__":
    sys.exit(main())
