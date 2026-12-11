#!/bin/sh
set -eu

home=$(mktemp -d)
trap 'rm -rf "$home"' EXIT
root=$(pwd -P)
migrate() {
	make migrate-agent-skills HOME="$home" DOTFILE_PATH="$root"
}
legacy="$home/.pi/agent/skills"
shared="$home/.agents/skills"
mkdir -p "$legacy/example" "$shared/rex" "$home/external"
printf 'local edits\n' > "$legacy/example/SKILL.md"
printf 'external\n' > "$home/external/SKILL.md"
ln -s ../../../external "$legacy/external"
ln -s "$root/pi/skills/git-worktree-stack" "$legacy/git-worktree-stack"

migrate
migrate
test "$(readlink "$shared/git-worktree-stack")" = "$root/skills/git-worktree-stack"
test -f "$shared/git-worktree-stack/SKILL.md"
test ! -L "$legacy/git-worktree-stack"
test ! -e "$legacy/example"
test ! -L "$legacy/external"
grep -qx 'local edits' "$shared/example/SKILL.md"
grep -qx 'external' "$shared/external/SKILL.md"
test -d "$shared/rex"

mkdir "$legacy/example"
printf 'conflicting edits\n' > "$legacy/example/SKILL.md"
if migrate > "$home/error" 2>&1; then
	echo 'Expected migration to reject a conflicting skill' >&2
	exit 1
fi
grep -q 'Skill exists in both locations' "$home/error"
grep -qx 'conflicting edits' "$legacy/example/SKILL.md"
grep -qx 'local edits' "$shared/example/SKILL.md"
