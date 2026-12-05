# ============================================================================
# Shared git helpers (module-level)
# ----------------------------------------------------------------------------
# Single source of truth for colored output, gh detection, default-branch
# resolution, and merged-detection. Used by BOTH git_cleanup_branches and the
# git worktree helpers below. Prefixed _gw_ to namespace them.
# ============================================================================

_GW_RED='\033[0;31m'
_GW_GREEN='\033[0;32m'
_GW_YELLOW='\033[1;33m'
_GW_BLUE='\033[0;34m'
_GW_CYAN='\033[0;36m'
_GW_NC='\033[0m'

# Diagnostics go to STDERR so they never pollute command substitutions that
# capture a helper's real (stdout) return value, e.g. default_branch=$(...).
_gw_info()    { echo -e "${_GW_BLUE}[INFO]${_GW_NC} $1" >&2; }
_gw_success() { echo -e "${_GW_GREEN}[SUCCESS]${_GW_NC} $1" >&2; }
_gw_warning() { echo -e "${_GW_YELLOW}[WARNING]${_GW_NC} $1" >&2; }
_gw_error()   { echo -e "${_GW_RED}[ERROR]${_GW_NC} $1" >&2; }

# True if inside a git repo.
_gw_in_repo() { git rev-parse --git-dir >/dev/null 2>&1; }

# gh availability. Default warns (mirrors original check_gh_cli). Pass "quiet"
# to suppress the warning (used by worktree internals that probe gh silently).
_gw_check_gh_cli() {
    if ! command -v gh &> /dev/null; then
        [[ "$1" == "quiet" ]] || _gw_warning "GitHub CLI (gh) not found. Skipping merge checks for GitHub repositories."
        return 1
    fi
    return 0
}

# Extract "owner/repo" from a github remote URL (mirrors original sed pipeline).
_gw_github_repo_path() {
    echo "$1" | sed -E 's|.*github\.com[/:](.*)(\.git)?$|\1|' | sed 's|\.git$||'
}

_gw_get_default_branch() {
    local remote_url="$1" branch
    if [[ -n "$remote_url" ]]; then
        branch=$(git ls-remote --symref origin HEAD 2>/dev/null | awk '$1 == "ref:" && $3 == "HEAD" { sub(/^refs\/heads\//, "", $2); print $2 }') || branch=""
        if [[ -z "$branch" ]]; then
            branch=$(git symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null) || branch=""
            branch="${branch#refs/remotes/origin/}"
        fi
    fi
    if [[ -z "$branch" ]]; then
        branch=$(git config --get git-town.main-branch 2>/dev/null) || branch=""
    fi
    if [[ -z "$branch" ]] && ! git show-ref --verify --quiet refs/heads/main \
       && git show-ref --verify --quiet refs/heads/master; then
        branch=master
    fi
    print -r -- "${branch:-main}"
}

# Merged-via-GitHub PR check. Mirrors original is_branch_merged_gh.
_gw_is_merged_gh() {
    local branch="$1"
    local default_branch="$2"
    local remote_url="$3"

    if ! _gw_check_gh_cli; then
        return 1
    fi

    local repo_path=$(_gw_github_repo_path "$remote_url")
    local pr_state=$(gh pr list --repo "$repo_path" --head "$branch" --state merged --json state --jq '.[0].state' 2>/dev/null)

    if [[ "$pr_state" == "MERGED" ]]; then
        return 0
    fi
    return 1
}

# Merged-via-git ancestry check. Mirrors original is_branch_merged_git.
_gw_is_merged_git() {
    local branch="$1"
    local default_branch="$2"

    git fetch origin "$default_branch" >/dev/null 2>&1 || return 1

    local merge_base=$(git merge-base "$branch" "origin/$default_branch" 2>/dev/null || echo "")
    local branch_commit=$(git rev-parse "$branch" 2>/dev/null || echo "")

    if [[ -n "$merge_base" && -n "$branch_commit" && "$merge_base" == "$branch_commit" ]]; then
        return 0
    fi
    return 1
}

# Convenience unifier (gh first for GitHub remotes, then git). Used ONLY by the
# worktree cleanup; git_cleanup_branches keeps its original inline branching so
# its messages stay identical.
_gw_is_branch_merged() {
    local branch="$1"
    local default_branch="$2"
    local remote_url="$3"

    if _gw_remote_is_github "$remote_url"; then
        _gw_is_merged_gh "$branch" "$default_branch" "$remote_url" && return 0
    fi
    _gw_is_merged_git "$branch" "$default_branch"
}

# Follow merged PR bases: stacked PRs can land in a parent before reaching $2.
# Bound the walk so stale or cyclic PR metadata cannot loop forever.
_gw_is_merged_into() {
    local branch="$1" base="$2" remote_url="$3"
    if _gw_remote_is_github "$remote_url" && _gw_check_gh_cli quiet; then
        local base_ref current="$branch" depth
        for (( depth = 0; depth < 32; depth++ )); do
            # Recreated branches can share a name with an older merged PR.
            base_ref=$(gh pr list --repo "$(_gw_github_repo_path "$remote_url")" \
                --head "$current" --state all --json number,state,baseRefName \
                --jq 'sort_by(.number) | last | select(.state == "MERGED") | .baseRefName' 2>/dev/null) || break
            [[ "$base_ref" == "$base" ]] && return 0
            [[ -z "$base_ref" || "$base_ref" == null || "$base_ref" == "$current" ]] && break
            current="$base_ref"
        done
    fi
    git merge-base --is-ancestor "$branch" "refs/remotes/origin/$base" 2>/dev/null
}

# ============================================================================
# Branch cleanup
# ----------------------------------------------------------------------------
# Deletes local branches that are merged (via GitHub PR or git ancestry) or no
# longer present on the remote. Delegates merged-detection to the shared _gw_*
# helpers above (behavior identical to the original implementation).
# ============================================================================
git_cleanup_branches() {
    _gw_info "Starting branch cleanup..."

    if ! _gw_in_repo; then
        _gw_error "Not in a git repository!"
        return 1
    fi

    local current_branch=$(git branch --show-current)
    _gw_info "Current branch: $current_branch"

    local remote_url=$(git remote get-url origin 2>/dev/null || echo "")
    if [[ -z "$remote_url" ]]; then
        _gw_warning "No remote 'origin' found."
        remote_url=""
    else
        _gw_info "Remote URL: $remote_url"
    fi

    local default_branch=$(_gw_get_default_branch "$remote_url")
    _gw_info "Default branch: $default_branch"

    _gw_info "Fetching remote information..."
    git fetch --prune >/dev/null 2>&1 || _gw_warning "Failed to fetch remote information"

    local branches_to_check=$(git branch --format='%(refname:short)' | grep -v "^$current_branch$" | grep -v "^$default_branch$" || true)

    if [[ -z "$branches_to_check" ]]; then
        _gw_info "No branches to check for cleanup."
        return 0
    fi

    local deleted_count=0

    while IFS= read -r branch; do
        [[ -z "$branch" ]] && continue

        _gw_info "Checking branch: $branch"

        if git ls-remote --exit-code --heads origin "$branch" >/dev/null 2>&1; then
            _gw_info "  Branch exists on remote"

            if _gw_remote_is_github "$remote_url"; then
                if _gw_is_merged_gh "$branch" "$default_branch" "$remote_url"; then
                    _gw_success "  Branch is merged (via GitHub API) - deleting"
                    git branch -D "$branch"
                    ((deleted_count++))
                elif _gw_is_merged_git "$branch" "$default_branch"; then
                    _gw_success "  Branch is merged (via git) - deleting"
                    git branch -D "$branch"
                    ((deleted_count++))
                else
                    _gw_info "  Branch is not merged - keeping"
                fi
            else
                if _gw_is_merged_git "$branch" "$default_branch"; then
                    _gw_success "  Branch is merged - deleting"
                    git branch -D "$branch"
                    ((deleted_count++))
                else
                    _gw_info "  Branch is not merged - keeping"
                fi
            fi
        else
            _gw_success "  Branch doesn't exist on remote - deleting"
            git branch -D "$branch"
            ((deleted_count++))
        fi
    done <<< "$branches_to_check"

    _gw_success "Branch cleanup completed. Deleted $deleted_count branches."
}

# Create some useful aliases
alias gcb='git_cleanup_branches'
alias git_prune_branches='git_cleanup_branches'

# Optional: Add a shorter alias
alias gclean='git_cleanup_branches'



