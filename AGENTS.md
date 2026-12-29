# AGENTS.md

Shared project guidance for coding agents. [CLAUDE.md](CLAUDE.md) imports
this file and documents Claude Code integration.

## What this repo is

This agent-driven project builds Yocto 6.0 (wrynose) with kas and
the `edge-ai` distro. The maintainer reviews and authors changes. Match
validation effort to the change and state what the checks cover.

| `BOARD` | Platform | Kernel |
|---|---|---|
| `rzv2l` (default) | Renesas RZ/V2L SMARC EVK | `linux-renesas` 6.12 CIP |
| `raspberrypi5` | Raspberry Pi 5 | `linux-edge-mainline` 6.18 stable |
| `ventuno-q` | Arduino VENTUNO Q | `linux-qcom` 6.18 |

See [README.md](README.md) for platform scope and
[ADR-0011](docs/adr/0011-per-board-kernel-base.md) for provider selection.

## Build commands

Use `make` to select the board, tier and capability flags. `make help` is the
target and flag catalogue.

| Goal | Command |
|---|---|
| Build an image | `make base`, `make dev` or `make prod` |
| Build a RAUC bundle | `make bundle IMAGE=dev` or `make bundle IMAGE=prod` |
| Parse metadata | `make parse BOARD=<board>` |
| Build one changed recipe | `bitbake <recipe>` in `make shell BOARD=<board>` |
| Try cheap checks before a long build (optional) | `make preflight BOARD=<board>` plans them, `PREFLIGHT_ARGS=--bitbake` runs them |
| Run repository and host checks | `make check` |
| Configure and check the prod kernel | `make kernel-hardening-check BOARD=<board>` where a board baseline exists |
| Inspect the build environment | `make shell BOARD=<board>` or `make layers BOARD=<board>` |

Pass build settings as Make arguments. For example, `make dev JTAG=1 BPF=1`
composes capability fragments, and `LAYOUT=emmc` selects the eMMC layout.
The build directory records its selected layout. The board composes its own
accelerator. See the [build system guide](docs/dev/workflow/build-system.md).

## KAS composition

`kas/base.yml` holds the distro and common layer pins.
`kas/machines/<board>.yml` selects the board, BSP and accelerator.
`kas/local.yml`, when present, supplies host settings such as shared
`DL_DIR` and `SSTATE_DIR`. Build output lives in `build/<BOARD>/`. Kas
manages upstream checkouts under `.kas/`. Carry layer changes in tracked
metadata or the appropriate pin or patch mechanism.
[Layer hosting](docs/adr/0002-layer-hosting.md)

When a standalone kas command is needed, export the board and source
`scripts/env.sh` in the same shell before invoking kas. Pass the full
composition from `make -s stack BOARD=<board> <flags>`. Make and the
environment script pin both directories in linked worktrees. Bare kas can
clone layers into the checkout root.

## Conventions

- Use repository-relative product paths and public references in tracked
  files. Keep host paths, board IPs, credentials and references to local
  working files out of tracked content, commit messages and PR bodies. Keep
  host build settings in the ignored kas overlay. Keep agent-tooling paths
  out of product recipes and scripts. Keep internal comparisons with other
  projects in local notes and frame commit messages and PRs around Edge.
- `meta-edge-distro` owns distro identity and defaults, including SPDX 3.0
  and CVE reporting. `meta-edge-bsp` owns board and image integration.
  Put vendor-specific appends in the corresponding `dynamic-layers/`
  collection. Board data lives in
  `meta-edge-bsp/conf/machine/include/edge-board-<MACHINE>.inc`.
- Shared kernel policy lives in
  `meta-edge-bsp/recipes-kernel/linux/edge-kernel-policy.inc`. Consult
  the policy and the supported board baseline before making a hardening
  claim. [Kernel config and KSPP evidence](docs/security/kernel-config/README.md)

## Commit style

Use Conventional Commits, `<type>(<scope>): <subject>`, with an imperative
subject, no trailing period and at most 72 characters for the full subject line.
Types are `feat`, `fix`, `docs`, `build`, `chore`, `ci`, `style`, `perf`,
`refactor`, `test`, and `revert`. Use a layer or area scope, such as `build`,
`distro`, `bsp/kernel`, `bsp/security`, `rauc-ota`, or `images`. Scopes may
contain `/` and `-`. Release notes omit `chore`, `ci`, and `style`.
[Commit convention](docs/adr/0007-conventional-commits-changelog.md)

Get operator confirmation before state-changing Git operations, including
staging, commits, branch changes, tags and pushes. Read-only inspection is
part of normal review. Confirm in advance before bypassing a hook.

## Git hooks

Run `make hooks` once per clone. The commit hook checks staged paths for
private-key material, vendor archives and prebuilt objects. The commit-message hooks check Conventional Commits,
subject length, local paths and AI co-author trailers. `make check` also
checks relevant committed messages. See `.pre-commit-config.yaml` and
`scripts/hooks/` for the checks and their coverage.

