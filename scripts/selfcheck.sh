#!/usr/bin/env bash
# ai-infra selfcheck: run before every push. No network, no model, under ten seconds.
#
# Why it exists: a hook that exits non-zero fails open silently, and a skill whose description
# holds an unquoted ': ' loads with ALL frontmatter dropped. Neither shows an error; both make the
# plugin do nothing. This is the plugin's own version of the rule /init enforces on projects:
# run it before you ship it.
set -euo pipefail
cd "$(dirname "$0")/.."
ok() { echo "ok: $1"; }
fail() { echo "FAIL: $1" >&2; exit 1; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

# 1. The manifest and the marketplace parse under the strict validator.
claude plugin validate --strict . >"$TMP/v1" 2>&1 || fail "claude plugin validate --strict . : $(cat "$TMP/v1")"
claude plugin validate --strict .claude-plugin/plugin.json >"$TMP/v2" 2>&1 || fail "claude plugin validate --strict .claude-plugin/plugin.json : $(cat "$TMP/v2")"
ok "plugin validate (marketplace.json, plugin.json)"

# 2. Frontmatter: quoted descriptions, agent keys, skill names.
fm() { awk 'NR==1 && $0 != "---" { exit 1 } NR>1 && $0 == "---" { exit } NR>1 { print }' "$1"; }
for f in skills/*/SKILL.md agents/*.md; do
  [ -e "$f" ] || fail "no file matches $f"
  block=$(fm "$f") || fail "$f: no frontmatter block"
  desc=$(printf '%s\n' "$block" | sed -nE 's/^description:[[:space:]]*//p' | head -1)
  [ -n "$desc" ] || fail "$f: no description"
  case "$desc" in
    *": "*) case "$desc" in \"*|\'*) ;; *) fail "$f: description contains ': ' and is unquoted (YAML fails, ALL frontmatter is dropped)";; esac;;
  esac
done
for f in skills/*/SKILL.md; do
  folder=$(basename "$(dirname "$f")")
  name=$(fm "$f" | sed -nE 's/^name:[[:space:]]*//p' | head -1)
  [ "$name" = "$folder" ] || fail "$f: name '$name' does not match folder '$folder'"
done
for f in agents/*.md; do
  for k in $(fm "$f" | sed -nE 's/^([A-Za-z_-]+):.*/\1/p'); do
    case "$k" in name|description|tools) ;; *) fail "$f: frontmatter key '$k' (agents take only name, description, tools)";; esac
  done
done
ok "frontmatter"

# 3. Rules file shape and hooks.json.
n=$(wc -l <hooks/rules.md | tr -d ' ')
[ "$n" -le 25 ] || fail "hooks/rules.md is $n lines; cap is 25, delete a whole sentence"
c=$({ grep -o '{{PLUGIN_ROOT}}' hooks/rules.md || true; } | wc -l | tr -d ' ')
[ "$c" -eq 1 ] || fail "hooks/rules.md carries {{PLUGIN_ROOT}} $c times; exactly one (the notify line)"
python3 -m json.tool hooks/hooks.json >/dev/null || fail "hooks/hooks.json does not parse"
ok "rules.md ($n lines) and hooks.json"

