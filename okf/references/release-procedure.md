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
3. Publishing runs `release-asset.yml`, which builds from the tag on a clean runner, packages with
   `scripts/package-server.sh`, drives the unpacked server with `scripts/smoke-server.py` and
   attaches the tarball and its `.sha256`. Wait for it to succeed.
4. Download the asset, check its `.sha256`, and run `scripts/check-binary-paths.sh` on the extracted
   directory.
5. Add a Download section to the release notes.
6. Re-index the docs: `context add https://github.com/SecondMouseAU/OCCTMCP --tag vX.Y.Z --pkg-version X.Y.Z`.

## When the workflow fails

Read which step failed and fix the cause. A transient failure is a re-run of the failed jobs. By
hand, `gh workflow run release-asset.yml -f ref=vX.Y.Z -f attach_to=vX.Y.Z` builds the tag again.
Neither replaces a file that is already attached: if one of the two files went up and the other did
not, delete the attached one (`gh release delete-asset`) first. A fault in the tagged source needs a
new release. **Do not build the asset on your own machine and upload it.**

A draft release with a name that is not a version rehearses the whole path without publishing:
`-f ref=main -f attach_to=<the draft's name>`.

## Never upload a binary straight from a build directory

A linked `occtmcp-server` names every object file it was built from in its symbol table, so it
carries the build machine's account name and checkout path. `tar` records the account name as the
owner of each entry. A dependency can add paths of its own: OCCT writes source paths into exception
messages ([OCCTSwift#3577](https://github.com/SecondMouseAU/OCCTSwift/issues/3577)), which stripping
does not remove, and which is why OCCTSwift 4.0.1 is the floor.

**Search bytes, not `strings` output.** `strings` skips a Mach-O symbol table. The v1.39.0 asset
showed 50 matches that way and held 1,567 ([#328](https://github.com/SecondMouseAU/OCCTMCP/issues/328)).
It was withdrawn.

## What this does not cover

The asset is ad-hoc signed, not notarized, and Apple silicon only. v1.39.1 was built on a developer
machine, with the same script; later releases are built by the workflow.
