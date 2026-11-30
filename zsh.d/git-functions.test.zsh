#!/bin/zsh
set -eu
source "${0:A:h}/git-functions.zsh"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/source/config" "$tmp/worktree"
print token > "$tmp/source/.env"
print settings > "$tmp/source/config/local file"
cat > "$tmp/source/.gwa-copy-files" <<'EOF'
# Local worktree files
.env
config/local file
../outside
missing
EOF

_gw_copy_files "$tmp/source" "$tmp/worktree"
cmp "$tmp/source/.env" "$tmp/worktree/.env"
cmp "$tmp/source/config/local file" "$tmp/worktree/config/local file"
cmp "$tmp/source/.gwa-copy-files" "$tmp/worktree/.gwa-copy-files"
[[ ! -e "$tmp/outside" ]]
print 'gwa copy files: ok'

# Sync must use a freshly rebased local parent, not its old remote history.
git init --bare --initial-branch=main "$tmp/origin.git" >/dev/null
git init --initial-branch=main "$tmp/repo" >/dev/null
git -C "$tmp/repo" config user.name 'Worktree Test'
git -C "$tmp/repo" config user.email 'worktree-test@example.invalid'
print main > "$tmp/repo/main.txt"
git -C "$tmp/repo" add main.txt
git -C "$tmp/repo" commit -m main >/dev/null
git -C "$tmp/repo" remote add origin "$tmp/origin.git"
git -C "$tmp/repo" push -u origin main >/dev/null 2>&1
git -C "$tmp/repo" remote set-head origin main
git -C "$tmp/repo" switch -c parent >/dev/null 2>&1
print parent > "$tmp/repo/parent.txt"
git -C "$tmp/repo" add parent.txt
git -C "$tmp/repo" commit -m parent >/dev/null
git -C "$tmp/repo" push -u origin parent >/dev/null 2>&1
git -C "$tmp/repo" config git-town-branch.parent.parent main
git -C "$tmp/repo" worktree add -b child "$tmp/child" parent >/dev/null 2>&1
git -C "$tmp/repo" config git-town-branch.child.parent parent
print child > "$tmp/child/child.txt"
git -C "$tmp/child" add child.txt
git -C "$tmp/child" commit -m child >/dev/null
git -C "$tmp/repo" switch main >/dev/null 2>&1
print updated > "$tmp/repo/updated.txt"
git -C "$tmp/repo" add updated.txt
git -C "$tmp/repo" commit -m 'update main' >/dev/null
git -C "$tmp/repo" push origin main >/dev/null 2>&1
git -C "$tmp/repo" switch parent >/dev/null 2>&1
if (cd "$tmp/child" && GIT_WORKTREE_STACK=plain git_worktree_sync --no-push); then
    git -C "$tmp/repo" merge-base --is-ancestor main parent
    git -C "$tmp/repo" merge-base --is-ancestor parent child
else
    print -u2 'gwsync rebased parent: failed'
    exit 1
fi
print 'gwsync rebased parent: ok'

# A resolved parent conflict must not be replayed by either child on restart.
git -C "$tmp/repo" worktree add -b grandchild "$tmp/grandchild" child >/dev/null 2>&1
git -C "$tmp/repo" config git-town-branch.grandchild.parent child
print grandchild > "$tmp/grandchild/grandchild.txt"
git -C "$tmp/grandchild" add grandchild.txt
git -C "$tmp/grandchild" commit -m grandchild >/dev/null
git -C "$tmp/repo" switch main >/dev/null 2>&1
print upstream > "$tmp/repo/parent.txt"
git -C "$tmp/repo" add parent.txt
git -C "$tmp/repo" commit -m 'conflicting main change' >/dev/null
git -C "$tmp/repo" push origin main >/dev/null 2>&1
git -C "$tmp/repo" switch parent >/dev/null 2>&1

if (cd "$tmp/grandchild" && GIT_WORKTREE_STACK=plain git_worktree_sync --no-push); then
    print -u2 'expected parent conflict'
    exit 1
fi
child_base=$(git -C "$tmp/repo" rev-parse refs/gwsync/bases/child)
grandchild_base=$(git -C "$tmp/repo" rev-parse refs/gwsync/bases/grandchild)
# Retrying before resolution must not consume saved child boundaries.
if (cd "$tmp/grandchild" && GIT_WORKTREE_STACK=plain git_worktree_sync --no-push); then
    print -u2 'expected paused rebase rejection'
    exit 1
