---
name: devtool-workflow
description: "Add or upgrade a Yocto recipe, iterate on recipe source patches, or recover and integrate a devtool workspace. Use for workspace-based source work and verify the permanent recipe after export. Edit metadata-only changes directly."
---

# Devtool workflow

## Choose the workflow

| Task | Start |
|---|---|
| Patch an existing application's or BSP recipe's source | `devtool modify <pn>` |
| Generate a draft recipe for new buildable software | `devtool add <pn> <fetch-uri>` or `devtool add <pn> <local-source-dir>` |
| Move a recipe to new upstream sources and review its patch stack | `devtool upgrade <pn> -V <version>`, with `-S <revision>` for Git recipes with a source pin |
| Change dependencies, packaging, a layer-owned file or a config fragment | Edit the owning metadata directly and use `prebuild-gate` where applicable |
| Resume or recover existing devtool work | Inspect the existing entry and source state before choosing an action |

For a new recipe, review the generated source pins or checksums, license and
checksum, dependencies, install rules and packaging using
`.claude/rules/recipe-metadata.md`. A local source tree is useful during
development. Give the permanent recipe a fetchable, reproducible source.
For upgrades, identify the intended release and revision first. Review
license changes, rebased or upstreamed patches, matching appends, version
preferences and the recipe that will win selection after export. Follow
project pin rules for coordinated BSP updates.

## Enter and inspect

1. Use `make shell BOARD=<board> EDGE_PROFILE=<tier>` with the intended make
   flags. For a noninteractive kas command, use the matching `make -n shell`
   composition, export the board and source `scripts/env.sh` as in AGENTS.md.
   When isolation is warranted, read the
   [worktree skill](../../../.claude/skills/yocto-worktree/SKILL.md) and use
   its seed-and-verify steps before build work. Keep the same worktree,
   board, tier and flags through verification.
2. Coordinate one BitBake workload per host before entering kas or invoking
   devtool, including status/help in this release. Check build ownership and
   active runs. The Claude Bash hook covers recognized kas, make and BitBake
   commands. Direct devtool commands and Codex rely on coordination.
3. Run `devtool status` and use the reported source path. Check which recipe
   and appends the board selects with `bitbake-layers show-recipes` and
   `show-appends`. Inspect the destination layer's Git status and diff. For
   an existing workspace entry, verify the source Git root, branch, revision,
   staged and unstaged diffs, and untracked files. Check Git status for
   in-progress operations and identify the intended patch base from the
   workspace append and source history.

## Develop and recover

- Resume a matching workspace. For mismatched ownership, a changed source
  base, or an interrupted operation, reconcile the source and workspace
  metadata before continuing. Preserve source, including needed untracked
  files, and modified workspace metadata before replacing or resetting
  anything. Keep unrelated user changes out of the export. If those changes
  cannot be isolated safely, leave the workspace intact and report the blocker.
- For a failed upgrade rebase, inspect the logged target revision and the
  actual branch and Git operation. Wrynose can abort the rebase itself and
  still prepare a candidate recipe. Resume a live rebase or replay onto the
  verified new base as appropriate. Review the resulting patch stack for
  missing changes and patches already upstream.
- Use `devtool build <pn>` for authorized recipe-level iteration. Source may
  still be uncommitted at this stage. `deploy-target` copies the recipe's
  installed files without installing runtime dependencies. Use normal
  package/image checks for integration claims and obtain target authorization
  for deployment.
- Before export, commit only the intended patch changes in the source Git
  tree, with operator confirmation per repository rules. Follow the
  `yocto-patterns.md` patch header rules. Add commits; do not
  `git commit --amend` one that came from the layer or the upstream base,
  which rewrites an existing patch or the patch base. Check the commit range against the
  recorded patch base and inspect existing patches that could be refreshed.
  For conditional `SRC_URI`, local files, or BSP source work, read the
  [Wrynose and BSP notes](references/wrynose-bsp.md).

## Export and verify

1. Select the destination from layer ownership and active collections. Use
   the owning project layer for recipe changes and a project layer root for
   vendor append export. Check the preview against the intended dynamic-layer
   path and existing append. If devtool cannot target that layout, export
   only the scoped source changes and integrate them in the existing append.
2. Preview with `devtool finish --dry-run <pn> <destination>`, then finish
   after reviewing the planned writes and removals. Check installed help for
   other releases. Use `--mode patch` when exporting local source commits as
   patches and auto mode would advance `SRCREV`. Resolve dirty-tree findings
   before export. Forced finish bypasses the check and can copy dirty tracked
   files as recipe-local files.
3. Review the whole scoped layer diff, including untracked files. Verify patch
   content, order, headers, `SRC_URI`, file placement and override scope.
   Review add/upgrade output for accidental recipe duplication, obsolete
   appends or unexpected edits. If finish fails partway, inspect both the
   destination diff and workspace state before retrying.
4. Verify `devtool status` has no entry for the recipe. Check the effective
   recipe with `bitbake-getvar -r <pn>` for `FILE`, `PV`, `SRC_URI` and
   `EXTERNALSRC`, plus the applicable `SRCREV` variables for SCM. Confirm the
   expected permanent recipe, appends, source and patches are selected and no
   temporary source override supplies them. If other workspace entries can
   affect the result, use a clean, seeded worktree. Preserve other owners'
   workspace entries.
5. Exercise ordinary BitBake fetch,
   unpack and patch via `do_patch` for source/patch integration, then the
   cheapest compile, install or package task that covers the claim. Check the
   exact board/tier/flags the claim names.
   Diagnose the first causal task error with the workspace override off.
   Report the workspace result, permanent recipe result and any unverified
   package, image or runtime claims separately.

Use a scoped `devtool reset <pn>` for authorized abandonment after preserving
work. Reset can run BitBake clean. Wrynose normally moves an internal source
tree into the workspace attic and leaves external trees in place. Check the
reported path. `--remove-work` deletes the source tree.

Follow the repository build launcher and wait/status workflow for authorized
long Make builds. Use `agent-evidence` for multi-phase work or handoff. Record
recipe, composition, source revision, export result and post-workspace task
results. A demonstrated workflow failure can go through `correction-loop`.

Sources for workflow selection and conflict examples include Michael
Opdenacker's *Devtool Hands-On Class* (Yocto Project Summit 2026.12, slides
15–17, 24–63) and the [Wrynose devtool manual](https://docs.yoctoproject.org/6.0/dev-manual/devtool.html).
The workshop ran on Blacksail. [Session and slides](https://pretalx.com/yocto-project-summit-2026-12/talk/QUUKBH/)
