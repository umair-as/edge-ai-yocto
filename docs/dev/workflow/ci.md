# CI

The checks run locally, before a pull request, not on GitHub afterwards. The
only GitHub workflow publishes release notes.

| What | Where | When |
|---|---|---|
| `make check` | any checkout, seconds, no kas | before every pull request; the RESULT line goes in the PR body |
| `make preflight` | the build host, in the checkout being built | optional, before an expensive build |
| `.github/workflows/release-notes.yml` | GitHub | `v*` tag push: git-cliff notes → GitHub Release |

Action versions are SHA-pinned and bumped monthly by Dependabot
(`.github/dependabot.yml`). Pre-commit (`make hooks`) refuses staged private
keys, non-conventional commit subjects and commit messages that fail the
commit-message check at commit time.

## `make check`

`scripts/ci/check.sh`, against `origin/main` (`CHECK_BASE=` to change it):

- repository invariants (`scripts/ci/repo-lint.sh`): wrynose override syntax,
  `Upstream-Status` on every patch, no agent paths, host home paths or key
  material in shipped files, no tracked archives or prebuilt objects, relative
  doc links resolve, required recipe header fields (SUMMARY of at most 80
  characters, DESCRIPTION of at most 3 lines, HOMEPAGE, SECTION, LICENSE,
  LIC_FILES_CHKSUM except for CLOSED, image and bundle recipes, no BUGTRACKER
  pointing at this repository), and every new commit message passing
  `scripts/hooks/check-commit-message.sh`: no AI `Co-Authored-By:`, no
  `scratch/` or `/home/<user>/` paths, a subject of at most 72 characters
- the private-key guard over all tracked files
- shellcheck at warning level on every shell script
- the ModelPack unit tests, the systemd-boot RAUC backend selftest, the
  commit-message check and preflight mapping selftests, and the on-device
  check suites selftest (the suites' parsers and runner pass on fixtures, and
  each suite assembles and lists its checks as a file, on stdin and sourced)
- the build target sets selftest: the Makefile's bitbake-running targets, the
  build launcher's `BUILD_TARGETS` and the parallel-build hook's
  `MAKE_BUILD_TARGETS` name the same targets
- the serial-console tee, VENTUNO Q flash tool and build launcher selftests and
  the agent evidence helper tests (pytest), only when the tool or its tests
  changed (tens of seconds each; `CHECK_ALL=1` forces them)

## `make preflight`

`scripts/ci/preflight.py` maps the changed paths (everything since the merge base
with `origin/main`: commits, uncommitted and untracked files;
or `--base REF`, or `--paths`) to the cheapest check that exercises them, for
one board:

```bash
make preflight BOARD=rzv2l                           # print the plan, run nothing
make preflight BOARD=rzv2l PREFLIGHT_ARGS=--bitbake  # run the planned tasks
```

It is an optional way to get cheap evidence before an image, bundle or kernel
build. For a recipe that builds quickly, `bitbake <recipe>` covers more and
needs no preflight first. Host checks are in `make check`.

With `--bitbake` it runs `do_patch` on the touched recipes (a deleted bbappend
counts for its recipe, and a shared `files/` directory counts for the recipes
that add it through `${EDGE_BSP_LAYERDIR}`), kernel `do_configure` for kernel
paths, the KSPP gate (`make kernel-hardening-check`) for fragments, the kernel
policy and KHC baselines on a board that has a baseline, and otherwise a parse for metadata and for kas files
in the selected kas stack. Pass the same Make flags and layout as the intended
build. The plan and the tasks both use the composition from
`make -s stack`, including the remembered layout when none is supplied, with
the tier from `EDGE_PROFILE=` (default `dev`) and the kas command from `KAS=`.
`kernel-hardening-check` uses its own Make target and prod profile by default.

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

It refuses (exit 3) if it cannot acquire the launcher's host lock,
if a board's `bitbake.lock` or `.agent-build.lock` is held in the current
checkout, if recipe or kernel tasks would run with a `LAYOUT` other than the
one the build directory holds, or when `kas/local.yml` is missing
(`--allow-cold` overrides).
Exit 0 alone is not evidence: a plan, or a change no check applies to, also
exits 0 and says that nothing ran. `N BitBake check(s) passed` on the last line
means they ran.
A pass shows that patches apply, `file://`
sources exist and the metadata parses, not that the image works.
