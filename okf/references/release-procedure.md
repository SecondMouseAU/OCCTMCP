---
type: reference
title: Cutting a release, including the prebuilt server
resource: https://github.com/SecondMouseAU/OCCTMCP/releases
tags: [reference, release, binary, packaging, privacy]
description: The steps from merged PRs to a tagged release with a prebuilt server that carries nothing of the machine that built it.
generated: { by: claude-code/sonnet-5.5, at: 2026-12-08 }
sources:
  - { id: occtmcp-328, resource: https://github.com/SecondMouseAU/OCCTMCP/issues/328, usage_count: 1 }
  - { id: occtswift-3577, resource: https://github.com/SecondMouseAU/OCCTSwift/issues/3577, usage_count: 1 }
---

# Cutting a release

## Steps

1. Merge the PRs, then open a release PR: bump `OCCTMCPVersion.serverVersion` in
   `Sources/OCCTMCPCore/Server.swift`, update the "Current pins" section of
   [the dependencies page](external-dependencies.md), and add a section to `okf/log.md`.
2. Wait for CI to pass on the merge commit on `main`, then tag it:
   `gh release create vX.Y.Z --target <sha> --latest --title ... --notes-file ...`.
3. Build from the tag in a clean checkout: `OCCTMCP_FORCE_REMOTE_DEPS=1 swift build -c release`.
4. `scripts/package-server.sh --version X.Y.Z`. It strips the symbol table, signs again, packs with
   the owner `root:wheel`, and writes nothing if the bytes that would ship hold a build path.
5. Test the packaged copy, not the build directory: extract it into an empty directory and drive it
   over stdio, `render_preview` included. Check that `serverInfo.version` in the `initialize` answer
   is X.Y.Z: the script cannot tell a stale build from a fresh one.
6. `gh release upload vX.Y.Z .build/package/occtmcp-server-vX.Y.Z-macos-arm64.tar.gz*`, then download the asset again, check its
   `.sha256`, and run `scripts/check-binary-paths.sh` on the extracted directory.
7. Add a Download section to the release notes.
8. Re-index the docs: `context add https://github.com/SecondMouseAU/OCCTMCP --tag vX.Y.Z --pkg-version X.Y.Z`.

## Never upload a binary straight from the build directory

A linked `occtmcp-server` names every object file it was built from in its symbol table, so it
carries the build machine's account name and checkout path. `tar` records the account name as the
owner of each entry. A dependency can add paths of its own: OCCT writes source paths into exception
messages ([OCCTSwift#3577](https://github.com/SecondMouseAU/OCCTSwift/issues/3577)), which stripping
does not remove, and which is why OCCTSwift 4.0.1 is the floor.

**Search bytes, not `strings` output.** `strings` skips a Mach-O symbol table. The v1.39.0 asset
showed 50 matches that way and held 1,567 ([#328](https://github.com/SecondMouseAU/OCCTMCP/issues/328)).
It was withdrawn.

## What this does not cover

The asset is built on a developer machine and is ad-hoc signed, not notarized. It is Apple silicon
only. Building it in CI is still open under
[#328](https://github.com/SecondMouseAU/OCCTMCP/issues/328).
