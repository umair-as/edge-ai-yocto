---
name: prebuild-gate
description: "Get cheap BitBake evidence with make preflight before an expensive Yocto build. Optional: use before an image, bundle or kernel build that carries several untested changes, or when the operator is putting off a long build. For recipes that build quickly, build them directly instead."
metadata:
  argument-hint: "[--board B] [--base REF] [--paths P ...]"
---

# Pre-build gate

An image build takes from minutes to hours; most defects that reach one would
have failed a targeted task in seconds or minutes: a patch that no longer
applies, a missing `file://`, a fragment the kernel drops, a parse error.
`make preflight` maps the changed paths to those tasks. This skill decides when
to run it and how to read the result. Host checks are in `make check`.

## Decide

- **The changed recipes build quickly:** skip preflight and build them (`bitbake
  <recipe>` in `make shell BOARD=<board>`; still one build per host). The
  build parses, patches, compiles and packages.
- **Already covered:** skip it when a passing build used the same sources,
  board, tier and flags. A dev build does not cover the prod kernel gate.
- **One expensive recipe, several untested changes, or kernel, kas or distro changes, ahead of the
  long build:** worth running.
- **A long build is being put off:** it gives partial evidence meanwhile. Say
  what stays unbuilt.

## Run

1. **Plan.** Runs nothing:
   ```bash
   make preflight BOARD=<board>   # what would run, what is not covered
   ```
   Use the board the build is for. Paths that board's run does not exercise
   (another board's layer or include, a flag-only kas fragment or kernel
   fragment) are listed as "not covered on <board>" with the reason. Pass
   the intended Make flags and layout. Inspect the printed stack and confirm
   gated kernel fragment coverage with effective configuration evidence when
   the static mapping leaves it unresolved.

2. **Run the tasks, after coordinating.** Targeted tasks in the board's build dir:
   ```bash
   make preflight BOARD=<board> PREFLIGHT_ARGS=--bitbake
   ```
   - Coordinate host ownership. Preflight exits 3 when the shared launcher
     lock is busy or a board lock is held in this checkout. Claude Code's
     hook adds a process check. Direct Make builds and raw kas can bypass
     the shared lock. Treat contention as "wait" and leave the lock in place.
   - Exit 3 also covers a missing `kas/local.yml` (a fresh worktree: no shared
     DL_DIR/SSTATE_DIR). Seed it with the `yocto-worktree` skill; do not pass
     `--allow-cold` unless the operator asks for a cold run.
   - One targeted task replaces `parse` (BitBake parses everything first).
     Tasks use `EDGE_PROFILE=` (default dev); `kernel-hardening-check` covers the
     prod `.config`.
   - Recipes whose `COMPATIBLE_MACHINE` lists only other boards' machines are
     left out with a note. Family or override values are noted as "not
     decidable" and kept; if `do_patch` reports one skipped, rerun with
     `PREFLIGHT_ARGS="--bitbake --exclude-recipe <pn>"`.
   - A change under a recipe directory's `files/` also patches that
     directory's other recipes, whether or not they use the file. A pass there
     is not proof the file was applied; check the not-covered lines.

## Read the result

- **Exit 0** has three meanings; the last line tells them apart. `plan only,
  nothing run` and `no BitBake check applies; nothing run` are not evidence.
  `N BitBake check(s) passed` is, for the claims those checks cover. Necessary, not sufficient (AGENTS.md
  "Validating behaviour changes"). `do_patch` proves patches apply and
  `file://` sources exist, not that their content is right.
- **Exit 1:** the failing check is named on the last line. Find the first
  causal error in its task log under `build/<board>/tmp/work/…/temp/` and fix
  it before the image build.
- **"no fast BitBake check for N path(s)":** only the image build, or the
  board, exercises them. When reporting, say so instead of implying they were
  checked.

## Extending

A new path class gets a rule in `classify()` in `scripts/ci/preflight.py` and a
case in `scripts/ci/preflight-selftest.py`. A new `dynamic-layers/<collection>`
needs a `COLLECTION_BOARDS` entry; the selftest fails until it has one. Host
selftests belong in `scripts/ci/check.sh`.