# 4. SessionStart emitter: raw stdout, substituted, exit 0.
mkdir -p "$TMP/proj"
out=$(echo '{"hook_event_name":"SessionStart","source":"startup"}' | CLAUDE_PLUGIN_ROOT="$PWD" CLAUDE_PROJECT_DIR="$TMP/proj" bash hooks/session.sh) || fail "session.sh exited non-zero"
case "$out" in *origin/*) ;; *) fail "session.sh output lacks the rules (no 'origin/')";; esac
case "$out" in *'{{'*) fail "session.sh left a {{PLUGIN_ROOT}} unsubstituted";; esac
ok "session.sh"

# 5. SubagentStart emitter: the JSON form is the only one that lands.
out=$(echo '{}' | CLAUDE_PLUGIN_ROOT="$PWD" bash hooks/subagent.sh) || fail "subagent.sh exited non-zero"
printf '%s' "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin)["hookSpecificOutput"]; assert d["hookEventName"]=="SubagentStart" and d["additionalContext"].strip()' \
  || fail "subagent.sh output is not the hookSpecificOutput JSON form with a non-empty additionalContext"
ok "subagent.sh"

# 6. The git pre-commit hook, in real throwaway repos. No `|| ...` after the subshell: that would switch set -e off inside it.
(
  # An inherited GIT_DIR or global config would point these commands at a real repo or hooks folder.
  unset $(git rev-parse --local-env-vars) XDG_CONFIG_HOME GIT_CONFIG_GLOBAL GIT_TEMPLATE_DIR
  export HOME="$TMP" GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=s GIT_AUTHOR_EMAIL=s@x GIT_COMMITTER_NAME=s GIT_COMMITTER_EMAIL=s@x GIT_EDITOR=true
  HOOK="$PWD/templates/pre-commit"
  install_hook() { cp -n "$HOOK" "$(git rev-parse --git-path hooks)/pre-commit"; }
  commit() { date >>log; git add log; git commit -q --allow-empty -m x 2>"$TMP/err"; }
  allow() { commit || fail "pre-commit blocked: $1: $(cat "$TMP/err")"; }
  refused() { grep -q 'refusing to commit' "$TMP/err" || fail "$1: failed for another reason: $(cat "$TMP/err")"; }
  block() { if commit; then fail "pre-commit allowed: $1"; fi; refused "$1"; git checkout -q HEAD -- log; }
  edit() { echo "$1" >c; git add c; git commit -q -m "$1" 2>"$TMP/err"; }
  follow() { eval "$(sed -n "s/<topic>/$1/g; s/.*Branch first.*: git/git/p" "$TMP/err")" >/dev/null 2>&1 || fail "the refusal suggests a command that fails: $(cat "$TMP/err")"; }

  git init -q --bare -b main "$TMP/origin.git"
  git init -q -b main "$TMP/repo"; cd "$TMP/repo"; install_hook
  git remote add origin "$TMP/origin.git"
  allow "the first commit, remote already added"
  block "main with nothing pushed yet"; follow early; allow "the suggested branch, nothing pushed yet"; git switch -q main
  git remote remove origin; allow "main with no remote"
  git remote add origin "$TMP/origin.git"; git push -q origin main
  block "main with a remote"
  follow topic; allow "a topic branch"
  git switch -q -c main-fix origin/main; allow "a branch whose name starts with main"; git switch -q topic
  git worktree add -q -b wt "$TMP/wt" main; git worktree add -q "$TMP/wtmain" main
  cd "$TMP/wt"; allow "a topic branch in a worktree"
  cd "$TMP/wtmain"; block "main in a worktree while the main checkout is on a topic branch"
  cd "$TMP/repo"; git worktree remove --force "$TMP/wtmain"
  git checkout -q --detach; allow "a detached HEAD"

  # Conflicts: a stopped rebase is a detached HEAD and carries on; concluding a merge counts as a commit on whatever branch it is on.
  git checkout -q -b left main; edit left
  git checkout -q -b right main; edit right
  if git rebase left >/dev/null 2>&1; then fail "no rebase conflict to test"; fi
  echo both >c; git add c; git rebase --continue >/dev/null 2>&1 || fail "pre-commit blocked a rebase"
  git checkout -q -b other main; edit other
  if git merge left >/dev/null 2>&1; then fail "no merge conflict to test"; fi
  edit merged || fail "pre-commit blocked concluding a merge on a topic branch"
  git checkout -q main; git merge -q --ff-only right
  if git merge other >/dev/null 2>&1; then fail "no merge conflict on main to test"; fi
  if edit x; then fail "pre-commit allowed concluding a merge on main"; fi; refused "merge on main"
  follow merge-topic; edit x || fail "pre-commit blocked the merge on the suggested branch"
  git rev-parse -q --verify HEAD^2 >/dev/null || fail "the suggested branch lost the merge parent"
  git checkout -q main

  # Opt-out: untracked or `add -N` does not count, staged but left out of the commit does not count, committed does.
  mkdir .claude; touch .claude/allow-main; block "main with an untracked allow-main"
  git add -N .claude/allow-main; block "main with an intent-to-add allow-main"
  git add .claude/allow-main; echo y >>log
  if git commit -q -m y log 2>"$TMP/err"; then fail "pre-commit allowed a commit that leaves allow-main out"; fi; refused "allow-main left out"
  git commit -q -m opt-out .claude/allow-main || fail "pre-commit blocked the commit that adds allow-main"
  allow "main after the opt-out"

  # A default branch by another name, known from the clone.
  git init -q --bare -b trunk "$TMP/trunk.git"; git push -q "$TMP/trunk.git" topic:trunk
  git clone -q "$TMP/trunk.git" "$TMP/trunk"; cd "$TMP/trunk"; install_hook; block "a default branch named trunk"

  # A repo with its own hooks path keeps its own hook.
  git config core.hooksPath .githooks; mkdir .githooks; echo own >.githooks/pre-commit
  install_hook 2>/dev/null || true
  [ "$(cat .githooks/pre-commit)" = own ] || fail "the install command overwrote a repo's own pre-commit"
)
ok "pre-commit"

# 7. Scripts and templates parse.
for s in templates/new_worktree.sh scripts/detect.sh scripts/notify.sh templates/pre-commit; do bash -n "$s" || fail "$s: bash -n"; done
sed -e 's/{{TEST_COLLECT_ARGV}}/["python","-m","pytest","--collect-only","-q"]/' -e 's/{{RUNNER_PREFIX}}/python -m/' templates/test_docs.py >"$TMP/test_docs.py"
python3 -m py_compile "$TMP/test_docs.py" || fail "templates/test_docs.py does not compile once its slots are filled"
ok "bash -n and py_compile"

# 8. Detection on the plugin itself: no ecosystem, trailing block, DETECT_OK.
out=$(bash scripts/detect.sh) || fail "detect.sh exited non-zero"
case "$out" in *DETECT_OK=1*) ;; *) fail "detect.sh did not print DETECT_OK=1";; esac
case "$out" in *ECOSYSTEM=*) fail "detect.sh found an ecosystem in the plugin repo; it has none";; esac
ok "detect.sh"

# 9. Notify is a no-op without a topic.
NTFY_TOPIC= bash scripts/notify.sh a b || fail "notify.sh exited non-zero with NTFY_TOPIC unset"
ok "notify.sh"

# 10. Vendored files carry their attribution; the MIT notice ships.
for f in skills/grill-me/SKILL.md skills/grilling/SKILL.md skills/writing-for-agents/SKILL.md skills/writing-for-agents/SKILL-MECHANICS.md; do
  grep -q 'Vendored from' "$f" || fail "$f: missing 'Vendored from' attribution"
done
grep -q 'Adapted from' skills/handover/SKILL.md || fail "skills/handover/SKILL.md: missing 'Adapted from' attribution"
grep -q 'Matt Pocock' LICENSES/mattpocock-skills.MIT.txt || fail "LICENSES/mattpocock-skills.MIT.txt: not the upstream MIT notice"
ok "vendored attribution"

# 11. The deny list ships in two files that must agree byte for byte: the settings template and the doc test's _REQUIRED_DENIES.
python3 - <<'PY' || fail "templates/settings.json deny list and templates/test_docs.py _REQUIRED_DENIES differ"
import ast, json, re
denies = {d for d in json.load(open("templates/settings.json"))["permissions"]["deny"] if not d.startswith("__")}
src = open("templates/test_docs.py").read()
required = set(ast.literal_eval(re.search(r"_REQUIRED_DENIES = (\[.*?\])", src, re.S).group(1)))
assert denies == required, f"settings-only {denies - required}, test-only {required - denies}"
PY
ok "deny list agrees (settings.json, test_docs.py)"

# 12. The bullet trailer /lesson writes and the env item /init writes must match the regex test_docs checks.
python3 - <<'PY' || fail "a bullet in the documented format fails templates/test_docs.py's trailer regex"
import re
trailer = re.compile(re.search(r'trailer = re\.compile\(r"(.*?)"\)', open("templates/test_docs.py").read()).group(1))
lesson = open("skills/lesson/SKILL.md").read()
fmt = re.search(r"^- \*\*<mechanism>.*$", lesson, re.M).group(0).replace("<DATE>", "2026-01-01").replace("<cost>", "two hours")
env = re.search(r"^- \*\*The local `\{\{ENV_FILE\}\}`.*$", open("templates/AGENTS.md").read(), re.M).group(0).replace("{{DATE}}", "2026-01-01")
init = "- **x.** y. Check: `z`. Deliberate when: never. _(recorded 2026-01-01 by /init; cost if wrong: a)_"
for b in (fmt, env, init):
    assert trailer.search(b), b
PY
ok "bullet trailer agrees (lesson, AGENTS.md template, test_docs.py)"

# 13. Cache drift: an installed plugin is a COPY, so an edit to the cache changes what actually
# runs while the repo stays clean and git stays silent. That happened once (2026-09-07: another
# agent added the allow-main opt-out to the cache, not here, where the next reinstall would have
# deleted it). Compare the repo against the cache of the version this repo declares; any other
# version is a stale install, not drift.
VER=$(python3 -c 'import json;print(json.load(open(".claude-plugin/plugin.json"))["version"])')
MKT=$(python3 -c 'import json;print(json.load(open(".claude-plugin/marketplace.json"))["name"])')
CACHE="$HOME/.claude/plugins/cache/$MKT/$(python3 -c 'import json;print(json.load(open(".claude-plugin/plugin.json"))["name"])')/$VER"
if [ -d "$CACHE" ]; then
  diff -rq "$CACHE" . -x .git -x .in_use >"$TMP/drift" 2>&1 \
    || fail "the installed copy at $VER differs from this repo, so what runs is not what is committed.
Re-sync: claude plugin uninstall ai-infra@$MKT && claude plugin install ai-infra@$MKT
$(cat "$TMP/drift")"
  ok "cache matches repo ($VER)"
else
  ok "cache drift (not installed at $VER; nothing to compare)"
fi

echo "selfcheck: all green"
