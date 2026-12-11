---
type: reference
title: CI and the test gate
resource: https://github.com/SecondMouseAU/OCCTMCP/tree/main/.github/workflows
tags: [ci, testing, github-actions]
description: What each workflow runs, why path filtering lives in a job and not on the workflow, what ci-gate is for, and how the Node end-to-end suite is kept off the PR path.
generated: { by: claude-code/sonnet-5, at: 2026-10-07 }
---

# CI and the test gate

| Workflow | Runs | Trigger |
|---|---|---|
| `tests.yml` | `changes`, then `swift` (xcode-27: lockfile check, `swift build`, `swift test`, all with `OCCTMCP_FORCE_REMOTE_DEPS=1`), `node` (ubuntu: `npx tsc`, `npm test`), `packaging` (macos-latest: the release-packaging tests, only when those scripts, their test or this workflow change; a change under `.github/actions/` also runs `swift`, `node` and `asset`), `asset` (`build-asset.yml`, only when the manifest, the lockfile, the packaging scripts or these workflows change), then `ci-gate` | every PR, push to `main`, manual |
| `build-asset.yml` | on a clean xcode-27 runner: release build from the committed lockfile, package, check for build paths, smoke-test the unpacked copy | called by `tests.yml` and `release-asset.yml` |
| `release-asset.yml` | `build-asset.yml` on the tag, then attaches the files to the release; only that last job may write | a published release, manual |
| `code-style.yml` | swift-format, SwiftLint, style manifest | PR and push to `main` |
| `integration.yml` | the lock tests on macOS (`tests.yml` runs the unit tests on Linux, where the lock is another system call), then the Node end-to-end suite against a built `occtkit` | nightly and manual only |

## Rules

- **Every job that compiles Swift runs `.github/actions/require-xcode`** (Xcode 27.2 and Swift 6.4.2
  or later, #334). It is the one place the minimum is written. It takes a minimum, so a newer Xcode
  on an image is used without an edit. Repositories that build against OCCTMCP (ACADStudio and a
  private repository) call it pinned to a commit, because their runners are persistent self-hosted
  Macs: a change here must not run there until someone moves the pin. After raising the minimum,
  check those runners and move both pins.
- **No workflow-level `paths` or `paths-ignore`.** A workflow the filter skips reports no check, so
  a required status would wait forever. The `changes` job classifies the diff and the `swift`,
  `node` and `packaging` jobs hang off it.
- **`ci-gate` is the one check to require on `main`.** It runs `if: always()`, fails on any failed
  or cancelled need, and fails on a skip the `changes` job did not ask for. Give it no `name:` key:
  the rule matches the job id. Require it only after it has reported `success` on `main`'s HEAD.
- **Node CI uses `npx tsc`, not `npm run build`.** The `prebuild` hook regenerates
  `src/api-reference.ts` from `~/Projects/OCCTSwift`, which exists only on a dev machine, and it
  rewrites a committed file.
- **`integration.yml` is not blocking.** It builds `occtkit` from OCCTSwiftScripts at the revision
  in `Package.resolved` and runs the Node suite from `tests/fixtures/cylinder.brep`. That fixture was
  missing until SecondMouseAU/OCCTMCP#302, so the suite failed in its first hook on every nightly
  run before it. It first ran green on 2026-11-30 (a manual run, about six minutes). Until it has a
  run of greens after that, a red there is information, not a merge gate.
- **A tool failure is not a JSON-RPC error.** Integration tests read `result.isError`
  (`expectToolOK` in `IntegrationTests.swift`); `resp["error"] == nil` holds for a failed tool.

See [prove-the-test-fails](../policies/prove-the-test-fails.md) for the rule a new test or CI job
answers to.
