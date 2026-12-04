# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when
working with code in this repository.

Project orientation, build commands, repo layout, conventions, and
task routing live in the agent-agnostic file:

@AGENTS.md

The rest of this file is Claude-Code-specific tooling that does not
apply to other agents.

## Skills available

`.claude/skills/` holds six repo-local skills:

- `devtool-workflow` — iterating on recipe source (U-Boot,
  `linux-renesas`, app) via `devtool` instead of hand-editing patches.
  Cited as a field guide by `.claude/rules/yocto-patterns.md` ("Patch
  iteration — when to reach for devtool").
- `yocto-worktree` — isolated worktrees for subagent/parallel builds:
  `kas/local.yml` seeding, shared-cache verification, branch naming
  before PR, locked-worktree cleanup. Companion to §"Parallel sessions"
  below.
- `prebuild-gate` — when to run `make preflight` before an image or bundle
  build and how to read it (host tier, BitBake tier, uncovered paths).
- `pr-ready` — operator-invoked (`/pr-ready`): hardware gate, `make check`
  / targeted preflight, diff and commit hygiene, independent review, PR body.
- `agent-evidence` — shared decision trail, session pickup and explicit pause;
  durable records and long reports stay in the ignored scratch directory
  (`docs/dev/agent-workflow.md`).
- `correction-loop` — turn demonstrated agent mistakes into scoped, verified
  guards; record unsupported claims and unavailable verification honestly.

General plugin workflows, including superpowers, defer to these domain rules.
Use `yocto-worktree` for build isolation and `docs/dev/agent-workflow.md` for
shared evidence; generic worktree setup and fresh-verification rules do not
authorize an unseeded build, an unnecessary rebuild or taking over the bench.

After every `agent-build.py start` or relaunch, attach
`agent-build.py wait <run-dir>` as a background Bash task (no `--timeout`)
in the same turn; its exit is the completion notification. On pickup,
run `agent-build.py list` in each worktree that may have started runs and
re-attach a wait to each run still running.
`.claude/hooks/build-wait-reminder.py` (PostToolUse and PostToolUseFailure) names each new run
directory after a start: a reminder, not enforcement
(`docs/dev/agent-builds.md`).

`.claude/agents/build-watcher.md` is a read-only subagent that reports
one `scripts/agent-build/agent-build.py` run in five lines and, on a
failure, the first causal error from the task log. It is optional failure
diagnosis, for a failure log worth keeping out of the main context; the
background wait above, not the watcher, carries completion.

`.claude/agents/yocto-rules-reviewer.md` is a read-only subagent (Sonnet)
that reviews a recipe/patch/kas diff against `.claude/rules/` and reports
only rule violations with file:line. `pr-ready` uses it; run it directly
before committing a recipe or patch change.

Where a skill and `.claude/rules/` ever disagree, **the rules win** —
they are repo-specific and wrynose-current.

## Serial console MCP

`mcp-serial-rs` gives direct UART access to the board
(`serial_list_ports`, `serial_open`, `serial_exec`,
`serial_read_until`). Prefer it over asking the operator to relay
console output — especially for U-Boot work and for boot states where
sshd is not up. The board's USB-serial adapter enumerates as
`/dev/ttyUSB0`, 115200 baud.

- Board-driving procedures (reboot-and-read, stop autoboot, U-Boot commands,
  console IP) have one entry point: `docs/dev/serial-console.md`, built on
  `serial-console-tee.py`. Use its subcommands; do not write a new watcher or
  stop-autoboot script, and add missing behaviour to the tool with a selftest case.
- The device cannot be shared: `serial_close` before the operator
  starts `tio`, and expect open to fail while a `tio` session holds
  the port.
- Stop every console tee when the board work is done
  (`serial-console-tee.py stop --log <log>`); `serial-console-tee.py list`
  must show none running before a session ends.
- When the operator should see the console too (board bring-up, power
  cycles, U-Boot work), run `scripts/dev/serial-console-tee.py serve`
  detached instead of the MCP session: the operator `tail -f`s its log,
  and commands go in with `serial-console-tee.py send --expect …`. Use
  the `/dev/serial/by-id/` path; the adapter re-enumerates on board
  power cycles and the tee reopens it.
- When grepping operator-captured `tio` logs, the file can contain
  high-bit control bytes that make vanilla `grep` treat it as binary
  and silently skip lines. Use `grep -a` or `strings <log> | grep …`
  so U-Boot/firmware output isn't filtered out.

## Permission allowlist

`.claude/settings.local.json` is the per-user allowlist. The
scaffold did not seed it; tune it yourself or use
`/fewer-permission-prompts` after a couple of sessions to derive a
list from actual usage.

## Parallel sessions — use git worktrees

This repo is frequently driven by more than one Claude instance at
once (e.g. one doing a layer port while another is shaping the build
plumbing). When that happens, every concurrent session MUST work in
its own git worktree, not the main checkout. Two agents editing the
same working tree race each other on file writes, on `.kas/` state,
and on `build/conf/` regeneration; recovery via rebase or reflog gets
ugly fast.

### Setting up worktrees (operator)

Worktrees live **inside the repo, under `.claude/worktrees/`** — not as
siblings of the checkout. That keeps them next to the agent-harness
worktrees `isolation: "worktree"` creates, and out of the parent
directory.

```bash
# From the repo root:
git worktree add .claude/worktrees/<topic> -b <topic>
```

`cd` into the worktree and spawn the Claude instance there. Each
worktree gets its own working tree, its own `.kas/`, its own `build/`.
Clean up when the topic merges:

```bash
git worktree remove .claude/worktrees/<topic>
```

For task-scoped subagents spawned from inside one session, prefer
`isolation: "worktree"` on the Agent tool rather than running them
in-place against the same tree.

### Seed `kas/local.yml` first — a fresh worktree does not have it

`kas/local.yml` is gitignored (`.gitignore:17`), so **it does not exist
in a new worktree**. The Makefile then composes only the tracked
`kas/base.yml:kas/machines/$(BOARD).yml` (it appends `kas/local.yml` when
present) and the build runs with no shared `DL_DIR`/`SSTATE_DIR` — cold,
hours instead of minutes. Nothing warns you; it just builds slowly.

Seed and verify before the first build, from the main checkout root:

```bash
.claude/skills/yocto-worktree/scripts/seed-and-verify.sh <worktree-dir>
```

See the `yocto-worktree` skill for exit-code handling and cleanup. If
the script reports `kas/local.yml` missing in the *main* checkout, stop
and ask the operator — do not invent cache paths.

Layer setup stays fast regardless: `KAS_REPO_REF_DIR` defaults to
`/mnt/yocto-nvme/layers-wrynose` in the `Makefile` and `scripts/env.sh`,
so git alternates work without `local.yml`. Only sstate and downloads
go missing — the expensive half.

### Once seeded, the first build is fast (sstate reuse)

Sstate keys are recipe task *signatures* — a hash of recipe content,
variables, and source inputs — not build paths. A seeded worktree shares
`SSTATE_DIR` and `DL_DIR` (operator-set to a shared fast-storage cache in
`kas/local.yml`) with the main checkout, so a build started right after a
recent full build on main is almost entirely a sstate restore: bitbake
re-links task outputs from that cache rather than recompiling. Expect
minutes, not hours.

What the first `make base` in a new worktree actually pays:

- **kas layer setup** — clones/checks out upstream layers into `.kas/`.
  `KAS_REPO_REF_DIR` (operator-set to a host-local layer cache) supplies
  git alternates; object copy from local disk, no network fetch. Seconds
  per layer.
- **sstate restore** — bitbake populates `build/<BOARD>/tmp/` from sstate for
  every recipe whose signature matches. File copies from NVMe, not
  compiles.
- **recipe rebuild** — only recipes modified in the worktree miss sstate
  and actually compile.

Concurrent builds (worktree + main) share the same `SSTATE_DIR`.
Bitbake serialises sstate writes via `sstate.lock`; writes don't
corrupt, but two builds hitting the same recipe simultaneously queue
briefly on the lock.

### Mid-session collision detection

Before starting build-running or build-polluting work, or a substantial
multi-file change (not just when spawning a subagent), run `git status`
first. If unrelated uncommitted changes from a different thread are
already sitting in the tree, don't silently add to them — flag it and
ask whether the new work should go in its own worktree instead. Skip
this for minimal/single-file changes.

Before any destructive move (`rm -rf <anything>`, `make purge`, mass
file deletions, branch resets), check for signs of another instance:

- `git status` — uncommitted state you didn't author.
- `git log --oneline -20` — recent commits with unfamiliar topic.
- `.kas/`, `build/`, root-level upstream layer clones — kas-touching
  activity may be live from another shell.
- Open editor lockfiles, `.swp` files, `*.lock` files newer than your
  session start.

If signs are present:

1. Stop. Surface what you found to the operator before acting.
2. Do **not** clean up state you didn't create. A "stale" upstream
   clone at repo root may be another instance's in-flight work; a
   "stale" `build/conf/` may belong to a build the other instance
   has running.
3. Confirm with the operator whether to:
   - Move your work into a worktree before continuing, or
   - Pause until the other session lands, or
   - Proceed on a tightly-scoped change that doesn't touch shared paths.

Default to pausing. The cost of asking is one round-trip; the cost of
overwriting another agent's diff is much higher.

## Operational notes

- **Long-running builds.** `bitbake edge-image-base` from cold cache
  takes 1-3 hours. Run via `make` (which wraps `kas shell -c`) and
  let it complete; do not poll.
- **Upstream layers are kas-managed under `.kas/`.** `meta-renesas`,
  `bitbake`, `openembedded-core`, and the rest land in `.kas/` (the
  KAS work dir; gitignored) after the first kas invocation, pinned per
  `kas/base.yml`. Don't edit them by hand — kas resets on each run.
  See `docs/adr/0002-layer-hosting.md`.
- **Git workflow lives in `AGENTS.md`** (Commit style + Branch
  strategy). Do not run `git add`, `git commit`, `git branch`,
  `git tag`, or other state-changing git commands without operator
  confirmation. If a change feels like it warrants a commit, stop and ask.
- **Commit trailers.** No `Assisted-by:` and no `Co-Authored-By:` for an AI
  tool, in commits or PR bodies, and no generated-with footer. This
  overrides the harness default, which emits them. The rule and the why
  live in `AGENTS.md` §"AI attribution".
