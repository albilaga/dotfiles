---
name: git-worktree-stack
description: Operates this dotfiles setup's gwa/gwl/gws/gwrm/gwclean/gwsync Git worktree and stacked-branch workflow. Use when creating, inspecting, syncing, publishing, or cleaning worktrees or stacked PRs, and whenever a task mentions gwsync or gwa.
compatibility: Requires zsh and zsh.d/git-functions.zsh; optional gh-stack, Git Town, gh, jq for gh-stack metadata, and fzf.
---

# Git Worktree Stack

Use provided `gw*` commands. Do not replace them with generic worktree or stack commands.

## Run commands

Functions come from interactive zsh config. From another shell or an agent command, run:

```sh
zsh -ic 'gwl'
zsh -ic 'gwparent'
zsh -ic 'gwsync --no-push'
```

Run from target worktree. Stop on nonzero status; `gwsync` returns nonzero when any branch fails or is skipped.

Use one Rex session per project (`rex new Project -c /path/to/repo`). Inside Rex
(`REX_SESSION` set), `gwa` and `gws` open or focus a worktree tab in that same
session without changing the original shell's directory or branch. To run more
commands in the target worktree, use its tab or explicitly `cd` there; do not
assume `gwa`/`gws` changed the invoking shell. Rex calls tabs "windows".
Tab titles use the branch's final `/`-separated segment and update at shell
prompts. Pane labels retain full worktree paths for tab reuse; leave pane labels
unchanged. Outside Rex, no session or tab is created. Rex failures never fail
the Git operation.

## Commands

- `gwa <branch> [base-ref]`: create or attach sibling worktree, copy files listed in `.gwa-copy-files`, then open it (Rex tab, otherwise `cd`). Without base ref, new branch stacks on current feature branch; from default branch it starts at fresh `origin/<default>`.
- `gwl`: list worktrees offline, showing recorded parents or `unknown`.
- `gwparent [branch]`: resolve the immediate parent for a branch (current branch by default). Prints the parent on stdout, does not change refs or config, and fails if lineage is ambiguous.
- `gws`: interactively switch worktrees with fzf.
- `gwrm`: interactively remove worktree; protects main/current and prompts before losing dirty work.
- `gwclean`: remove clean merged worktrees and branches, repair lineage, then prune.
- `gwsync`: sync current branch's full chain, parent first.

`gwsync` options:

- `--no-push`: integrate parents locally without pushing. Use before review or PR preparation.
- `--link`: publish multi-branch chain through `gh stack link`; pushes branches and creates missing PRs.
- `--link-reviewed <snapshot>`: sync locally, then link only if the chain and commit IDs still match the snapshot and the default branch matches `origin`. Use this for reviewed stacks.
- `--all`: sync every worktree.
- `--dry-run`: show plan only.
- `--rebase` / `--merge`: override backend default strategy.

## Lineage and backends

`gwparent` and `gwsync` use the same resolver, regardless of backend:

1. Read shared Git config and local `gh-stack` metadata. Stop if they disagree, except when sync can verify that the old `gh-stack` parent already merged and needs fork-point recovery.
2. With no recorded lineage on GitHub, look for the exact branch's open PR on `origin`. Ignore fork PRs. Use its base only if unambiguous.
3. Otherwise use branch-creation history or unambiguous Git ancestry. Resolve the default from `origin`'s HEAD when available. A tracking upstream is not a parent.

`gwa` records known parents when creating branches. `gwsync` fetches `origin` before resolving and records newly resolved parents during sync. If resolution fails, ask for the parent and record the confirmed name before retrying:

```sh
git config "git-town-branch.$branch.parent" "$parent"
```

If shared config and the local stack still disagree, reconcile both records before retrying. Don't overwrite one based only on a guess.

Backend selection is separate: `GIT_WORKTREE_STACK=auto|ghstack|town|plain`. Auto honors a local GitHub stack catalog or configured Git Town, then prefers installed `gh-stack` for GitHub `origin`, installed Git Town, or plain Git. Nothing gets installed automatically.

Use `gwa` to create branches and `gwsync` to integrate parents. Avoid `gh stack add`, `gh stack sync`, and `gh stack rebase` here: cascading checkouts can fail when sibling branches are already checked out. Use `gwsync` to publish instead of calling `gh stack link` directly.

## PR workflow

1. Run `gwsync --no-push` from the top branch before reviewing. It resolves lineage before integrating changes. Stop on conflicts, skips, or failure; ask for confirmation if lineage is ambiguous.
2. Use `gwparent` after sync to read the current branch's immediate parent. For other layers, pass the branch name explicitly.
3. Review each layer with `git diff <immediate-parent>...<branch>` only.
4. Direct branch: push and create PR with that parent as base.
5. Reviewed multi-branch stack: write the pinned branch names and full commit IDs to a temporary file outside the repo, one `branch<TAB>commit` line per branch, default branch first and then bottom to top. From the top worktree, run `zsh -ic 'gwsync --link-reviewed "$1"' zsh /absolute/path/to/snapshot`. If sync changed the snapshot, re-review and re-test affected layers before publishing. Verify created PR heads, bases, and draft state.

Do not manually force-push. `gwsync` owns required `--force-with-lease` pushes after rebases.