### AI attribution

Omit AI `Co-Authored-By:` and `Assisted-by:` trailers on new work and
generated-with footers in PR descriptions. Keep existing attribution.
Follow [the patch header rules](.claude/rules/yocto-patterns.md#patch-headers)
for shipped patches, including preservation of backport headers. Record
how a change was produced when it matters to review.

## Validating behaviour changes

Match the evidence to the claim. Use a check independent of model judgment
for changes that classify or filter inputs, suppress vulnerability findings,
or can silently omit expected output.

- Compare old and new results on real inputs when possible. Keep other
  inputs comparable and explain the full delta, including additions and
  removals.
- For CVE and VEX dispositions, verify each claim against primary sources
  and the shipped product, version and configuration.
- For runtime claims, use evidence from the identified image and board.
  Build, test and lint results establish the checks they ran.
- Record reproducible commands, observed outcomes and unverified claims in
  the change record or commit body.
  [Evidence and continuity](docs/dev/workflow/agent-workflow.md)

## Working economically

- Inspect the smallest relevant surface first. Build a changed
  recipe directly when that is quick. `make preflight` is optional, for cheap evidence before
  an image, bundle or kernel build ([prebuild-gate](.claude/skills/prebuild-gate/SKILL.md)).
  Do not repeat a check that a build from the same inputs already covers.
  Build an image when the claim requires it. On failure, identify the first causal
  error and cite its log. Change the failing condition before retrying.
- Coordinate shared build and bench ownership. Run one BitBake workload per
  host. Launch long builds through the detached launcher, report the run and
  its read-only attach command, and use launcher status or wait to monitor it.
  [Build launcher guide](docs/dev/workflow/agent-builds.md)
- Before concurrent edits or build-state changes, use an isolated checkout
  when needed and follow the [worktree skill](.claude/skills/yocto-worktree/SKILL.md)
  to seed and verify shared caches. Preserve existing source and build state.
- Use [agent-evidence](.claude/skills/agent-evidence/SKILL.md) for multi-phase
  work, pickup and handoff. Keep long reviews and evidence in the ignored
  scratch directory. Use [correction-loop](.claude/skills/correction-loop/SKILL.md)
  for demonstrated mistakes. Describe whether a proposed check is advisory,
  executable or already enforced.
- Keep edits scoped and stop at the requested milestone.

## Branch strategy

Use short-lived branches off protected, linear `main` and merge through PRs.
Name a single-scope branch `<scope>/<topic>` or use `<type>/<topic>` for
a cross-scope change. Worktrees provide isolation for this workflow.

Before opening a PR, pass `make check` and include its final `RESULT:` line
in the PR body. For changes that affect parsing or builds, also have
BitBake evidence for the affected board: a passing build of the changed
recipes or image from the same inputs, or the targeted preflight. [CI guide](docs/dev/workflow/ci.md)

Release with annotated `vMAJOR.MINOR.PATCH` tags. The tag, `DISTRO_VERSION`
and RAUC bundle version must agree.

## Where detailed guidance lives

Where a skill and `.claude/rules/` disagree, follow the rules.

| Task | Read |
|---|---|
| Yocto conventions, patch headers and pin changes | [Yocto patterns](.claude/rules/yocto-patterns.md) |
| Recipe metadata and comments | [Recipe metadata](.claude/rules/recipe-metadata.md), [Comment style](.claude/rules/comment-style.md) |
| Project documentation | [Docs style](.claude/rules/docs-style.md) |
| Cross-compiling outside BitBake | [Cross-compilation](.claude/rules/cross-compilation.md) |
| Architecture and board wiring | [ADR index](docs/adr/README.md), [Board catalogue](.claude/references/board-catalogue.md) |
| Layer compatibility | [Layer checks](docs/dev/workflow/layer-compatibility.md) |
| Source patches, recipe updates and workspace recovery | [Devtool workflow](.claude/skills/devtool-workflow/SKILL.md) |
| Kernel configuration and runtime hardening assessment | [Kernel hardening assessment](.claude/skills/kernel-hardening-assessment/SKILL.md) |
| Vulnerability triage, SBOM, SELinux and platform security | [Security index](docs/security/README.md), [Vulnerability handling](docs/security/vuln-handling.md) |
| OTA and rollback | [OTA updates](docs/dev/ota/README.md), [Rollback tests](docs/dev/ota/rollback-test-plan.md) |
| Boot chain, netboot and eMMC | [Boot chain](docs/dev/bootchain/README.md), [Netboot](docs/dev/netboot/README.md), [eMMC](docs/dev/emmc/README.md) |
| Flashing and kernel debugging | [Flashing media](docs/dev/bench/flashing-media.md), [JTAG](docs/dev/jtag/README.md) |
| On-target containers | [Podman and Quadlet](docs/dev/containers/README.md) |
| DRP-AI | [DRP-AI index](docs/drp-ai/README.md) |