# Optional: Auto-cleanup function (use with caution)
git_auto_cleanup() {
    echo "⚠️  This will automatically clean up branches. Continue? (y/N)"
    read -r response
    if [[ "$response" =~ ^[Yy]$ ]]; then
        git_cleanup_branches
    else
        echo "Cleanup cancelled."
    fi
}

# ============================================================================
# Git WORKTREE management (gw* namespace)
# ----------------------------------------------------------------------------
# Convention: worktrees are SIBLINGS of the main repo under
#   ${GIT_WORKTREE_DIR:-<repo-parent>/<repo-name>.worktrees}/<branch-leaf>
# Branch refs keep their slashes (feature/foo); the on-disk worktree uses only
# the last segment (foo). The base dir anchors on the MAIN worktree, so this is
# correct even when invoked from INSIDE a linked worktree.
#
# Commands:
#   gwa <branch> [base-ref]  add a worktree (new/existing/remote branch), copy
#                            paths listed in .gwa-copy-files, then open it.
#                            A NEW branch with no base-ref STACKS on the current
#                            branch using the detected stacking backend; on
#                            main/master it branches off fresh origin/<default>.
#   gwl                      pretty list of worktrees (with parent branch)
#   gws                      fzf-switch between worktrees
#   gwrm                     fzf-remove a worktree (protects main/current/dirty)
#   gwclean                  remove MERGED worktrees, delete branches, prune
#   gwparent [branch]        resolve a branch's immediate parent
#   gwsync                   sync a worktree's branch with its parent chain
#
# GIT_WORKTREE_STACK=auto|ghstack|town|plain selects how to integrate parents:
#   town           git town sync in each worktree, in parent-first order.
#   ghstack/plain  our own worktree-safe rebase cascade. gh stack link publishes
#                  GitHub PRs without checking out branches in other worktrees.
# The parent resolver is independent of the backend. Known lineage is stored in
# git-town-branch.<branch>.parent, shared by all worktrees.
# ============================================================================

# --- internals -------------------------------------------------------------

# Absolute path of the MAIN worktree (NOT the current one). The first record of
# `worktree list --porcelain` is always the main worktree.
_gw_main_worktree() {
    git worktree list --porcelain 2>/dev/null \
        | awk '/^worktree /{print substr($0, 10); exit}'
}

# Use the branch's last segment as its safe path leaf (spaces -> dash).
_gw_sanitize_leaf() {
    local leaf="${1##*/}"
    echo "${leaf// /-}"
}

# Base directory under which worktrees are created.
_gw_base_dir() {
    if [[ -n "$GIT_WORKTREE_DIR" ]]; then
        # ${~...} tilde-expands the value (~/wt -> $HOME/wt); :A then makes it
        # absolute. Without the ~ flag, :A would yield a literal "$PWD/~/wt".
        local d=${~GIT_WORKTREE_DIR}
        echo "${d:A}"
        return 0
    fi
    local main
    main="$(_gw_main_worktree)"
    [[ -z "$main" ]] && return 1
    echo "${main:h}/${main:t}.worktrees"
}

# On-disk path for a branch's worktree.
_gw_path_for_branch() {
    local base leaf
    base="$(_gw_base_dir)" || return 1
    leaf="$(_gw_sanitize_leaf "$1")"
    echo "${base}/${leaf}"
}

# True if the worktree at $1 has uncommitted/untracked changes.
# $2 == "tracked" narrows it to TRACKED changes only. Untracked junk (build
# output, logs, .env) never blocks a rebase or a --ff-only merge, so sync must
# not treat it as dirty -- gwrm/gwclean keep the default, where an untracked
# file IS work you can lose.
_gw_is_dirty() {
    local mode=normal
    [[ "${2-}" == tracked ]] && mode=no
    [[ -n "$(git -C "$1" status --porcelain "--untracked-files=$mode" 2>/dev/null)" ]]
}

# Parse `git worktree list --porcelain` into parallel 1-indexed globals:
#   _GW_WT_PATH  _GW_WT_HEAD  _GW_WT_BRANCH  _GW_WT_FLAGS
# branch = short name ("" if detached/bare). flags = comma list of
# detached,bare,locked. Uses process substitution so the arrays persist in the
# current shell (a pipe would lose them to a subshell).
_gw_parse_worktrees() {
    _GW_WT_PATH=(); _GW_WT_HEAD=(); _GW_WT_BRANCH=(); _GW_WT_FLAGS=()
    # NOTE: do NOT name a variable `path` here -- in zsh `path` is tied to $PATH.
    local line wtpath head branch flags
    wtpath=""; head=""; branch=""; flags=""

    _gw_flush() {
        [[ -z "$wtpath" ]] && return
        _GW_WT_PATH+=("$wtpath")
        _GW_WT_HEAD+=("$head")
        _GW_WT_BRANCH+=("$branch")
        _GW_WT_FLAGS+=("$flags")
        wtpath=""; head=""; branch=""; flags=""
    }

    while IFS= read -r line; do
        if [[ -z "$line" ]]; then
            _gw_flush
            continue
        fi
        case "$line" in
            "worktree "*) wtpath="${line#worktree }" ;;
            "HEAD "*)     head="${line#HEAD }" ;;
            "branch "*)   branch="${${line#branch }#refs/heads/}" ;;
            "detached")   flags="${flags:+$flags,}detached" ;;
            "bare")       flags="${flags:+$flags,}bare" ;;
            "locked"*)    flags="${flags:+$flags,}locked" ;;
        esac
    done < <(git worktree list --porcelain 2>/dev/null)
    _gw_flush
    unfunction _gw_flush 2>/dev/null
}

# Emit one TSV row per worktree:
#   path<TAB>branch<TAB>head<TAB>flags<TAB>parent
# (branch shown as "(detached)" when empty; flags include main/current/dirty;
# parent comes from the offline lineage hint, "-" when unknown). Drives the
# pretty list + the fzf picker. Keep flags in field 4 -- _gw_fzf_pick matches it.
_gw_list_tsv() {
    _gw_parse_worktrees
    local main_top current_top i wtpath branch head flags annotated parent
    main_top="$(_gw_main_worktree)"
    current_top="$(git rev-parse --show-toplevel 2>/dev/null)"
    for (( i = 1; i <= ${#_GW_WT_PATH[@]}; i++ )); do
        wtpath="${_GW_WT_PATH[$i]}"
        head="${_GW_WT_HEAD[$i]}"
        branch="${_GW_WT_BRANCH[$i]:-(detached)}"
        flags="${_GW_WT_FLAGS[$i]}"
        annotated="$flags"
        [[ "$wtpath" == "$main_top" ]]    && annotated="${annotated:+$annotated,}main"
        [[ "$wtpath" == "$current_top" ]] && annotated="${annotated:+$annotated,}current"
        _gw_is_dirty "$wtpath"            && annotated="${annotated:+$annotated,}dirty"
        parent=""
        if [[ -n "${_GW_WT_BRANCH[$i]}" ]]; then
            parent=$(_gw_recorded_parent "${_GW_WT_BRANCH[$i]}" "" 2>/dev/null) || parent=unknown
        fi
        printf '%s\t%s\t%s\t%s\t%s\n' "$wtpath" "$branch" "${head:0:9}" "${annotated:--}" "${parent:--}"
    done
}

# fzf picker over worktrees. Echoes the selected PATH (field 1) on stdout.
# Hides the path column from view (--with-nth=2..) but carries it through.
# $1 = header. $2 (optional) = exclude value tested against the FLAGS field
# (e.g. "main") via an awk exact-field match (no grep substring bugs).
_gw_fzf_pick() {
    local header="$1" exclude="$2"
    _gw_list_tsv \
        | awk -F'\t' -v ex="$exclude" '
            ex == "" { print; next }
            {
                n = split($4, f, ",")
                for (i = 1; i <= n; i++) if (f[i] == ex) next
                print
            }' \
        | fzf --header="$header" --delimiter='\t' --with-nth=2.. \
              --preview 'p=$(echo {} | cut -f1); echo "Path: $p"; echo; git -C "$p" log --oneline --decorate -10 2>/dev/null' \
              --preview-window=right,60% \
        | cut -f1
}

# Resolve a ref to a worktree start-point: prefer the up-to-date origin/<ref>
# (fetched with an explicit refspec so it works on narrowed-refspec clones),
# else a local ref. Echoes the start point; returns 1 if the ref exists nowhere.
_gw_resolve_start_point() {
    local ref="$1" remote_url="$2"
    if [[ -n "$remote_url" ]] && git ls-remote --exit-code --heads origin "$ref" >/dev/null 2>&1; then
        git fetch origin "+refs/heads/${ref}:refs/remotes/origin/${ref}" >/dev/null 2>&1
        echo "origin/$ref"
        return 0
    fi
    git rev-parse --verify --quiet "$ref" >/dev/null && { echo "$ref"; return 0; }
    return 1
}

# --- stacking backend detection --------------------------------------------

# True when origin lives on github.com ($1 = optional pre-fetched remote URL).
_gw_remote_is_github() {
    local url="${1-}"
    [[ -z "$url" ]] && url=$(git remote get-url origin 2>/dev/null || echo "")
    local github_url='^((https?|git)://|ssh://([^/@]+@)?)github\.com/|^([^/@:]+@)?github\.com:'
    [[ "$url" =~ "$github_url" ]]
}

# gh + the github/gh-stack extension.
_gw_has_ghstack() {
    if [[ -z "${_GW_HAS_GHSTACK-}" ]]; then
        _GW_HAS_GHSTACK=no
        if [[ -x "${XDG_DATA_HOME:-$HOME/.local/share}/gh/extensions/gh-stack/gh-stack" ]]; then
            _GW_HAS_GHSTACK=yes
        elif command -v gh >/dev/null 2>&1 && gh extension list 2>/dev/null | grep -q 'gh-stack'; then
            _GW_HAS_GHSTACK=yes
        fi
    fi
    [[ "$_GW_HAS_GHSTACK" == yes ]]
}

_gw_has_town() { command -v git-town >/dev/null 2>&1; }

_gw_stack_backend() {
    case "${GIT_WORKTREE_STACK:-auto}" in
        ghstack) _gw_has_ghstack && { print ghstack; return 0; } ;;
        town)    _gw_has_town && { print town; return 0; } ;;
        plain)   print plain; return 0 ;;
        auto)
            if _gw_remote_is_github && _gw_has_ghstack && _gw_ghstack_state >/dev/null; then
                print ghstack
            elif _gw_has_town && { git config --get git-town.main-branch >/dev/null \
                || [[ -f "$(git rev-parse --show-toplevel)/.git-town.toml" ]]; }; then
                print town
            elif _gw_remote_is_github && _gw_has_ghstack; then
                print ghstack
            elif _gw_has_town; then
                print town
            else
                print plain
            fi
            return 0 ;;
    esac
    _gw_error "Unavailable or unknown GIT_WORKTREE_STACK backend: $GIT_WORKTREE_STACK"
    return 1
}