fi
[[ "$(git -C "$tmp/repo" rev-parse refs/gwsync/bases/child)" == "$child_base" ]]
[[ "$(git -C "$tmp/repo" rev-parse refs/gwsync/bases/grandchild)" == "$grandchild_base" ]]
print resolved-parent > "$tmp/repo/parent.txt"
git -C "$tmp/repo" add parent.txt
GIT_EDITOR=true git -C "$tmp/repo" rebase --continue >/dev/null

# New shell proves recovery does not depend on in-memory snapshots.
functions_file="${0:A:h}/git-functions.zsh"
(cd "$tmp/grandchild" && GIT_WORKTREE_STACK=plain zsh -c \
    'source "$1"; git_worktree_sync --no-push' zsh "$functions_file")
git -C "$tmp/repo" merge-base --is-ancestor main parent
git -C "$tmp/repo" merge-base --is-ancestor parent child
git -C "$tmp/repo" merge-base --is-ancestor child grandchild
[[ "$(git -C "$tmp/repo" rev-list --count parent..child)" == 1 ]]
[[ "$(git -C "$tmp/repo" rev-list --count child..grandchild)" == 1 ]]
[[ "$(git -C "$tmp/repo" show grandchild:parent.txt)" == resolved-parent ]]
[[ "$(git -C "$tmp/repo" show grandchild:child.txt)" == child ]]
[[ "$(git -C "$tmp/repo" show grandchild:grandchild.txt)" == grandchild ]]
[[ -z "$(git -C "$tmp/repo" for-each-ref --format='%(refname)' refs/gwsync/bases/)" ]]
print 'gwsync three-layer conflict recovery: ok'

# Continuing a child's own conflict must not replay its newly integrated parent.
print upstream-child > "$tmp/repo/child.txt"
git -C "$tmp/repo" add child.txt
git -C "$tmp/repo" commit -m 'parent adds child file' >/dev/null
if (cd "$tmp/grandchild" && GIT_WORKTREE_STACK=plain git_worktree_sync --no-push); then
    print -u2 'expected child conflict'
    exit 1
fi
print resolved-child > "$tmp/child/child.txt"
git -C "$tmp/child" add child.txt
GIT_EDITOR=true git -C "$tmp/child" rebase --continue >/dev/null
child_tip=$(git -C "$tmp/repo" rev-parse child)
(cd "$tmp/grandchild" && GIT_WORKTREE_STACK=plain zsh -c \
    'source "$1"; git_worktree_sync --no-push' zsh "$functions_file")
[[ "$(git -C "$tmp/repo" rev-parse child)" == "$child_tip" ]]
git -C "$tmp/repo" merge-base --is-ancestor child grandchild
[[ "$(git -C "$tmp/repo" rev-list --count parent..child)" == 1 ]]
[[ "$(git -C "$tmp/repo" rev-list --count child..grandchild)" == 1 ]]
[[ "$(git -C "$tmp/repo" show grandchild:child.txt)" == resolved-child ]]
[[ -z "$(git -C "$tmp/repo" for-each-ref --format='%(refname)' refs/gwsync/bases/)" ]]
print 'gwsync manually continued child: ok'

