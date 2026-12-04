# Local validation

Local validation checks the changed inputs before a pull request and tests
runtime changes on the affected boards. The GitHub workflow publishes release
notes.

| What | Where | When |
|---|---|---|
| `make check` | any checkout, seconds, no kas | before every pull request; the RESULT line goes in the PR body |
| `make preflight` | the build host, in the checkout being built | before an image or bundle build |
| `.github/workflows/release-notes.yml` | GitHub | `v*` tag push: git-cliff notes → GitHub Release |

Action versions are SHA-pinned and bumped monthly by Dependabot
(`.github/dependabot.yml`). Pre-commit (`make hooks`) refuses staged private
keys, non-conventional commit subjects and commit messages that fail the
trailer and leak check at commit time.

## `make check`

`scripts/check/check.sh`, against `origin/main` (`CHECK_BASE=` to change it):

- repository invariants (`scripts/check/repo-lint.sh`): wrynose override syntax
  (BitBake's parser accepts `RDEPENDS_${PN}` as a plain variable),
  `Upstream-Status` on every patch, including recipes that exempt
  `patch-status` and boards not being built, no agent paths, host
  home paths or key material in shipped files, no tracked archives or prebuilt
  objects, relative doc links resolve, required recipe header fields (SUMMARY
  of at most 80 characters, DESCRIPTION of at most 3 lines, HOMEPAGE, SECTION,
  LICENSE, LIC_FILES_CHKSUM except for CLOSED, image and bundle recipes, no
  BUGTRACKER pointing at this repository)
- shellcheck at warning level on every shell script
- the ModelPack unit tests, the systemd-boot RAUC backend selftest, the
  commit trailer check and preflight mapping selftests, and the on-device
  check suites selftest (the generated `edge-smoke-test.sh` and
  `edge-verity-check.sh` match `scripts/dev/edge-checks/`, and the suites'
  parsers and runner pass on fixtures)
- the build target sets selftest: the Makefile's bitbake-running targets, the
  build launcher's `BUILD_TARGETS` and the parallel-build hook's
  `MAKE_BUILD_TARGETS` name the same targets
- the serial-console tee, VENTUNO Q flash tool and build launcher selftests and
  the agent evidence helper tests (pytest), only when the tool or its tests
  changed (tens of seconds each; `CHECK_ALL=1` forces them)

Commit messages and staged private keys are not rechecked here: the
commit-msg and pre-commit hooks (`make hooks`) refuse them at commit time.

## `make preflight`

`scripts/check/preflight.py` maps the changed paths (everything since the merge base
with `origin/main`: commits, uncommitted and untracked files;
or `--base REF`, or `--paths`) to the cheapest check that exercises them, for
one board:

```bash
make preflight PREFLIGHT_ARGS=--plan BOARD=rzv2l   # print the plan only
make preflight BOARD=rzv2l                         # host tier: scripts/check/check.sh
make preflight BOARD=rzv2l PREFLIGHT_ARGS=--bitbake
```

The BitBake tier runs `do_patch` on the touched recipes (a deleted bbappend
counts for its recipe, and a shared `files/` directory counts for the recipes
that add it through `${EDGE_BSP_LAYERDIR}`), kernel `do_configure` for kernel
paths, the KSPP gate (`make kernel-hardening-check`) for fragments, the kernel
policy and KHC baselines on a board that has a baseline, and otherwise a parse for metadata and for kas files
in the board's default chain. Recipe and kernel tasks run as
`kas shell -c 'bitbake <recipe…> -c <task>'` over that chain, with
`scripts/env.sh` sourced.

A path the board's run does not exercise is listed as not covered, with the
reason: another board's dynamic layer, board include or KHC baseline, a kas
fragment that only a make flag composes, a kernel fragment gated by a flag, or
a shared `files/` directory applied by another board's recipe. A recipe whose
`COMPATIBLE_MACHINE` lists only other boards' machines is left out with a note;
a value naming SoC families or overrides is noted and left to BitBake
(`--exclude-recipe <pn>` drops one that the board skips). Image and bundle
recipes get a parse only: their `do_unpack` depends on a built image. A class is
read only where a recipe inherits it, so a parse does not prove a class that
the board never uses.

The tier refuses (exit 3) while any board's `bitbake.lock` or
`.agent-build.lock` is held (one build per host), and when `kas/local.yml` is
missing (`--allow-cold` overrides). A pass shows that patches apply, `file://`
sources exist and the metadata parses, not that the image works.

## Evidence before a PR

`make check` provides the host checks. For metadata or kernel changes, targeted
BitBake preflight provides patch, configure, hardening or parse evidence for
the affected board. Reuse recorded results when their inputs match; repeating
an already validated build on the same host adds no independent CI evidence.
Runtime changes also need on-target validation. Independent CI runs off the
bench.
