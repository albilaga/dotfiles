---
name: git-worktree-stack
description: Operates this dotfiles setup's gwa/gwl/gws/gwrm/gwclean/gwsync Git worktree and stacked-branch workflow. Use when creating, inspecting, syncing, publishing, or cleaning worktrees or stacked PRs, and whenever a task mentions gwsync or gwa.
compatibility: Requires zsh and zsh.d/git-functions.zsh; optional gh-stack, Git Town, gh, fzf.
---

# Git Worktree Stack

Use provided `gw*` commands. Do not replace them with generic worktree or stack commands.

## Run commands

Functions come from interactive zsh config. From another shell or an agent command, run:

```sh
zsh -ic 'gwl'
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
- `gwl`: list worktrees as branch, parent, path, commit, and flags.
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

Immediate parent is shared Git config:

```sh
git config --get "git-town-branch.$(git branch --show-current).parent"
```

This key is canonical shared lineage across worktrees. Existing per-worktree `gh-stack` state may provide a local parent hint; `gwsync` falls back to shared lineage when that state does not contain the branch. `gwl` displays resolved parent. Backend selection is `GIT_WORKTREE_STACK=auto|ghstack|town|plain`; auto prefers `gh-stack` for GitHub, then Git Town, then plain Git.

Never run `gh stack add`, `gh stack sync`, or `gh stack rebase` in this layout. Their state is per-worktree and their checkout cascade fails when sibling branches are checked out elsewhere. Let `gwa` create lineage and let `gwsync` integrate branches. Use `gwsync --link`, not direct `gh stack link`, to publish a chain.

## PR workflow

1. Read current branch's immediate parent from shared lineage. If absent, infer it from ancestry/PR metadata; ask when ambiguous, then record confirmed parent with `git config "git-town-branch.<branch>.parent" "<parent>"`.
2. Run `gwsync --no-push` from top branch before reviewing. Stop on conflicts, skips, or failure.
3. Review each layer with `git diff <immediate-parent>...<branch>` only.
4. Direct branch: push and create PR with that parent as base.
5. Reviewed multi-branch stack: write the pinned branch names and full commit IDs to a temporary file outside the repo, one `branch<TAB>commit` line per branch, default branch first and then bottom to top. From the top worktree, run `zsh -ic 'gwsync --link-reviewed "$1"' zsh /absolute/path/to/snapshot`. If sync changed the snapshot, re-review and re-test affected layers before publishing. Verify created PR heads, bases, and draft state.

Do not manually force-push. `gwsync` owns required `--force-with-lease` pushes after rebases.