# Squashed stacked PRs retain their old PR bases after all parents land on main.
for recovery in stack reflog missing partial; do
(
    git init --initial-branch=main "$tmp/merged-$recovery" >/dev/null
    cd "$tmp/merged-$recovery"
    git config user.name 'Worktree Test'
    git config user.email 'worktree-test@example.invalid'
    print main > main.txt
    git add .
    git commit -m main >/dev/null
    git init --bare --initial-branch=main "$tmp/merged-origin-$recovery.git" >/dev/null
    git remote add origin https://github.com/test/merged.git
    git config "url.$tmp/merged-origin-$recovery.git.insteadOf" https://github.com/test/merged.git
    git push -u origin main >/dev/null 2>&1
    for name in bottom middle top; do
        git switch -c "$name" >/dev/null 2>&1
        print "$name" > "$name.txt"
        git add .
        git commit -m "$name" >/dev/null
    done
    old_top=$(git rev-parse top)
    git worktree add -b leaf "$tmp/leaf-$recovery" top >/dev/null 2>&1
    print leaf > "$tmp/leaf-$recovery/leaf.txt"
    git -C "$tmp/leaf-$recovery" add .
    git -C "$tmp/leaf-$recovery" commit -m leaf >/dev/null
    if [[ "$recovery" == reflog || "$recovery" == missing ]]; then
        print amended-top > top.txt
        git add .
        git commit --amend --no-edit >/dev/null
        git -C "$tmp/leaf-$recovery" rebase --onto top "$old_top" >/dev/null
    fi
    if [[ "$recovery" == partial ]]; then
        git switch middle >/dev/null 2>&1
        git merge --squash top >/dev/null
        git commit -m 'squash top into middle' >/dev/null
        git push origin bottom middle >/dev/null 2>&1
        git switch main >/dev/null 2>&1
    else
        git switch main >/dev/null 2>&1
        git merge --squash top >/dev/null
        git commit -m 'squash stack' >/dev/null
        git push origin main >/dev/null 2>&1
    fi
    cd "$tmp/leaf-$recovery"
    state=$(git rev-parse --git-path gh-stack)
    print '{"stacks":[{"trunk":{"branch":"main"},"branches":[{"branch":"bottom"},{"branch":"middle"},{"branch":"top"},{"branch":"leaf"}]}]}' \
        | jq --arg base "$old_top" '.stacks[0].branches[3].base = $base' > "$state"
    cp "$state" "$tmp/state-before"
    git config git-town-branch.leaf.parent main
    _GW_HAS_GHSTACK=yes
    # Keep all Git traffic local while presenting a GitHub remote to sync.
    git() {
        if [[ "$*" == 'remote get-url origin' ]]; then
            print https://github.com/test/merged.git
        else
            command git "$@"
        fi
    }
    gh() {
        if [[ "$1 $2" == 'repo view' ]]; then
            print main
        elif [[ "$1 $2" == 'pr list' ]]; then
            while (( $# )); do
                if [[ "$1" == --head ]]; then
                    case "$2" in
                        bottom) [[ "$recovery" == partial ]] && print null || print main ;;
                        middle) [[ "$recovery" == partial ]] && print null || print bottom ;;
                        top) print middle ;;
                        cycle) print cycle ;;
                        *) print null ;;
                    esac
                    return 0
                fi
                shift
            done
            return 1
        else
            return 1
        fi
    }
    if [[ "$recovery" == partial ]]; then
        _gw_is_merged_into top middle https://github.com/test/merged.git
    else
        _gw_is_merged_into top main https://github.com/test/merged.git
    fi
    if _gw_is_merged_into leaf main https://github.com/test/merged.git \
        || _gw_is_merged_into cycle main https://github.com/test/merged.git; then
        print -u2 'unmerged or cyclic PR must not count as merged'
        exit 1
    fi
    if [[ "$recovery" == partial ]]; then
        git branch -D top >/dev/null
        new_parent=middle
        expected_chain=$'main\nbottom\nmiddle\nleaf'
    else
        git branch -D bottom middle top >/dev/null
        new_parent=main
        expected_chain=$'main\nleaf'
    fi
    if [[ "$recovery" == missing ]]; then
        git reflog expire --expire=now HEAD
        tip=$(git rev-parse HEAD)
        if GIT_WORKTREE_STACK=ghstack git_worktree_sync --no-push; then
            print -u2 'sync must reject an unknown parent boundary'
            exit 1
        fi
        cmp "$state" "$tmp/state-before"
        [[ "$(git rev-parse HEAD)" == "$tip" ]]
        [[ ! -d "$(git rev-parse --git-path rebase-merge)" ]]
        exit 0
    fi
    GIT_WORKTREE_STACK=ghstack git_worktree_sync --dry-run --no-push || exit 1
    cmp "$state" "$tmp/state-before"
    GIT_WORKTREE_STACK=ghstack git_worktree_sync --no-push || exit 1
    [[ "$(_gw_branch_chain leaf main https://github.com/test/merged.git)" == "$expected_chain" ]]
    [[ "$(git config git-town-branch.leaf.parent)" == "$new_parent" ]]
    git merge-base --is-ancestor "$new_parent" leaf
    [[ "$(git rev-list --count "$new_parent..leaf")" == 1 ]]
    [[ "$(git show leaf:leaf.txt)" == leaf ]]
    [[ -z "$(git for-each-ref --format='%(refname)' refs/gwsync/bases/leaf)" ]]
    # A second sync must not resurrect the stale stack or replay merged commits.
    tip=$(git rev-parse HEAD)
    GIT_WORKTREE_STACK=ghstack git_worktree_sync --no-push || exit 1
    [[ "$(git rev-parse HEAD)" == "$tip" ]]
)
done
print 'gwsync merged-parent retargeting and boundary recovery: ok'

