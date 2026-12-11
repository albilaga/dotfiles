UNAME := $(shell uname)
# Always point at the main checkout, not the worktree make ran in -
# worktrees are throwaway, symlinks here must survive their removal.
GIT_COMMON_DIR := $(shell git rev-parse --path-format=absolute --git-common-dir 2>/dev/null || pwd)/.git
DOTFILE_PATH := $(patsubst %/.git,%,$(patsubst %/,%,$(dir $(GIT_COMMON_DIR))))

$(HOME)/.%: %
	ln -sf $(DOTFILE_PATH)/$^ $@

git: $(HOME)/.gitconfig $(HOME)/.githelpers $(HOME)/.gitignore
zsh: $(HOME)/.zshrc
	mkdir -p $(HOME)/.zsh.d
	for file in $(DOTFILE_PATH)/zsh.d/*; do \
		ln -sf $$file $(HOME)/.zsh.d/$$(basename $$file); \
	done
config:
	mkdir -p $(HOME)/.config
	for dir in $(DOTFILE_PATH)/config/*; do \
		if [ -d "$$dir" ]; then \
			app=$$(basename $$dir); \
			mkdir -p $(HOME)/.config/$$app; \
			cd $$dir && find . -type f | while read file; do \
				mkdir -p $(HOME)/.config/$$app/$$(dirname $$file); \
				ln -sf $$dir/$$file $(HOME)/.config/$$app/$$file; \
			done; \
		fi; \
	done

zed:
	mkdir -p $(HOME)/.config/zed
	ln -sf $(DOTFILE_PATH)/zed_config.json $(HOME)/.config/zed/settings.json

rex:
	@if command -v rex >/dev/null 2>&1; then \
		rex skill setup --agent pi --session-naming; \
	else \
		echo "rex not on PATH: skipping Rex skill setup"; \
	fi

pi-packages:
	npm install -g --ignore-scripts @earendil-works/pi-coding-agent
	packages=$$(jq -r '.packages[]' "$(DOTFILE_PATH)/pi/settings.json") || exit $$?; \
	installed=$$(pi list) || exit $$?; \
	for package in $$packages; do \
		printf '%s\n' "$$installed" | grep -Fq "  $$package" || pi install "$$package" || exit $$?; \
	done
	gh extension list | grep -q '^gh stack[[:space:]]' || gh extension install github/gh-stack

migrate-agent-skills:
	mkdir -p "$(HOME)/.agents/skills"
	@set -e; for dir in "$(DOTFILE_PATH)"/skills/*; do \
		name=$$(basename "$$dir"); \
		shared="$(HOME)/.agents/skills/$$name"; \
		legacy="$(HOME)/.pi/agent/skills/$$name"; \
		if [ "$$(readlink "$$shared")" != "$$dir" ]; then \
			if [ -e "$$shared" ] || [ -L "$$shared" ]; then \
				echo "Skill already exists: $$shared. Reconcile it with $$dir and rerun." >&2; \
				exit 1; \
			fi; \
			ln -s "$$dir" "$$shared"; \
		fi; \
		if [ "$$(readlink "$$legacy")" = "$(DOTFILE_PATH)/pi/skills/$$name" ]; then \
			rm "$$legacy"; \
		fi; \
	done
	@set -e; for skill in "$(HOME)"/.pi/agent/skills/*; do \
		[ -f "$$skill/SKILL.md" ] || continue; \
		shared="$(HOME)/.agents/skills/$$(basename "$$skill")"; \
		if [ -e "$$shared" ] || [ -L "$$shared" ]; then \
			echo "Skill exists in both locations: $$skill and $$shared. Reconcile them and rerun." >&2; \
			exit 1; \
		fi; \
		if [ -L "$$skill" ]; then \
			target=$$(readlink "$$skill"); \
			case "$$target" in /*) ;; *) target=$$(dirname "$$skill")/$$target ;; esac; \
			ln -s "$$target" "$$shared"; \
			rm "$$skill"; \
		else \
			mv "$$skill" "$$shared"; \
		fi; \
	done

agent-skills: migrate-agent-skills
	test -f "$(HOME)/.agents/skills/gh-stack/SKILL.md" || gh skill install github/gh-stack gh-stack --agent universal --scope user
	gh skills install mattpocock/skills --all --force --agent universal --scope user
	@paths=$$(gh skill list --agent universal --scope user --json path,sourceURL \
		--jq '.[] | select(.sourceURL == "https://github.com/addyosmani/agent-skills") | .path') && \
	printf '%s\n' "$$paths" | while IFS= read -r path; do \
		[ -z "$$path" ] || rm -rf -- "$$path" || exit 1; \
	done

test-pi:
	node pi/tests/block-openrouter-openai.mjs
	zsh zsh.d/git-functions.test.zsh
	sh tests/agent-skills.test.sh

pi:
	@for tool in git node npm gh jq zsh; do \
		command -v "$$tool" >/dev/null || { echo "make pi: missing required tool: $$tool" >&2; exit 1; }; \
	done
	@gh skills --help >/dev/null
	@jq -e '.packages | type == "array" and all(.[]; type == "string")' "$(DOTFILE_PATH)/pi/settings.json" >/dev/null
	$(MAKE) -C "$(DOTFILE_PATH)" test-pi
	$(MAKE) pi-packages
	$(MAKE) agent-skills
	$(MAKE) rex
	mkdir -p "$(HOME)/.pi/agent/prompts" "$(HOME)/.pi/agent/extensions"
	rm -f "$(HOME)/.pi/agent/extensions/herdr-agent-state.ts"
	cp "$(DOTFILE_PATH)/pi/settings.json" "$(HOME)/.pi/agent/settings.json.tmp"
	mv "$(HOME)/.pi/agent/settings.json.tmp" "$(HOME)/.pi/agent/settings.json"
	ln -sf "$(DOTFILE_PATH)/pi/keybindings.json" "$(HOME)/.pi/agent/keybindings.json"
	ln -sf "$(DOTFILE_PATH)"/pi/extensions/*.ts "$(HOME)/.pi/agent/extensions/"
	rm -f "$(HOME)/.pi/workflows/model-tiers.json"
	ln -sf "$(DOTFILE_PATH)/pi/AGENTS.md" "$(HOME)/.pi/agent/AGENTS.md"
	ln -sf "$(DOTFILE_PATH)"/pi/prompts/*.md "$(HOME)/.pi/agent/prompts/"

all: git zsh config zed pi
.PHONY: all git zsh config zed rex pi pi-packages agent-skills migrate-agent-skills test-pi
