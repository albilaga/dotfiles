#!/bin/sh
set -eu

home=$(mktemp -d)
trap 'rm -rf "$home"' EXIT
mkdir -p "$home/bin"
cat > "$home/bin/gh" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$HOME/gh-calls"
EOF
chmod +x "$home/bin/gh"

PATH="$home/bin:$PATH" make agent-skills HOME="$home" DOTFILE_PATH="$PWD"
awk 'NF && $1 !~ /^#/ {print "skills install " $1 " " $2 " --force --agent universal --scope user"}' \
	agent-skills.txt > "$home/expected"
diff -u "$home/expected" "$home/gh-calls"
test -L "$home/.agents/skills/git-worktree-stack"