# A recreated branch's newest PR takes precedence over historical merged PRs.
(
    cd "$tmp/child"
    gh() {
        local state_filter='' query=''
        while (( $# )); do
            case "$1" in
                --state) state_filter="$2"; shift ;;
                --jq) query="$2"; shift ;;
            esac
            shift
        done
        print -r -- "$pr_data" | jq --arg state_filter "$state_filter" \
            'if $state_filter == "merged" then map(select(.state == "MERGED")) else . end' \
            | jq -r "$query"
    }
    for pr_state in OPEN CLOSED; do
        pr_data=$(jq -nc --arg state "$pr_state" \
            '[{number: 979, state: $state, baseRefName: "main"},
              {number: 806, state: "MERGED", baseRefName: "main"}]')
        if _gw_is_merged_into child main https://github.com/test/reused.git; then
            print -u2 "newest $pr_state PR must not count as merged"
            exit 1
        fi
    done
    pr_data='[{"number":979,"state":"MERGED","baseRefName":"main"}]'
    _gw_is_merged_into child main https://github.com/test/reused.git
    pr_data='[]'
    if _gw_is_merged_into child main https://github.com/test/reused.git; then
        print -u2 'branch without PR or merged ancestry must not count as merged'
        exit 1
    fi
    _gw_is_merged_into main main https://github.com/test/reused.git
)
print 'gwsync recreated branch merge detection: ok'

# A sync that changes reviewed commits must not push even its first layer.
(
    git init --bare --initial-branch=main "$tmp/review-origin.git" >/dev/null
    git init --initial-branch=main "$tmp/review" >/dev/null
    cd "$tmp/review"
    git config user.name 'Worktree Test'
    git config user.email 'worktree-test@example.invalid'
    git remote add origin "$tmp/review-origin.git"
    git commit --allow-empty -qm main
    git push -qu origin main
    git worktree add -qb bottom "$tmp/review-bottom" main
    print bottom > "$tmp/review-bottom/bottom.txt"
    git -C "$tmp/review-bottom" add bottom.txt
    git -C "$tmp/review-bottom" commit -qm bottom
    git worktree add -qb top "$tmp/review-top" bottom
    print top > "$tmp/review-top/top.txt"
    git -C "$tmp/review-top" add top.txt
    git -C "$tmp/review-top" commit -qm top
    git push -qu origin bottom top
    git config git-town-branch.bottom.parent main
    git config git-town-branch.top.parent bottom
    export GIT_WORKTREE_STACK=ghstack
    _GW_HAS_GHSTACK=yes
    link_calls="$tmp/link-calls"
    gh() {
        [[ "$*" == 'stack link --remote origin --base main bottom top' ]] || return 1
        print linked >> "$link_calls"
    }
    save_reviewed_stack() {
        local branch
        for branch in main bottom top; do
            printf '%s\t%s\n' "$branch" "$(git rev-parse "refs/heads/$branch")"
        done > "$tmp/reviewed-stack"
    }
    save_reviewed_stack
    (cd "$tmp/review-top" && git_worktree_sync --link-reviewed "$tmp/reviewed-stack") || exit 1
    [[ "$(< "$link_calls")" == linked ]]
    rm "$link_calls"

    print updated > main.txt
    git add main.txt
    git commit -qm 'advance main after review'
    git push -q origin main
    remote_heads=$(git ls-remote origin refs/heads/bottom refs/heads/top)
    if (cd "$tmp/review-top" && git_worktree_sync --link-reviewed "$tmp/reviewed-stack"); then
        print -u2 'expected stale review to block publication'
        exit 1
    fi
    git merge-base --is-ancestor main top
    [[ ! -e "$link_calls" ]]
    [[ "$(git ls-remote origin refs/heads/bottom refs/heads/top)" == "$remote_heads" ]]

    save_reviewed_stack
    (cd "$tmp/review-top" && git_worktree_sync --link-reviewed "$tmp/reviewed-stack") || exit 1
    [[ "$(< "$link_calls")" == linked ]]
    rm "$link_calls"

    git commit --allow-empty -qm 'local main is ahead of origin'
    (cd "$tmp/review-top" && git_worktree_sync --no-push) || exit 1
    save_reviewed_stack
    if (cd "$tmp/review-top" && git_worktree_sync --link-reviewed "$tmp/reviewed-stack"); then
        print -u2 'expected unpublished default branch commit to block publication'
        exit 1
    fi
    [[ ! -e "$link_calls" ]]
    [[ "$(git ls-remote origin refs/heads/bottom refs/heads/top)" == "$remote_heads" ]]
)
print 'gwsync reviewed stack publication: ok'

