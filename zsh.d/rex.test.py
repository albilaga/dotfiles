"""Run with: python3 zsh.d/rex.test.py"""

import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parent.parent
ZSHRC = (ROOT / "zshrc").read_text()
UPDATE = "function update {" + ZSHRC.split("function update {", 1)[1].split(
    "\nalias cleanup", 1
)[0]


class RexTests(unittest.TestCase):
    def test_worktree_tabs(self):
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "calls.jsonl"
            rex = Path(directory) / "rex"
            rex.write_text(
                "#!/usr/bin/env python3\n"
                "import json, os, sys\n"
                "args = sys.argv[1:]\n"
                "with open(os.environ['REX_TEST_LOG'], 'a') as log:\n"
                "    log.write(json.dumps(args) + '\\n')\n"
                "if args[:2] == ['window', 'ls']:\n"
                "    windows = json.loads(os.environ['REX_TEST_WINDOWS'])\n"
                "    print(json.dumps(dict(windows, session_id='session:project')))\n"
                "if args[:2] == ['window', 'new']:\n"
                "    print(json.dumps({'window_id': 'window:new', 'block_ids': ['block:new']}))\n"
                "if args[:2] == ['client', 'ls']:\n"
                "    clients = [{'client_id': 'client:mac', 'info': {'kind': 'app'}}]\n"
                "    print(json.dumps({'clients': clients * (2 if os.environ['REX_TEST_FAIL'] == 'ambiguous' else 1)}))\n"
                "operation = args[1] if args[0] == 'window' else args[0]\n"
                "sys.exit(1 if os.environ.get('REX_TEST_FAIL') == operation else 0)\n"
            )
            rex.chmod(0o755)
            worktree = str(Path(directory) / "repo with 'quotes'/feature")
            Path(worktree).mkdir(parents=True)
            listing = ["window", "ls", "-s", "block:self", "--json"]
            create = [
                "window", "new", "-s", "block:self", "feature", "-c", worktree, "--focus", "--json"
            ]
            rename = ["block", "rename", "-s", "block:self", "block:new", worktree]
            focus = ["focus", "-s", "block:self", "window:existing"]
            clients = ["client", "ls", "-s", "block:self", "--json"]
            select = ["-C", "client:mac", "do", "session.select", "session_id=session:project"]
            for block, windows, fail, expected in (
                ("", {"windows": []}, "0", []),
                ("block:self", {"windows": []}, "0",
                 [listing, create, rename, clients, [*select, "window_id=window:new"]]),
                ("block:self", {"windows": []}, "ambiguous", [listing, create, rename, clients]),
                ("block:self", {"windows": []}, "-C",
                 [listing, create, rename, clients, [*select, "window_id=window:new"]]),
                (
                    "block:self",
                    {"windows": [{"label": "feature", "window_id": "window:existing",
                                  "layers": [{"blocks": [{"label": worktree}]}]}]},
                    "0",
                    [listing, focus, clients, [*select, "window_id=window:existing"]],
                ),
                (
                    "block:self",
                    {"windows": [
                        {"label": "/other/feature", "window_id": "window:other"},
                        {"label": worktree, "window_id": "window:existing"},
                    ]},
                    "0",
                    [listing, focus, clients, [*select, "window_id=window:existing"]],
                ),
                ("block:self", {"windows": []}, "ls", [listing]),
                ("block:self", {"windows": []}, "new", [listing, create]),
                (
                    "block:self",
                    {"windows": [{"label": worktree, "window_id": "window:existing"}]},
                    "focus",
                    [listing, focus],
                ),
                ("block:self", {}, "0", [listing]),
            ):
                with self.subTest(block=block, windows=windows, fail=fail):
                    log.unlink(missing_ok=True)
                    subprocess.run(
                        ["zsh", "-f", "-e", "-c",
                         'source "$1"; _gw_open_worktree "$2"',
                         "zsh", str(ROOT / "zsh.d/git-functions.zsh"), worktree],
                        env={
                            **os.environ,
                            "PATH": f"{directory}:{os.environ['PATH']}",
                            "REX_SESSION": "",
                            "REX_BLOCK": block,
                            "REX_TEST_LOG": str(log),
                            "REX_TEST_WINDOWS": json.dumps(windows),
                            "REX_TEST_FAIL": fail,
                        },
                        check=True,
                    )
                    calls = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
                    self.assertEqual(calls, expected)

    def test_gwa_and_gws_preserve_source_directory_only_inside_rex(self):
        for block in ("", "block:self"):
            with self.subTest(block=block), tempfile.TemporaryDirectory() as directory:
                repo = Path(directory).resolve() / "repo"
                subprocess.run(["git", "init", "--initial-branch=main", str(repo)], check=True, capture_output=True)
                subprocess.run(
                    ["git", "-C", str(repo), "-c", "user.name=Test", "-c",
                     "user.email=test@example.invalid", "-c", "commit.gpgsign=false",
                     "commit", "--allow-empty", "-m", "initial"],
                    check=True, capture_output=True,
                )
                subprocess.run(
                    ["zsh", "-f", "-e", "-c", '''
                    source "$1"
                    cd "$2"
                    source_dir="$PWD"
                    worktree_target="${source_dir}.worktrees/feature"
                    rex() {
                        if [[ "$1 $2" == 'window ls' ]]; then
                            print -r -- '{"windows":[]}'
                        fi
                        return 0
                    }
                    fzf() { :; }
                    _gw_fzf_pick() { print -r -- "$worktree_target"; }
                    _gw_has_town() { return 1; }
                    for action in new existing switch; do
                        cd "$source_dir"
                        case "$action" in
                            new) git_worktree_add feature main ;;
                            existing) git_worktree_add feature ;;
                            switch) git_worktree_switch ;;
                        esac
                        if [[ -n "$REX_BLOCK" ]]; then
                            [[ "$PWD" == "$source_dir" ]]
                            [[ "$(git branch --show-current)" == main ]]
                        else
                            [[ "$PWD" == "$worktree_target" ]]
                            [[ "$(git branch --show-current)" == feature ]]
                        fi
                    done
                    ''', "zsh", str(ROOT / "zsh.d/git-functions.zsh"), str(repo)],
                    env={**os.environ, "REX_SESSION": "", "REX_BLOCK": block, "GIT_WORKTREE_STACK": "plain"},
                    check=True, capture_output=True, text=True,
                )

    def test_prompt_titles_follow_branch_without_targeting_active_tab(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory).resolve() / "repo"
            log = Path(directory) / "calls"
            subprocess.run(["git", "init", "--initial-branch=feature/login", str(repo)], check=True, capture_output=True)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=Test", "-c",
                 "user.email=test@example.invalid", "-c", "commit.gpgsign=false",
                 "commit", "--allow-empty", "-m", "initial"],
                check=True, capture_output=True,
            )
            subprocess.run(
                ["zsh", "-f", "-e", "-c", '''
                source "$1"
                cd "$2"
                rex() {
                    print -r -- "$*" >> "$REX_TEST_LOG"
                    if [[ "$1 $2" == 'block inspect' ]]; then
                        print -r -- '{"block":{"window_id":"window:self"}}'
                    fi
                    return 0
                }
                _gw_rex_update_tab_title
                _gw_rex_update_tab_title
                git switch -c team/feature/next
                _gw_rex_update_tab_title
                git switch --detach
                _gw_rex_update_tab_title
                cd ..
                _gw_rex_update_tab_title
                cd "$2"
                git switch feature/login
                REX_BLOCK='' _gw_rex_update_tab_title
                ''', "zsh", str(ROOT / "zsh.d/git-functions.zsh"), str(repo)],
                env={**os.environ, "REX_SESSION": "", "REX_BLOCK": "block:self", "REX_TEST_LOG": str(log)},
                check=True, capture_output=True, text=True,
            )
            self.assertEqual(log.read_text().splitlines(), [
                "block inspect -s block:self block:self --json",
                f"block rename -s block:self block:self {repo}",
                "window rename -s block:self window:self login",
                "block inspect -s block:self block:self --json",
                f"block rename -s block:self block:self {repo}",
                "window rename -s block:self window:self next",
            ])

    def test_update_refreshes_rex_skill_on_both_platforms(self):
        mocks = """
        brew() { :; }; npm() { :; }; pi() { :; }; android() { :; }
        xcodes() { :; }
        gh() { print -r -- "gh $*"; }
        rex() { print -r -- "rex $*"; }
        """
        with tempfile.TemporaryDirectory() as directory:
            sudo = Path(directory) / "sudo"
            sudo.write_text('#!/bin/sh\nprintf "sudo %s\\n" "$*"\n')
            sudo.chmod(0o755)
            for platform in ("darwin24", "linux-gnu"):
                with self.subTest(platform=platform):
                    output = subprocess.check_output(
                        ["zsh", "-f", "-c", mocks + UPDATE + f"\nOSTYPE={platform}; update"],
                        env={**os.environ, "PATH": f"{directory}:{os.environ['PATH']}"},
                        text=True,
                    )
                    expected = (
                        "sudo mas upgrade\n" if platform.startswith("darwin")
                        else "sudo apt update\nsudo apt upgrade -y\nsudo apt autoremove -y\n"
                    )
                    self.assertEqual(
                        output,
                        expected + "gh extension upgrade stack\ngh skill update --all\n"
                        "rex skill setup --agent pi --session-naming\n",
                    )

    def test_update_reports_rex_failure(self):
        result = subprocess.run(
            ["zsh", "-f", "-c", 'gh() { :; }; rex() { return 1; }\n' + UPDATE + '\nOSTYPE=other; update'],
            capture_output=True,
        )
        self.assertEqual(result.returncode, 1)


if __name__ == "__main__":
    unittest.main()
