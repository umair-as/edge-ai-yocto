# CLAUDE.md

@AGENTS.md

## Skills and rules

Claude Code discovers project skills in `.claude/skills/`. Use the applicable
repository rules in `.claude/rules/` when following a skill. Run `/pr-ready`
on operator request.

## Build hooks and review

- Follow the [build launcher guide](docs/dev/workflow/agent-builds.md) for detached
  builds and completion waits. Attach a background Bash wait after each
  launch or relaunch. On pickup, reattach to active runs. The wait-reminder
  hook reports the relevant run path.
- The Claude Bash pre-tool hook checks for an active BitBake or kas process
  before recognized build commands. Coordinate host ownership for other
  command paths as well.
- Use the read-only `build-watcher` agent for failure diagnosis when the log
  warrants it. Use the `yocto-rules-reviewer` before committing a recipe or
  patch change.

## Serial console MCP

Use `mcp-serial-rs` for direct UART access to authorized boards. Installation
and usage are documented in the
[mcp-serial-rs repository](https://github.com/umair-as/mcp-serial-rs).

Follow the [serial console runbook](docs/dev/bench/serial-console.md) for board
procedures and shared console viewing. Coordinate exclusive ownership with the
operator before opening the port. Release sessions and stop console tees that
this task opened when the console work is done. Leave other owners' sessions
in place.

## Parallel sessions — use git worktrees

Use separate worktrees for concurrent edits or builds that would share
checkout state. Give each worktree its own `.kas/` and `build/`.

### Setting up worktrees (operator)

Place worktrees under `.claude/worktrees/`. For a delegated task that needs
isolation, Claude Code supports `isolation: "worktree"`.

```bash
git worktree add .claude/worktrees/<topic> -b <topic>
```

Before first Yocto use, seed and verify the host overlay and shared caches
from the main checkout with the
[worktree skill](.claude/skills/yocto-worktree/SKILL.md). Use its cleanup
procedure after checking ownership and preserving any uncommitted state.

### Mid-session collision detection

Check `git status` before substantial edits or build-state changes. Check for
active builds before using or cleaning a shared build directory. Preserve
other sessions' edits, build state and resources. If concurrent work overlaps
the task or cleanup would affect another owner, coordinate isolation or handoff
with the operator before proceeding.

## Operational notes

Keep per-user permissions in `.claude/settings.local.json`. Git approval
and commit conventions are defined in [AGENTS.md](AGENTS.md#commit-style).