(
    git init --bare --initial-branch=release "$tmp/lineage-origin.git" >/dev/null
    git init --initial-branch=release "$tmp/lineage" >/dev/null
    cd "$tmp/lineage"
    git config user.name 'Worktree Test'
    git config user.email 'worktree-test@example.invalid'
    git remote add origin "$tmp/lineage-origin.git"
    git commit --allow-empty -qm release
    git push -qu origin release
    git switch -qc foundation release
    git commit --allow-empty -qm foundation
    git push -qu origin foundation
    git switch -qc layer
    git commit --allow-empty -qm layer
    git_worktree_list > "$tmp/lineage-list"
    grep -q -- '-> unknown' "$tmp/lineage-list"
    [[ "$(git_worktree_parent)" == foundation ]]
    [[ "$(git_worktree_parent foundation)" == release ]]
    ! git config --get git-town-branch.layer.parent

    git branch equally-close foundation
    if GIT_WORKTREE_STACK=plain git_worktree_sync --no-push > "$tmp/ambiguous-parent" 2>&1; then
        print -u2 'expected ambiguous ancestry to block sync'
        exit 1
    fi
    grep -q "Cannot infer the parent of 'layer'" "$tmp/ambiguous-parent"
    git branch -d equally-close >/dev/null
    GIT_WORKTREE_STACK=plain git_worktree_sync --dry-run --no-push || exit 1
    ! git config --get git-town-branch.layer.parent
    GIT_WORKTREE_STACK=plain git_worktree_sync --no-push || exit 1
    [[ "$(git config git-town-branch.layer.parent)" == foundation ]]
    git config git-town-branch.foundation.parent layer
    if git_worktree_parent layer > "$tmp/cyclic-lineage" 2>&1; then
        print -u2 'expected cyclic lineage to block resolution'
        exit 1
    fi
    grep -q 'Cycle in branch lineage' "$tmp/cyclic-lineage"
    git config git-town-branch.foundation.parent release

    git config --unset git-town-branch.layer.parent
    git branch pr-base release
    git config git-town-branch.pr-base.parent release
    git() {
        if [[ "$*" == 'remote get-url origin' ]]; then
            print git@github.com:test/lineage.git
        else
            command git "$@"
        fi
    }
    gh() {
        [[ "$*" == 'pr list --repo test/lineage --head layer --state open --json '* ]] || return 1
        print '[{"isCrossRepository":true,"baseRefName":"fork-base"},{"isCrossRepository":false,"baseRefName":"pr-base"}]' \
            | jq -r "${argv[-1]}"
    }
    [[ "$(git_worktree_parent layer)" == pr-base ]]

    print '{"stacks":[{"trunk":{"branch":"release"},"branches":[{"branch":"foundation"},{"branch":"layer"}]}]}' > .git/gh-stack
    [[ "$(GIT_WORKTREE_STACK=plain git_worktree_parent layer)" == foundation ]]
    git config git-town-branch.layer.parent release
    if GIT_WORKTREE_STACK=plain git_worktree_sync --no-push > "$tmp/conflicting-parent" 2>&1; then
        print -u2 'expected conflicting sources to block sync'
        exit 1
    fi
    grep -q "Conflicting parents for 'layer'" "$tmp/conflicting-parent"
    [[ "$(git config git-town-branch.layer.parent)" == release ]]

    _GW_HAS_GHSTACK=yes
    rm .git/gh-stack
    GIT_WORKTREE_STACK=auto git_worktree_sync --dry-run --no-push > "$tmp/auto-backend" 2>&1 || exit 1
    grep -q 'Backend: ghstack' "$tmp/auto-backend"
    mkdir "$tmp/bin"
    printf '#!/bin/sh\nexit 1\n' > "$tmp/bin/git-town"
    chmod +x "$tmp/bin/git-town"
    export PATH="$tmp/bin:$PATH"
    git config git-town.main-branch release
    GIT_WORKTREE_STACK=auto git_worktree_sync --dry-run --no-push > "$tmp/configured-backend" 2>&1 || exit 1
    grep -q 'Backend: town' "$tmp/configured-backend"
)
print 'worktree automatic lineage and backend selection: ok'