# --- lineage (who is this branch stacked on?) -------------------------------

# Current gh-stack shares its catalog; older versions wrote to the owning worktree.
_gw_ghstack_state() {
    local branch="${1-}" file owner
    local -a files
    files=("$(git rev-parse --path-format=absolute --git-common-dir)/gh-stack"
           "$(git rev-parse --absolute-git-dir)/gh-stack")
    if [[ -n "$branch" ]]; then
        owner=$(_gw_worktree_of_branch "$branch") || owner=""
        if [[ -n "$owner" ]]; then
            files+=("$(git -C "$owner" rev-parse --absolute-git-dir)/gh-stack")
        fi
    fi
    for file in "${(@u)files}"; do
        [[ -f "$file" ]] || continue
        if jq -e --arg b "$branch" 'any(.stacks[].branches[]; $b == "" or .branch == $b)' \
            "$file" >/dev/null 2>&1; then
            print -r -- "$file"
            return 0
        fi
    done
    return 1
}

_gw_recorded_parent() {
    local branch="$1" remote_url="$2" file shared gh_parent
    local -a chain
    shared=$(git config --get "git-town-branch.$branch.parent" 2>/dev/null) || shared=""
    file=$(_gw_ghstack_state "$branch") || file=""
    if [[ -n "$file" ]]; then
        chain=( "${(f)$(jq -r --arg b "$branch" '
            .stacks[] | select(any(.branches[]; .branch == $b))
            | [.trunk.branch] + [.branches[].branch]
            | .[0:index($b)][]' "$file")}" )
        gh_parent="${chain[-1]-}"
    fi

    if [[ -n "$shared" && -n "$gh_parent" && "$shared" != "$gh_parent" ]]; then
        # Sync still needs the old fork point when the gh-stack parent already landed.
        local ancestor
        if [[ -n "$remote_url" && "${chain[(Ie)$shared]}" != 0 ]]; then
            for ancestor in "${chain[@]:0:$(( $#chain - 1 ))}"; do
                if _gw_is_merged_into "$gh_parent" "$ancestor" "$remote_url"; then
                    print -r -- "$gh_parent"
                    return 0
                fi
            done
        fi
        _gw_error "Conflicting parents for '$branch': shared config says '$shared', gh-stack says '$gh_parent'."
        return 2
    fi

    [[ -n "$shared" || -n "$gh_parent" ]] || return 1
    print -r -- "${shared:-$gh_parent}"
}

_gw_infer_parent() {
    local branch="$1" default_branch="$2" head default_tip fork created
    head=$(git rev-parse --verify "refs/heads/$branch" 2>/dev/null) \
        || head=$(git rev-parse --verify "refs/remotes/origin/$branch" 2>/dev/null) || return 1
    created=$(git reflog show --format=%gs "refs/heads/$branch" 2>/dev/null | tail -n 1)
    if [[ "$created" == "branch: Created from "* ]]; then
        created="${created#branch: Created from }"
        created="${created#refs/heads/}"
        created="${created#refs/remotes/origin/}"
        created="${created#origin/}"
        if [[ "$created" != HEAD && "$created" != "$branch" ]] \
           && { git show-ref --verify --quiet "refs/heads/$created" \
               || git show-ref --verify --quiet "refs/remotes/origin/$created"; }; then
            print -r -- "$created"
            return 0
        fi
    fi

    default_tip=$(git rev-parse --verify "refs/remotes/origin/$default_branch" 2>/dev/null) \
        || default_tip=$(git rev-parse --verify "refs/heads/$default_branch" 2>/dev/null) || return 1
    fork=$(git merge-base "$default_tip" "$head") || return 1

    local refs ref name tip common best="$fork" closest="$default_branch" exact=1 ambiguous=0
    refs=$(git for-each-ref --format='%(refname) %(objectname)' refs/heads refs/remotes/origin) || return 1
    while read -r ref tip; do
        name="${ref#refs/heads/}"
        name="${name#refs/remotes/origin/}"
        [[ "$name" != HEAD && "$name" != "$branch" && "$name" != "$default_branch" ]] || continue
        [[ "$tip" != "$head" || "$head" == "$fork" ]] || return 1
        common=$(git merge-base "$head" "$tip") || continue
        [[ "$common" != "$fork" && "$common" != "$head" ]] || continue
        if [[ "$common" == "$best" ]]; then
            if [[ "$name" != "$closest" ]]; then
                ambiguous=1
            elif [[ "$common" == "$tip" ]]; then
                exact=1
            fi
        elif git merge-base --is-ancestor "$best" "$common"; then
            best="$common"
            closest="$name"
            exact=0
            [[ "$common" == "$tip" ]] && exact=1
            ambiguous=0
        elif ! git merge-base --is-ancestor "$common" "$best"; then
            return 1
        fi
    done <<< "$refs"

    (( exact && ! ambiguous )) || return 1
    print -r -- "$closest"
}

_gw_resolve_parent() {
    local branch="$1" default_branch="$2" remote_url="$3" parent rc
    if parent=$(_gw_recorded_parent "$branch" "$remote_url"); then
        print -r -- "$parent"
        return 0
    else
        rc=$?
        (( rc == 1 )) || return 1
    fi
    if _gw_remote_is_github "$remote_url" && _gw_check_gh_cli quiet; then
        parent=$(gh pr list --repo "$(_gw_github_repo_path "$remote_url")" \
            --head "$branch" --state open --json baseRefName,isCrossRepository \
            --jq 'map(select(.isCrossRepository == false) | .baseRefName) | unique[]' 2>/dev/null) || parent=""
        if [[ "$parent" == *$'\n'* ]]; then
            _gw_error "Multiple open PR bases for '$branch'; confirm its parent before syncing."
            return 1
        elif [[ -n "$parent" ]]; then
            print -r -- "$parent"
            return 0
        fi
    fi
    if _gw_infer_parent "$branch" "$default_branch"; then
        return 0
    fi
    _gw_error "Cannot infer the parent of '$branch'. Confirm it and record it in git-town-branch.$branch.parent."
    return 1
}

# Trunk first. Abort before sync if a link is unknown or cyclic.
_gw_branch_chain() {
    local branch="$1" default_branch="$2" remote_url="$3" parent
    local -a chain
    while [[ "$branch" != "$default_branch" ]]; do
        if (( ${chain[(Ie)$branch]} )); then
            _gw_error "Cycle in branch lineage at '$branch'."
            return 1
        fi
        chain=("$branch" "${chain[@]}")
        parent=$(_gw_resolve_parent "$branch" "$default_branch" "$remote_url") || return 1
        if [[ "$parent" == -* ]] || ! git check-ref-format "refs/heads/$parent"; then
            _gw_error "Invalid parent '$parent' for '$branch'."
            return 1
        fi
        branch="$parent"
    done
    print -l -- "$default_branch" "${chain[@]}"
}

git_worktree_parent() {
    local branch="${1-}" remote_url default_branch chain
    _gw_in_repo || { _gw_error "Not in a git repository!"; return 1; }
    [[ -n "$branch" ]] || branch=$(git branch --show-current)
    [[ -n "$branch" ]] || { _gw_error "Detached HEAD; specify a branch."; return 1; }
    remote_url=$(git remote get-url origin 2>/dev/null) || remote_url=""
    default_branch=$(_gw_get_default_branch "$remote_url")
    [[ "$branch" != "$default_branch" ]] || { _gw_error "'$branch' has no parent; it is the default branch."; return 1; }
    chain=$(_gw_branch_chain "$branch" "$default_branch" "$remote_url") || return 1
    local -a branches
    branches=( "${(f)chain}" )
    print -r -- "${branches[-2]}"
}

# --- worktree-safe ref plumbing --------------------------------------------

# Path of the worktree that has $1 checked out ("" / return 1 when none does).
_gw_worktree_of_branch() {
    local target="$1" i
    _gw_parse_worktrees
    for (( i = 1; i <= ${#_GW_WT_BRANCH[@]}; i++ )); do
        if [[ "${_GW_WT_BRANCH[$i]}" == "$target" ]]; then
            echo "${_GW_WT_PATH[$i]}"
            return 0
        fi
    done
    return 1
}

# Fast-forward local <$1> to origin/<$1> from ANY worktree.
# `git fetch origin b:b` refuses outright when b is checked out somewhere ("
# refusing to fetch into branch ... checked out at ..."), so when a worktree
# owns the branch we run a --ff-only merge inside that worktree instead. This is
# the fix for the trap where `git town sync` silently no-ops in a linked
# worktree because its parent branch is stale in the main worktree.
_gw_ff_branch() {
    local branch="$1" owner
    git ls-remote --exit-code --heads origin "$branch" >/dev/null 2>&1 || return 0
    git fetch origin "+refs/heads/${branch}:refs/remotes/origin/${branch}" >/dev/null 2>&1

    owner="$(_gw_worktree_of_branch "$branch")"
    if [[ -z "$owner" ]]; then
        if git fetch origin "${branch}:${branch}" >/dev/null 2>&1; then
            _gw_info "  fast-forwarded $branch"
        else
            _gw_warning "  $branch has diverged from origin/$branch (left as-is)"
        fi
        return 0
    fi

    if [[ "$(git -C "$owner" rev-parse HEAD)" == "$(git -C "$owner" rev-parse "origin/$branch" 2>/dev/null)" ]]; then
        return 0
    fi
    if _gw_is_dirty "$owner" tracked; then
        _gw_warning "  $branch is checked out in a dirty worktree ($owner); not fast-forwarding"
        return 0
    fi
    if git -C "$owner" merge --ff-only "origin/$branch" >/dev/null 2>&1; then
        _gw_info "  fast-forwarded $branch (in ${owner:t})"
    else
        _gw_warning "  could not fast-forward $branch (diverged from origin/$branch)"
    fi
}

# --- stacked branch creation ------------------------------------------------

# Record who <$1> is stacked on. git-town's config key is the store for every
# backend: it is plain `git config` (readable with or without git-town), it
# lives in the common config so all worktrees see it, and git-town picks it up
# for free when it is installed.
_gw_set_lineage() {
    local child="$1" parent="$2"
    if git config "git-town-branch.${child}.parent" "$parent" >/dev/null 2>&1; then
        _gw_success "lineage: '$child' is a child of '$parent'"
    else
        _gw_warning "Could not record lineage for '$child' (stacked on '$parent' regardless)."
    fi
}

# Forget branch $1's lineage after it is gone, hoisting its children onto its
# own parent (falling back to $2). Without the re-parent, deleting a merged
# mid-stack branch would leave its children pointing at a ref that no longer
# exists and gwsync would fail trying to rebase onto it.
_gw_drop_lineage() {
    local gone="$1" fallback="$2" grandparent key child
    grandparent="$(git config "git-town-branch.${gone}.parent" 2>/dev/null)"
    [[ -z "$grandparent" ]] && grandparent="$fallback"

    for key in ${(f)"$(git config --name-only --get-regexp '^git-town-branch\..*\.parent$' 2>/dev/null)"}; do
        [[ "$(git config "$key" 2>/dev/null)" == "$gone" ]] || continue
        child="${${key#git-town-branch.}%.parent}"
        git config "$key" "$grandparent" >/dev/null 2>&1 \
            && _gw_info "  re-parented '$child' -> '$grandparent'"
    done
    git config --remove-section "git-town-branch.${gone}" >/dev/null 2>&1
}

# Rex switches tabs, not this shell's directory; failures must never block Git.
_gw_open_worktree() {
    local wt_path="$1" windows window_id branch created block_id session_id client_id
    if [[ -z "${REX_BLOCK:-}" ]]; then
        cd "$wt_path"
        return $?
    fi
    command -v rex >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || return 0
    windows=$(rex window ls -s "$REX_BLOCK" --json 2>/dev/null) || return 0
    # Pane labels retain worktree identity independently of the visible tab title.
    window_id=$(print -r -- "$windows" | jq -r --arg cwd "$wt_path" \
        '[.windows[] | select(.label == $cwd or any(.layers[]?.blocks[]?; .label == $cwd))][0].window_id // empty' \
        2>/dev/null) || return 0
    if [[ -n "$window_id" ]]; then
        rex focus -s "$REX_BLOCK" "$window_id" >/dev/null 2>&1 || return 0
    else
        branch=$(git -C "$wt_path" branch --show-current 2>/dev/null) || branch=""
        [[ -n "$branch" ]] || branch="${wt_path:t}"
        created=$(rex window new -s "$REX_BLOCK" "${branch##*/}" -c "$wt_path" --focus --json 2>/dev/null) || return 0
        window_id=$(print -r -- "$created" | jq -er '.window_id // empty' 2>/dev/null) || return 0
        if block_id=$(print -r -- "$created" | jq -er '.block_ids[0] // empty' 2>/dev/null); then
            rex block rename -s "$REX_BLOCK" "$block_id" "$wt_path" >/dev/null 2>&1 || true
        fi
    fi
    # Server focus doesn't necessarily switch the tab visible in Rex.app.
    session_id=$(print -r -- "$windows" | jq -er '.session_id // empty' 2>/dev/null) || return 0
    client_id=$(rex client ls -s "$REX_BLOCK" --json 2>/dev/null | jq -er \
        '[.clients[] | select(.info.kind == "app")] | if length == 1 then .[0].client_id else empty end' \
        2>/dev/null) || return 0
    rex -C "$client_id" do session.select "session_id=$session_id" "window_id=$window_id" >/dev/null 2>&1 || true
}

_gw_rex_update_tab_title() {
    [[ -n "${REX_BLOCK:-}" ]] || return 0
    command -v rex >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || return 0
    local repo_root branch context block window_id
    repo_root=$(git rev-parse --show-toplevel 2>/dev/null) || return 0
    branch=$(git branch --show-current 2>/dev/null) || return 0
    [[ -n "$branch" ]] || return 0
    context="${REX_BLOCK}:$repo_root:$branch"
    [[ "${_GW_REX_TAB_CONTEXT:-}" != "$context" ]] || return 0
    block=$(rex block inspect -s "$REX_BLOCK" "$REX_BLOCK" --json 2>/dev/null) || return 0
    window_id=$(print -r -- "$block" | jq -er '.block.window_id // empty' 2>/dev/null) || return 0
    rex block rename -s "$REX_BLOCK" "$REX_BLOCK" "$repo_root" >/dev/null 2>&1 || return 0
    rex window rename -s "$REX_BLOCK" "$window_id" "${branch##*/}" >/dev/null 2>&1 || return 0
    typeset -g _GW_REX_TAB_CONTEXT="$context"
    return 0
}

if [[ -o interactive ]]; then
    autoload -Uz add-zsh-hook
    add-zsh-hook precmd _gw_rex_update_tab_title
fi

# Copy ignored/local files into a fresh worktree. Paths in .gwa-copy-files are
# relative to the current worktree; blank lines and comments are ignored.
_gw_copy_files() {
    local source_root="$1" wt_path="$2" file
    [[ -f "$source_root/.gwa-copy-files" ]] || return 0

    while IFS= read -r file || [[ -n "$file" ]]; do
        [[ -z "$file" || "$file" == \#* ]] && continue
        case "$file" in
            /*|../*|*/../*|*/..) _gw_warning "Skipping unsafe copy path: $file"; continue ;;
        esac
        if [[ -f "$source_root/$file" ]]; then
            mkdir -p "$wt_path/${file:h}" && cp -p "$source_root/$file" "$wt_path/$file" \
                && _gw_info "Copied $file"
        else
            _gw_warning "Copy path is not a file: $file"
        fi
    done < "$source_root/.gwa-copy-files"
    cp -p "$source_root/.gwa-copy-files" "$wt_path/.gwa-copy-files"
}

# --- gwa : add and open a worktree for a new/existing/remote branch --------
git_worktree_add() {
    local branch="$1" base_ref="$2" source_root

    if ! _gw_in_repo; then
        _gw_error "Not in a git repository!"
        return 1
    fi
    if [[ -z "$branch" ]]; then
        _gw_error "Usage: gwa <branch> [base-ref]"
        return 1
    fi
    source_root="$(git rev-parse --show-toplevel 2>/dev/null)"

    local remote_url default_branch wt_path current_branch
    remote_url=$(git remote get-url origin 2>/dev/null || echo "")
    default_branch=$(_gw_get_default_branch "$remote_url")
    current_branch=$(git branch --show-current 2>/dev/null)

    wt_path="$(_gw_path_for_branch "$branch")" || {
        _gw_error "Could not resolve worktree base dir."
        return 1
    }

    # If this branch is already checked out in a worktree, open it.
    local i
    _gw_parse_worktrees
    for (( i = 1; i <= ${#_GW_WT_BRANCH[@]}; i++ )); do
        if [[ "${_GW_WT_BRANCH[$i]}" == "$branch" ]]; then
            _gw_info "Branch '$branch' already checked out -> switching."
            _gw_open_worktree "${_GW_WT_PATH[$i]}"
            return $?
        fi
    done

    # Collision guard: never clobber an existing path.
    if [[ -e "$wt_path" ]]; then
        _gw_error "Target path already exists: $wt_path"
        return 1
    fi

    mkdir -p "${wt_path:h}" 2>/dev/null

    if git show-ref --verify --quiet "refs/heads/$branch"; then
        _gw_info "Attaching existing local branch '$branch' at: $wt_path"
        git worktree add "$wt_path" "$branch" || { _gw_error "git worktree add failed."; return 1; }
    elif [[ -n "$remote_url" ]] && git ls-remote --exit-code --heads origin "$branch" >/dev/null 2>&1; then
        _gw_info "Creating worktree tracking origin/$branch at: $wt_path"
        # Explicit destination refspec so refs/remotes/origin/$branch always
        # exists, even on single-branch / narrowed-refspec clones (a plain
        # `git fetch origin $branch` would only update FETCH_HEAD there).
        # Brace ${branch} so zsh treats the ':refs...' as literal text, not a
        # ':r' history modifier on $branch (which would corrupt the refspec).
        git fetch origin "+refs/heads/${branch}:refs/remotes/origin/${branch}" >/dev/null 2>&1
        # No --track: it errors when origin/$branch isn't covered by the
        # configured refspec. Set upstream best-effort afterwards instead.
        git worktree add -b "$branch" "$wt_path" "origin/$branch" || { _gw_error "git worktree add failed."; return 1; }
        git -C "$wt_path" branch --set-upstream-to="origin/$branch" "$branch" >/dev/null 2>&1
    else
        local start_point lineage_parent=""
        if [[ -n "$base_ref" ]]; then
            start_point="$(_gw_resolve_start_point "$base_ref" "$remote_url")" \
                || { _gw_error "Base ref '$base_ref' not found locally or on origin."; return 1; }
            lineage_parent="${start_point#origin/}"
            if ! git show-ref --verify --quiet "refs/heads/$lineage_parent" \
               && ! git show-ref --verify --quiet "refs/remotes/origin/$lineage_parent"; then
                lineage_parent=""
            fi
        elif [[ -n "$current_branch" && "$current_branch" != "$default_branch" ]]; then
            start_point="$current_branch"
            lineage_parent="$current_branch"
        else
            start_point="$(_gw_resolve_start_point "$default_branch" "$remote_url")" \
                || { _gw_error "Base ref '$default_branch' not found locally or on origin."; return 1; }
            lineage_parent="$default_branch"
        fi

        _gw_info "Creating new branch '$branch' from '$start_point' at: $wt_path"
        git worktree add -b "$branch" "$wt_path" "$start_point" || return 1
        if [[ -n "$lineage_parent" ]]; then
            _gw_set_lineage "$branch" "$lineage_parent" || return 1
        fi
    fi

    if [[ -d "$wt_path" ]]; then
        _gw_copy_files "$source_root" "$wt_path"
        _gw_open_worktree "$wt_path" || return 1
        _gw_success "Worktree ready: $wt_path  (branch: $branch)"
    else
        _gw_error "Worktree dir missing after add: $wt_path"
        return 1
    fi
}

# --- gwl : pretty list of worktrees ----------------------------------------
git_worktree_list() {
    if ! _gw_in_repo; then
        _gw_error "Not in a git repository!"
        return 1
    fi
    _gw_list_tsv | while IFS=$'\t' read -r wtpath branch head flags parent; do
        local marker="  " fcolor="$_GW_NC"
        [[ "$flags" == *current* ]] && marker="${_GW_GREEN}* ${_GW_NC}"
        [[ "$flags" == *main*    ]] && fcolor="$_GW_CYAN"
        [[ "$flags" == *dirty*   ]] && fcolor="$_GW_YELLOW"
        printf "${marker}${_GW_CYAN}%-26s${_GW_NC} %-14s %-22s ${_GW_BLUE}%-10s${_GW_NC} ${fcolor}%s${_GW_NC}\n" \
            "$branch" "-> $parent" "${wtpath:t}" "$head" "$flags"
    done
}

# --- gws : fzf-switch between worktrees -------------------------------------
git_worktree_switch() {
    if ! _gw_in_repo; then
        _gw_error "Not in a git repository!"
        return 1
    fi
    if ! command -v fzf &>/dev/null; then
        _gw_warning "fzf not found. Worktrees:"
        git_worktree_list
        return 1
    fi
    local target
    target="$(_gw_fzf_pick 'open worktree')"
    [[ -z "$target" ]] && return 0
    if [[ -d "$target" ]]; then
        _gw_open_worktree "$target"
    else
        _gw_error "Path no longer exists: $target"
        return 1
    fi
}

# --- gwrm : fzf-remove a worktree (protects main / current / dirty) --------
git_worktree_remove() {
    if ! _gw_in_repo; then
        _gw_error "Not in a git repository!"
        return 1
    fi
    if ! command -v fzf &>/dev/null; then
        _gw_warning "fzf not found. Worktrees:"
        git_worktree_list
        return 1
    fi

    local main_top current_top wtpath
    main_top="$(_gw_main_worktree)"
    current_top="$(git rev-parse --show-toplevel 2>/dev/null)"

    # Picker excludes the main worktree (never removable) by exact flag match.
    wtpath="$(_gw_fzf_pick 'remove worktree (main hidden)' 'main')"
    [[ -z "$wtpath" ]] && return 0

    # Hard guards (belt-and-suspenders vs the picker filter).
    if [[ "$wtpath" == "$main_top" ]]; then
        _gw_error "Refusing to remove the main worktree."
        return 1
    fi
    if [[ -n "$current_top" && "$wtpath" == "$current_top" ]]; then
        _gw_error "Refusing to remove the worktree you are currently in. cd out first."
        return 1
    fi

    # Recover the branch for optional deletion.
    local branch
    branch="$(git -C "$wtpath" symbolic-ref --quiet --short HEAD 2>/dev/null)"

    local force_flag=""
    if _gw_is_dirty "$wtpath"; then
        _gw_warning "Worktree has uncommitted changes: $wtpath"
        echo -n "Force-remove and LOSE those changes? (y/N) "
        local reply
        read -r reply
        [[ "$reply" =~ ^[Yy]$ ]] || { _gw_info "Aborted."; return 1; }
        force_flag="--force"
    fi

    if git worktree remove $force_flag "$wtpath"; then
        _gw_success "Removed worktree: $wtpath"
        if [[ -n "$branch" ]]; then
            echo -n "Also delete branch '$branch'? (y/N) "
            local del
            read -r del
            if [[ "$del" =~ ^[Yy]$ ]]; then
                git branch -D "$branch" && _gw_success "Deleted branch: $branch"
            fi
        fi
        git worktree prune
    else
        _gw_error "git worktree remove failed: $wtpath"
        return 1
    fi
}

# --- gwclean : remove MERGED worktrees, delete branches, prune -------------
git_worktree_cleanup() {
    if ! _gw_in_repo; then
        _gw_error "Not in a git repository!"
        return 1
    fi

    local remote_url default_branch current_top main_top
    remote_url=$(git remote get-url origin 2>/dev/null || echo "")
    default_branch=$(_gw_get_default_branch "$remote_url")
    current_top="$(git rev-parse --show-toplevel 2>/dev/null)"
    main_top="$(_gw_main_worktree)"

    _gw_info "Default branch: $default_branch"
    _gw_info "Fetching remote information..."
    git fetch --prune >/dev/null 2>&1 || _gw_warning "Failed to fetch remote information"

    # Snapshot into arrays first; we mutate worktrees while iterating.
    _gw_parse_worktrees
    local n=${#_GW_WT_PATH[@]}
    if (( n <= 1 )); then
        _gw_info "No linked worktrees to clean."
        git worktree prune
        return 0
    fi

    local removed=0 i wtpath branch flags
    # Index 1 is always the main worktree (protected); start at 2.
    for (( i = 2; i <= n; i++ )); do
        wtpath="${_GW_WT_PATH[$i]}"
        branch="${_GW_WT_BRANCH[$i]}"
        flags="${_GW_WT_FLAGS[$i]}"

        if [[ "$flags" == *detached* || "$flags" == *bare* || "$flags" == *locked* ]]; then
            _gw_info "Skipping ($flags) worktree: $wtpath"
            continue
        fi
        if [[ "$wtpath" == "$main_top" ]]; then
            continue
        fi
        if [[ -n "$current_top" && "$wtpath" == "$current_top" ]]; then
            _gw_info "Skipping current worktree: $wtpath"
            continue
        fi
        if [[ -z "$branch" ]]; then
            _gw_info "Skipping worktree with no branch: $wtpath"
            continue
        fi
        if [[ "$branch" == "$default_branch" ]]; then
            _gw_info "Skipping default-branch worktree: $wtpath"
            continue
        fi
        if _gw_is_dirty "$wtpath"; then
            _gw_warning "Skipping dirty worktree (uncommitted changes): $wtpath ($branch)"
            continue
        fi

        _gw_info "Checking worktree: $wtpath ($branch)"
        if _gw_is_branch_merged "$branch" "$default_branch" "$remote_url"; then
            _gw_success "  Branch '$branch' is merged - removing worktree"
            if git worktree remove "$wtpath"; then
                # Worktree gone first -> branch is no longer checked out -> safe to delete.
                if git branch -D "$branch" >/dev/null 2>&1; then
                    _gw_success "  Deleted branch '$branch'"
                    _gw_drop_lineage "$branch" "$default_branch"
                else
                    _gw_warning "  Worktree removed; branch '$branch' not deleted."
                fi
                ((removed++))
            else
                _gw_warning "  git worktree remove refused: $wtpath (left intact)"
            fi
        else
            _gw_info "  Branch '$branch' is not merged - keeping"
        fi
    done

    _gw_info "Pruning stale worktree metadata..."
    git worktree prune
    _gw_success "Worktree cleanup completed. Removed $removed worktree(s)."
}

# --- gwsync : sync a worktree's branch with its parent chain ----------------
#
# Why this exists instead of just calling the backend's own sync:
#   * `gh stack sync` / `gh stack rebase` cascade with `git checkout`, so they
#     ABORT the entire stack the moment one branch is checked out in another
#     worktree ("fatal: 'x' is already used by worktree at ..."), which is the
#     normal state here. gwsync does the cascade itself, one branch inside its
#     own worktree; `--link` then publishes the chain with `gh stack link`,
#     the one gh-stack command that needs neither local state nor a checkout.
#   * `git town sync` in a linked worktree silently does NOTHING -- exit 0, no
#     warning -- when its parent is stale and checked out elsewhere. gwsync
#     fast-forwards the ancestors first, then town's sync behaves correctly.
#
# Order is always trunk -> bottom -> top, so each branch integrates a parent
# that is already up to date.
git_worktree_sync() {
    local all=0 dry=0 do_push=1 link=0 strategy="" reviewed_file=""
    while (( $# )); do
        case "$1" in
            -a|--all)     all=1 ;;
            -n|--dry-run) dry=1 ;;
            --no-push)    do_push=0 ;;
            -l|--link)    link=1 ;;
            --link-reviewed)
                if (( $# < 2 )) || [[ ! -f "$2" || ! -r "$2" ]]; then
                    _gw_error "--link-reviewed requires a readable snapshot file."
                    return 1
                fi
                reviewed_file="$2"
                shift ;;
            --rebase)     strategy=rebase ;;
            --merge)      strategy=merge ;;
            -h|--help)
                cat >&2 <<'EOF'
gwsync [options] - sync worktree branches with their parent, up to main/master

  -a, --all       sync every worktree, not just the current branch's chain
  -n, --dry-run   show what would happen, change nothing
      --no-push   do not push anything
  -l, --link      publish the chain as a GitHub stack (gh stack link);
                  pushes and CREATES PRs for branches that have none
      --link-reviewed <file>
                  sync locally, then link only if the verified snapshot matches
                  (one branch<TAB>commit row per branch, default through top)
      --rebase    integrate the parent by rebasing (default: ghstack/plain)
      --merge     integrate the parent by merging  (default: town)
EOF
                return 0 ;;
            *) _gw_error "Unknown option: $1 (try gwsync --help)"; return 1 ;;
        esac
        shift
    done

    if ! _gw_in_repo; then
        _gw_error "Not in a git repository!"
        return 1
    fi

    local remote_url default_branch backend
    remote_url=$(git remote get-url origin 2>/dev/null || echo "")
    default_branch=$(_gw_get_default_branch "$remote_url")
    backend="$(_gw_stack_backend)" || return 1
    if [[ -n "$reviewed_file" ]]; then
        if (( all || dry || ! do_push )) || [[ -z "$remote_url" ]] || ! _gw_has_ghstack; then
            _gw_error "--link-reviewed requires origin and the gh-stack extension; do not combine it with --all, --dry-run, or --no-push."
            return 1
        fi
        do_push=0
    fi
    [[ -z "$strategy" ]] && { [[ "$backend" == town ]] && strategy=merge || strategy=rebase; }

    _gw_info "Backend: $backend   Default branch: $default_branch   Strategy: $strategy"

    local -a town_config
    if [[ "$backend" == town ]] && ! git config --get git-town.main-branch >/dev/null 2>&1 \
       && [[ ! -f "$(git rev-parse --show-toplevel)/.git-town.toml" ]]; then
        town_config=(-c "git-town.main-branch=$default_branch")
    fi

    if (( dry )); then
        _gw_info "(dry run - nothing will be changed)"
    elif [[ -n "$remote_url" ]]; then
        _gw_info "Fetching..."
        git fetch --quiet --prune origin || return 1
    fi

    # Which branches are we responsible for?
    local -a targets
    if (( all )); then
        _gw_parse_worktrees
        local i
        for (( i = 1; i <= ${#_GW_WT_BRANCH[@]}; i++ )); do
            [[ -n "${_GW_WT_BRANCH[$i]}" ]] || continue
            [[ "${_GW_WT_BRANCH[$i]}" == "$default_branch" ]] && continue
            targets+=("${_GW_WT_BRANCH[$i]}")
        done
    else
        local cur
        cur="$(git branch --show-current 2>/dev/null)"
        if [[ -z "$cur" ]]; then
            _gw_error "Detached HEAD - nothing to sync."
            return 1
        fi
        if [[ "$cur" == "$default_branch" ]]; then
            if [[ -n "$reviewed_file" ]]; then
                _gw_error "Run --link-reviewed from the top branch of the stack."
                return 1
            fi
            _gw_success "On $default_branch - already up to date with origin."
            return 0
        fi
        targets=("$cur")
    fi

    if (( ${#targets} == 0 )); then
        _gw_info "No feature branches to sync."
        return 0
    fi

    # Flatten every target's chain into one bottom-up queue. Chains are emitted
    # trunk-first, so first-seen wins => a parent always precedes its children.
    local -a queue chain
    local -A parents
    local t b resolved parent i
    for t in "${targets[@]}"; do
        resolved=$(_gw_branch_chain "$t" "$default_branch" "$remote_url") || return 1
        chain=( "${(f)resolved}" )
        for (( i = 2; i <= $#chain; i++ )); do
            b="${chain[$i]}"
            parent="${chain[$(( i - 1 ))]}"
            if [[ -n "${parents[$b]-}" ]]; then
                if [[ "${parents[$b]}" != "$parent" ]]; then
                    _gw_error "Parent of '$b' changed while planning; retry after confirming its lineage."
                    return 1
                fi
                continue
            fi
            parents[$b]="$parent"
            queue+=("$b")
        done
    done
    (( dry )) || _gw_ff_branch "$default_branch"

    # Keep old parent tips across conflicts: later children still contain the
    # pre-rebase history, even when sync resumes in a new shell.
    local base_ref old_parent old_tip rebase_dir wt
    if [[ "$strategy" == rebase && "$backend" != town ]] && (( ! dry )); then
        # Rebasing detaches HEAD, so branch-to-worktree lookup cannot find its owner.
        _gw_parse_worktrees
        for wt in "${_GW_WT_PATH[@]}"; do
            for rebase_dir in rebase-merge rebase-apply; do
                if [[ -d "$(git -C "$wt" rev-parse --path-format=absolute --git-path "$rebase_dir")" ]]; then
                    _gw_error "Rebase in progress in $wt; continue or abort it before re-running gwsync."
                    return 1
                fi
            done
        done
        for b in "${queue[@]}"; do
            old_parent="${parents[$b]}"
            [[ -z "$old_parent" || "$old_parent" == "$default_branch" ]] && continue
            base_ref="refs/gwsync/bases/$b"
            if ! git rev-parse --verify --quiet "$base_ref" >/dev/null; then
                old_tip="$(git rev-parse --verify "$old_parent^{commit}" 2>/dev/null)" \
                    || old_tip="$(git rev-parse --verify "origin/$old_parent^{commit}" 2>/dev/null)" \
                    || continue
                if ! git update-ref "$base_ref" "$old_tip"; then
                    _gw_error "Could not save old parent '$old_parent' for '$b'; stopping before rebase."
                    return 1
                fi
            fi
        done
    fi

    local -a active_queue
    local failed=0 synced=0 skipped=0 target rebase_from ancestor
    for b in "${queue[@]}"; do
        rebase_from=""
        wt="$(_gw_worktree_of_branch "$b")" || wt=""
        parent="${parents[$b]}"
        chain=("$b")
        ancestor="$parent"
        while [[ "$ancestor" != "$default_branch" ]]; do
            chain=("$ancestor" "${chain[@]}")
            ancestor="${parents[$ancestor]}"
        done
        chain=("$default_branch" "${chain[@]}")

        echo >&2
        _gw_info "${_GW_CYAN}${b}${_GW_NC} <- ${_GW_CYAN}${parent}${_GW_NC}"

        # Merged branches need no integration, even when cleanup removed their worktrees.
        if _gw_is_merged_into "$b" "$default_branch" "$remote_url" \
           || { [[ "$parent" != "$default_branch" ]] && _gw_is_merged_into "$b" "$parent" "$remote_url"; }; then
            _gw_info "  '$b' is already merged up the chain - skipping integration"
            continue
        fi
        active_queue+=("$b")
        if (( ! dry )) && ! git config --get "git-town-branch.$b.parent" >/dev/null; then
            _gw_set_lineage "$b" "$parent" || return 1
        fi

        if [[ -z "$wt" ]]; then
            _gw_info "  no worktree for '$b'; fast-forwarding from origin only"
            (( dry )) || _gw_ff_branch "$b"
            # A branch nobody has checked out cannot be rebased/merged, so the
            # parent stays un-integrated unless it already is. Count that as a
            # skip -- silently "completing" here is what ships a conflicting PR.
            if ! git merge-base --is-ancestor "$parent" "$b" 2>/dev/null; then
                _gw_warning "  '$b' does not contain '$parent' and has no worktree - NOT synced"
                (( skipped++ ))
            fi
            continue
        fi
        if _gw_is_dirty "$wt" tracked; then
            _gw_warning "  uncommitted changes in $wt - skipping '$b'"
            (( skipped++ ))
            continue
        fi

        # Parent's work already landed somewhere up the chain? Two ways that
        # happens: its PR merged straight into the trunk (GitHub flow), or --
        # git-town flow -- it was merged into its own parent, which then holds
        # its commits. Find the LOWEST chain ancestor containing it and re-parent
        # there (main -> A -> B -> C, B merged into A => C re-parents to A, not
        # main). Rebase from below the old parent so its commits are not replayed.
        # Runs AFTER the guards above: a branch that gets skipped (no worktree,
        # dirty) must keep its old lineage, or a later sync would plain-rebase
        # onto the trunk and replay the merged parent's commits as duplicates.
        if [[ "$parent" != "$default_branch" ]]; then
            local pi=${chain[(Ie)$parent]} up=0 merged_into="" state="" boundary="" tmp=""
            for (( up = pi - 1; up >= 1; up-- )); do
                if [[ "${chain[$up]}" == "$default_branch" ]]; then
                    # Trunk: gh PR check first (catches squash-merges that
                    # ancestry cannot see), then ancestry.
                    if _gw_is_merged_into "$parent" "$default_branch" "$remote_url"; then
                        merged_into="$default_branch"; break
                    fi
                elif ! _gw_is_merged_into "${chain[$up]}" "$default_branch" "$remote_url" \
                     && _gw_is_merged_into "$parent" "${chain[$up]}" "$remote_url"; then
                    merged_into="${chain[$up]}"; break
                fi
            done
            # Recover deleted parent boundaries before changing lineage; without
            # a verified boundary, rebasing could replay already merged commits.
            if [[ -n "$merged_into" ]] \
               && ! git rev-parse --verify --quiet "$parent" >/dev/null 2>&1; then
                if git rev-parse --verify --quiet "origin/$parent" >/dev/null 2>&1; then
                    rebase_from="origin/$parent"
                else
                    # Deleted parent refs can still have a saved rebase boundary.
                    rebase_from="refs/gwsync/bases/$b"
                    if ! git rev-parse --verify --quiet "$rebase_from^{commit}" >/dev/null; then
                        state="$(_gw_ghstack_state "$b")" || state=""
                        if [[ -n "$state" ]]; then
                            boundary=$(jq -r --arg b "$b" '.stacks[].branches[] | select(.branch == $b) | .base // empty' "$state" 2>/dev/null)
                        fi
                        if [[ -z "$boundary" ]] \
                           || ! git merge-base --is-ancestor "$boundary" "$b" 2>/dev/null; then
                            # A previous rebase may have replaced the saved stack base.
                            local tip="" action=""
                            boundary=""
                            while IFS=$'\t' read -r tip action; do
                                [[ "$action" == "rebase (start): checkout $parent" \
                                   || "$action" == "rebase (start): checkout origin/$parent" ]] || continue
                                git merge-base --is-ancestor "$tip" "$b" 2>/dev/null || continue
                                boundary="$tip"
                                break
                            done < <(git -C "$wt" reflog show HEAD --format='%H%x09%gs' 2>/dev/null)
                        fi
                        if [[ -n "$boundary" ]] \
                           && git merge-base --is-ancestor "$boundary" "$b" 2>/dev/null; then
                            rebase_from="$boundary"
                        else
                            _gw_warning "  merged parent '$parent' has no recoverable boundary - NOT synced"
                            (( skipped++ ))
                            continue
                        fi
                    fi
                fi
            fi
            if [[ -n "$merged_into" ]]; then
                _gw_info "  parent '$parent' is already merged -> re-parenting '$b' onto '$merged_into'"
                [[ -z "$rebase_from" ]] && rebase_from="$parent"
                parent="$merged_into"
                if (( ! dry )); then
                    if [[ "$strategy" == rebase && "$backend" != town ]]; then
                        git update-ref "refs/gwsync/bases/$b" "$(git rev-parse "$rebase_from^{commit}")" || return 1
                    fi
                    git config "git-town-branch.$b.parent" "$parent" || return 1
                    parents[$b]="$parent"
                    # Remove the collapsed ancestors, not the new parent.
                    state="$(_gw_ghstack_state "$b")" || state=""
                    if [[ -n "$state" ]]; then
                        tmp=$(mktemp)
                        if jq --argjson gone "$(printf '%s\n' "${chain[@]:$up:$(( pi - up ))}" | jq -Rsc 'split("\n")[:-1]')" \
                            '.stacks |= map((.branches |= map(select(.branch as $b | $gone | index($b) | not))) | select((.branches | length) > 0))' \
                            "$state" > "$tmp" 2>/dev/null && mv "$tmp" "$state"; then
                            _gw_info "  gh-stack state: dropped merged '$rebase_from'"
                        else
                            rm -f "$tmp"
                        fi
                    fi
                fi
            fi
        fi

        if (( dry )); then
            _gw_info "  would $strategy '$parent' into '$b' (in $wt)"
            continue
        fi

        # Pick up the branch's own remote commits before integrating the parent.
        _gw_ff_branch "$b"

        if [[ "$backend" == town ]]; then
            # Ancestors are fresh now, so town's sync actually does its job here
            # (its own strategy, proposal/lineage updates, push).
            local -a town_args=(sync --non-interactive)
            (( do_push )) || town_args+=(--no-push)
            if git -C "$wt" "${town_config[@]}" town "${town_args[@]}"; then
                _gw_success "  synced $b"
                (( synced++ ))
            else
                _gw_error "  git town sync failed in $wt"
                _gw_error "  Resolve it there, then 'git -C $wt town continue' and re-run gwsync."
                failed=1
                break
            fi
            continue
        fi

        # A rebased local parent can diverge from origin without being stale.
        target="$parent"
        if git rev-parse --verify --quiet "refs/remotes/origin/$parent" >/dev/null \
           && git merge-base --is-ancestor "$parent" "origin/$parent" 2>/dev/null \
           && ! git merge-base --is-ancestor "origin/$parent" "$parent" 2>/dev/null; then
            _gw_warning "  local '$parent' is behind origin/$parent - integrating origin/$parent instead"
            target="origin/$parent"
        fi

        # ghstack / plain: cascade by hand, inside the branch's own worktree.
        local ok=0
        if [[ "$strategy" == merge ]]; then
            git -C "$wt" merge --no-edit "$target" && ok=1
        elif [[ -n "$rebase_from" ]]; then
            git -C "$wt" rebase --onto "$target" "$rebase_from" && ok=1
        else
            base_ref="refs/gwsync/bases/$b"
            if git rev-parse --verify --quiet "$base_ref" >/dev/null; then
                # A manually continued rebase may have already integrated target.
                if git merge-base --is-ancestor "$target" "$b"; then
                    ok=1
                else
                    git -C "$wt" rebase --onto "$target" "$base_ref" && ok=1
                fi
            else
                git -C "$wt" rebase "$target" && ok=1
            fi
        fi
        if (( ! ok )); then
            _gw_error "  $strategy of '$target' into '$b' hit a conflict."
            _gw_error "  Resolve it in: $wt   (then 'git -C $wt $strategy --continue' and re-run gwsync)"
            failed=1
            break
        fi
        if [[ "$strategy" == rebase ]]; then
            git update-ref -d "refs/gwsync/bases/$b" || return 1
        fi
        _gw_success "  $b is up to date with $target"
        (( synced++ ))

        # town's own sync already pushed; everyone else pushes per worktree
        # (`gh stack push` needs the local stack state, which is per-worktree
        # and therefore useless here -- see _gw_ghstack_state).
        if (( do_push )) && [[ "$backend" != town ]]; then
            if git -C "$wt" push --force-with-lease >/dev/null 2>&1; then
                _gw_info "  pushed $b"
            else
                _gw_warning "  push failed for $b (no upstream yet? 'git -C $wt push -u origin $b')"
            fi
        fi
    done

    # Publish the chain as a GitHub stack. `gh stack link` is the one gh-stack
    # command that needs no local stack state and checks nothing out, so it is
    # the only one that survives a worktree-per-branch layout -- gh-stack's own
    # docs point to it for branches managed by another tool. It PUSHES and
    # CREATES PRs, so it stays opt-in behind --link.
    if [[ -n "$reviewed_file" ]] && (( ! failed && ! skipped )); then
        local -a publish_chain snapshot
        local tip remote_base
        publish_chain=("$default_branch" "${active_queue[@]}")
        if (( ${#active_queue} < 2 )) \
           || [[ "$(_gw_branch_chain "$cur" "$default_branch" "$remote_url")" != "${(F)publish_chain}" ]]; then
            _gw_error "Stack lineage changed or has fewer than two layers; nothing pushed. Review and test again."
            return 1
        fi
        remote_base=$(git ls-remote --exit-code origin "refs/heads/$default_branch") || return 1
        for b in "${publish_chain[@]}"; do
            tip=$(git rev-parse --verify "refs/heads/$b") || return 1
            snapshot+=("$b"$'\t'"$tip")
        done
        if ! diff -u -- "$reviewed_file" <(printf '%s\n' "${snapshot[@]}") >&2 \
           || [[ "${snapshot[1]}" != "$default_branch"$'\t'"${remote_base%%$'\t'*}" ]]; then
            _gw_error "Reviewed heads or base changed; nothing pushed. Review and test again."
            return 1
        fi
        gh stack link --remote origin --base "$default_branch" "${active_queue[@]}" || return 1
    elif (( link && ! failed && ! skipped && ! dry )); then
        echo >&2
        if [[ "$backend" != ghstack ]]; then
            _gw_warning "--link needs the ghstack backend (GitHub remote + gh stack); skipping."
        elif (( ${#active_queue} < 2 )); then
            _gw_warning "--link needs at least two branches in the chain; skipping."
        else
            _gw_info "gh stack link ${active_queue[*]}"
            gh stack link --base "$default_branch" "${active_queue[@]}" \
                || _gw_warning "gh stack link failed (is the repo stacked-PR enabled?)."
        fi
    fi

    echo >&2
    if (( failed )); then
        _gw_error "gwsync stopped early. $synced branch(es) synced, $skipped skipped."
        return 1
    fi
    if (( skipped )); then
        _gw_warning "gwsync finished but $skipped branch(es) were NOT synced (see warnings above). $synced synced."
        return 1
    fi
    _gw_success "gwsync completed. $synced branch(es) synced."
}

# --- worktree aliases (gw* namespace) --------------------------------------
alias gwa='git_worktree_add'          # gwa <branch> [base-ref] : add + open
alias gwl='git_worktree_list'         # pretty list (branch -> parent)
alias gws='git_worktree_switch'       # fzf worktree switch
alias gwrm='git_worktree_remove'      # fzf remove (safe)
alias gwclean='git_worktree_cleanup'  # remove merged worktrees + prune
alias gwsync='git_worktree_sync'      # sync chain with parent/main (-a = all)
alias gwparent='git_worktree_parent'  # resolve immediate parent of a branch


alias gst='git status'
alias s='git status'
alias gaa='git add -A'
alias gc='git commit'
alias gcm='git switch main'
alias gd='git diff'
alias gdc='git diff --cached'
# [c]heck [o]ut
alias co='git switch'
alias coc='git switch -c'
# Fuzzy checkout - interactive branch selection
git_fuzzy_checkout() {
  git branch --no-color --sort=-committerdate --format='%(refname:short)' | fzf --header 'git switch' | xargs git switch
}
alias fo='git_fuzzy_checkout'

# Pull request checkout - checkout your own PR
git_pr_checkout() {
  gh pr list --author "@me" | fzf --header 'checkout PR' | awk '{print $(NF-5)}' | xargs git switch
}
alias po='git_pr_checkout'

# Open current PR in browser
git_pr_open() {
  if type gh &> /dev/null; then
    gh pr view -w
  else
    echo "gh is not installed"
  fi
}
alias pr='git_pr_open'

alias up='git push'
alias upf='git push --force'
alias pu='git pull'
alias pur='git pull --rebase'
alias fe='git fetch'
alias re='git rebase'
alias lr='git l -30'
alias cdr='cd $(git rev-parse --show-toplevel)' # cd to git Root
alias hs='git rev-parse --short HEAD'
alias hm='git log --format=%B -n 1 HEAD'
