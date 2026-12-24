#!/bin/sh
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd -P)
TEMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/uas-test.XXXXXX")
trap 'rm -rf -- "$TEMP_ROOT"' 0 HUP INT TERM

export UAS_HOME="$TEMP_ROOT/home"
export UAS_STATE_HOME="$TEMP_ROOT/state"
mkdir -p "$UAS_HOME"

fail() {
  printf 'test failure: %s\n' "$*" >&2
  exit 1
}

assert_link() {
  [ -L "$1" ] || fail "expected symbolic link: $1"
}

assert_missing() {
  if [ -e "$1" ] || [ -L "$1" ]; then
    fail "expected missing path: $1"
  fi
}

sh "$ROOT/install.sh" --mode link --agents all
assert_link "$UAS_HOME/.agents/skills/coding-style"
assert_link "$UAS_HOME/.agents/skills/surgical-implementation"
assert_link "$UAS_HOME/.claude/skills/coding-style"
assert_link "$UAS_HOME/.config/opencode/skills/coding-style"
assert_missing "$UAS_HOME/.agents/skills/security-audit"
assert_missing "$UAS_HOME/.claude/skills/security-audit"

sh "$ROOT/install.sh" --mode link --agents all
state_before=$(cksum "$UAS_STATE_HOME/installed.tsv")
dry_uninstall_output=$(sh "$ROOT/install.sh" --dry-run --uninstall --agents all)
[ "$state_before" = "$(cksum "$UAS_STATE_HOME/installed.tsv")" ] ||
  fail "dry-run uninstall changed installer state"
assert_link "$UAS_HOME/.agents/skills/coding-style"
printf '%s\n' "$dry_uninstall_output" | grep -q '^removed \[' &&
  fail "dry-run uninstall reported completed removal"
if find "$UAS_STATE_HOME" -maxdepth 1 -name '.installed.keep.*' | grep -q .; then
  fail "dry-run uninstall left a state staging file"
fi
sh "$ROOT/install.sh" --uninstall --agents all
assert_missing "$UAS_HOME/.agents/skills/coding-style"
assert_missing "$UAS_HOME/.agents/skills/surgical-implementation"
assert_missing "$UAS_HOME/.claude/skills/coding-style"
assert_missing "$UAS_HOME/.config/opencode/skills/coding-style"

sh "$ROOT/install.sh" --mode link --agents codex --all-skills
assert_link "$UAS_HOME/.agents/skills/coding-style"
assert_link "$UAS_HOME/.agents/skills/security-audit"
sh "$ROOT/install.sh" --uninstall --agents codex
assert_missing "$UAS_HOME/.agents/skills/security-audit"

sh "$ROOT/install.sh" --mode link --agents codex --skill security-audit
assert_link "$UAS_HOME/.agents/skills/security-audit"
assert_missing "$UAS_HOME/.agents/skills/coding-style"
sh "$ROOT/install.sh" --uninstall --agents codex --skill security-audit
assert_missing "$UAS_HOME/.agents/skills/security-audit"

sh "$ROOT/install.sh" --mode link --agents copilot --skill simplify-code
assert_link "$UAS_HOME/.agents/skills/simplify-code"
sh "$ROOT/install.sh" --uninstall --agents copilot --skill simplify-code
assert_missing "$UAS_HOME/.agents/skills/simplify-code"

sh "$ROOT/install.sh" --mode copy --agents codex --skill coding-style
target="$UAS_HOME/.agents/skills/coding-style"
[ -f "$target/.uas-managed" ] || fail "copy marker missing"
cmp "$ROOT/skills/coding-style/SKILL.md" "$target/SKILL.md" >/dev/null || fail "copied skill differs"
sh "$ROOT/install.sh" --mode copy --agents codex --skill coding-style

printf '%s\nsource=%s\n' 'managed-by=universal-agent-skills' "$TEMP_ROOT/foreign-source" \
  >"$target/.uas-managed"
sh "$ROOT/install.sh" --uninstall --agents codex --skill coding-style 2>/dev/null
[ -f "$target/SKILL.md" ] || fail "uninstall removed a copy owned by another source"
printf '%s\nsource=%s\n' 'managed-by=universal-agent-skills' "$ROOT/skills/coding-style" \
  >"$target/.uas-managed"

fail_bin="$TEMP_ROOT/fail-bin"
mkdir -p "$fail_bin"
printf '%s\n' '#!/bin/sh' 'exit 1' >"$fail_bin/cp"
chmod +x "$fail_bin/cp"
if PATH="$fail_bin:$PATH" sh "$ROOT/install.sh" --mode copy --agents codex --skill coding-style 2>/dev/null; then
  fail "copy refresh should fail when staging fails"
fi
[ -f "$target/SKILL.md" ] || fail "failed copy refresh removed the working installation"
if find "$UAS_HOME/.agents/skills" -maxdepth 1 -name '.coding-style.uas-tmp.*' | grep -q .; then
  fail "failed copy refresh left a staging directory"
fi

fail_mv_bin="$TEMP_ROOT/fail-mv-bin"
mkdir -p "$fail_mv_bin"
printf '%s\n' \
  '#!/bin/sh' \
  "case \"\$1\" in *.uas-tmp.*) exit 1 ;; esac" \
  'exec /bin/mv "$@"' >"$fail_mv_bin/mv"
chmod +x "$fail_mv_bin/mv"
if PATH="$fail_mv_bin:$PATH" sh "$ROOT/install.sh" \
  --mode copy --agents codex --skill coding-style 2>/dev/null; then
  fail "copy refresh should fail when activation fails"
fi
[ -f "$target/SKILL.md" ] || fail "activation failure removed the managed target"
if find "$UAS_HOME/.agents/skills" -maxdepth 1 \
  \( -name '.coding-style.uas-tmp.*' -o -name '.coding-style.uas-old.*' \) | grep -q .; then
  fail "activation failure left a staging or rollback directory"
fi

kill_mv_bin="$TEMP_ROOT/kill-mv-bin"
mkdir -p "$kill_mv_bin"
printf '%s\n' \
  '#!/bin/sh' \
  "case \"\$2\" in" \
  "  *.uas-old.*/target) /bin/mv \"\$@\"; kill -TERM \"\$PPID\"; exit 0 ;;" \
  'esac' \
  'exec /bin/mv "$@"' >"$kill_mv_bin/mv"
chmod +x "$kill_mv_bin/mv"
if PATH="$kill_mv_bin:$PATH" sh "$ROOT/install.sh" \
  --mode copy --agents codex --skill coding-style 2>/dev/null; then
  fail "interrupted copy refresh should exit non-zero"
fi
[ -f "$target/SKILL.md" ] || fail "interrupted copy refresh did not restore the managed target"
if find "$UAS_HOME/.agents/skills" -maxdepth 1 \
  \( -name '.coding-style.uas-tmp.*' -o -name '.coding-style.uas-old.*' \) | grep -q .; then
  fail "interrupted copy refresh left a staging or rollback directory"
fi

detached_clone="$TEMP_ROOT/detached-clone"
git clone --quiet --no-local "$ROOT" "$detached_clone" 2>/dev/null
git -C "$detached_clone" checkout --quiet --detach HEAD
cp "$ROOT/install.sh" "$detached_clone/install.sh"
# The clone already matches when the working tree is clean, so committing is only needed for local edits.
if [ -n "$(git -C "$detached_clone" status --porcelain)" ]; then
  git -C "$detached_clone" -c user.email=tests@example.invalid -c user.name=tests \
    commit --quiet -am "installer under test"
fi
detached_output=$(sh "$detached_clone/install.sh" --update --agents codex --skill coding-style 2>&1) &&
  fail "--update should fail on a detached checkout"
printf '%s\n' "$detached_output" | grep -q 'tracks no upstream branch' ||
  fail "--update did not explain the detached checkout"

plugin_cache="$UAS_HOME/.claude/plugins/cache/universal-agent-skills"
mkdir -p "$plugin_cache"
duplicate_output=$(sh "$ROOT/install.sh" --mode copy --agents codex --skill coding-style 2>&1)
printf '%s\n' "$duplicate_output" | grep -q 'native plugin also installed' ||
  fail "native plugin duplicate was not reported"
touch "$plugin_cache/.orphaned_at"
orphaned_output=$(sh "$ROOT/install.sh" --mode copy --agents codex --skill coding-style 2>&1)
printf '%s\n' "$orphaned_output" | grep -q 'native plugin also installed' &&
  fail "orphaned plugin cache was reported as a duplicate"
rm -- "$plugin_cache/.orphaned_at"
mkdir -p "$plugin_cache/universal-agent-skills/1.0.0" "$plugin_cache/universal-agent-skills/1.1.0"
touch "$plugin_cache/universal-agent-skills/1.0.0/.orphaned_at"
updated_output=$(sh "$ROOT/install.sh" --mode copy --agents codex --skill coding-style 2>&1)
printf '%s\n' "$updated_output" | grep -q 'native plugin also installed' ||
  fail "live plugin version beside an orphaned one was not reported"
touch "$plugin_cache/universal-agent-skills/1.1.0/.orphaned_at"
uninstalled_output=$(sh "$ROOT/install.sh" --mode copy --agents codex --skill coding-style 2>&1)
printf '%s\n' "$uninstalled_output" | grep -q 'native plugin also installed' &&
  fail "plugin cache holding only orphaned versions was reported as a duplicate"
rm -rf -- "$UAS_HOME/.claude/plugins"

sh "$ROOT/install.sh" --uninstall --agents codex --skill coding-style
assert_missing "$target"

mkdir -p "$target"
printf '%s\n' unmanaged >"$target/owner.txt"
if PATH="$fail_mv_bin:$PATH" sh "$ROOT/install.sh" \
  --mode copy --agents codex --skill coding-style --force 2>/dev/null; then
  fail "forced copy should fail when activation fails"
fi
[ -f "$target/owner.txt" ] || fail "activation failure did not restore unmanaged target"
rm -rf -- "$target"

mkdir -p "$target"
printf '%s\n' unmanaged >"$target/owner.txt"
if sh "$ROOT/install.sh" --mode link --agents codex --skill coding-style 2>/dev/null; then
  fail "unmanaged conflict should fail without --force"
fi
sh "$ROOT/install.sh" --mode link --agents codex --skill coding-style --force
find "$UAS_HOME/.agents/skills" -maxdepth 1 -name 'coding-style.uas-backup-*' | grep -q . || fail "backup missing"
sh "$ROOT/install.sh" --uninstall --agents codex --skill coding-style

project="$TEMP_ROOT/project"
mkdir -p "$project"
sh "$ROOT/install.sh" --mode copy --scope project --project-dir "$project" --agents claude
[ -f "$project/.claude/skills/verify-changes/SKILL.md" ] || fail "project install missing"
sh "$ROOT/install.sh" --uninstall --scope project --project-dir "$project" --agents claude
assert_missing "$project/.claude/skills/verify-changes"

other_project="$TEMP_ROOT/other-project"
nested_project="$project/nested"
for project_dir in "$project" "$other_project" "$nested_project"; do
  mkdir -p "$project_dir"
  sh "$ROOT/install.sh" --mode copy --scope project --project-dir "$project_dir" --agents claude --skill verify-changes
done
project_output=$(sh "$ROOT/install.sh" --uninstall --scope project --project-dir "$project" --agents claude 2>&1)
assert_missing "$project/.claude/skills/verify-changes"
[ -f "$other_project/.claude/skills/verify-changes/SKILL.md" ] ||
  fail "project uninstall removed another project's installation"
printf '%s\n' "$project_output" | grep -F 'outside the expected adapter path' | grep -Fq '/other-project/' &&
  fail "project uninstall warned about another project's record"
printf '%s\n' "$project_output" | grep -F 'outside the expected adapter path' | grep -Fq '/project/nested/' ||
  fail "project uninstall did not report a record below its own directory"
sh "$ROOT/install.sh" --uninstall --scope project --project-dir "$other_project" --agents claude
sh "$ROOT/install.sh" --uninstall --scope project --project-dir "$nested_project" --agents claude
assert_missing "$other_project/.claude/skills/verify-changes"
assert_missing "$nested_project/.claude/skills/verify-changes"

dry_home="$TEMP_ROOT/dry-home"
UAS_HOME="$dry_home" sh "$ROOT/install.sh" --dry-run --agents all
[ ! -e "$dry_home" ] || fail "dry-run wrote to disk"

version=$(sed -n 's/^[[:space:]]*"version":[[:space:]]*"\([^"]*\)".*/\1/p' "$ROOT/.claude-plugin/plugin.json" | head -n 1)
[ "$(sh "$ROOT/install.sh" --version)" = "universal-agent-skills $version" ] ||
  fail "install.sh --version does not report the manifest version"
[ "$(sh "$ROOT/bootstrap.sh" --version)" = "universal-agent-skills $version" ] ||
  fail "bootstrap.sh --version does not report the checkout version"
for script in install.sh bootstrap.sh; do
  status=0
  sh "$ROOT/$script" --no-such-option 2>/dev/null || status=$?
  [ "$status" -eq 2 ] || fail "$script exited $status instead of 2 for invalid usage"
done

bootstrap_home="$TEMP_ROOT/bootstrap-home"
UAS_HOME="$bootstrap_home" sh "$ROOT/bootstrap.sh" --dry-run --agents all
[ ! -e "$bootstrap_home" ] || fail "bootstrap dry-run wrote to disk"
if UAS_HOME="$bootstrap_home" sh "$ROOT/bootstrap.sh" --dry-run \
  --repo https://github.com/example/repository.git --ref -unsafe 2>/dev/null; then
  fail "bootstrap accepted an option-like Git ref"
fi
if UAS_HOME="$bootstrap_home" sh "$ROOT/bootstrap.sh" --dry-run \
  --repo https://user:dummy@example.com/repository.git >/dev/null 2>&1; then
  fail "bootstrap accepted credentials in an HTTPS repository URL"
fi

slow_git="$TEMP_ROOT/slow-git"
mkdir -p "$slow_git"
printf '%s\n' '#!/bin/sh' 'case "$*" in *fetch*) sleep 2 ;; esac' >"$slow_git/git"
chmod +x "$slow_git/git"
interrupted_data="$TEMP_ROOT/interrupted-data"
mkdir -p "$interrupted_data"
PATH="$slow_git:$PATH" sh "$ROOT/bootstrap.sh" --repo https://example.invalid/repo.git \
  --install-dir "$interrupted_data/repo" >/dev/null 2>&1 &
interrupted_pid=$!
sleep 1
kill -TERM "$interrupted_pid"
status=0
wait "$interrupted_pid" || status=$?
[ "$status" -eq 143 ] || fail "interrupted bootstrap exited $status instead of 143"
[ -z "$(ls -A "$interrupted_data")" ] || fail "interrupted bootstrap left its staging directory"

dry_checkout="$TEMP_ROOT/dry-checkout"
dry_sentinel="$TEMP_ROOT/dry-checkout-executed"
mkdir -p "$dry_checkout"
printf '%s\n' '#!/bin/sh' "touch \"\$UAS_DRY_RUN_SENTINEL\"" >"$dry_checkout/install.sh"
UAS_DRY_RUN_SENTINEL="$dry_sentinel" sh "$ROOT/bootstrap.sh" --dry-run \
  --repo https://github.com/example/repository.git --install-dir "$dry_checkout"
assert_missing "$dry_sentinel"

fake_claude="$TEMP_ROOT/fake-claude"
printf '%s\n' '#!/bin/sh' "printf '%s\\n' '[]'" >"$fake_claude"
chmod +x "$fake_claude"
fake_codex="$TEMP_ROOT/fake-codex"
printf '%s\n' '#!/bin/sh' \
  'case "$*" in' \
  '  "plugin marketplace list --json") printf "%s\n" '\''{"marketplaces":[]}'\'' ;;' \
  '  "plugin list --available --json") printf "%s\n" '\''{"installed":[],"available":[]}'\'' ;;' \
  '  "mcp list --json") printf "%s\n" '\''[]'\'' ;;' \
  'esac' >"$fake_codex"
chmod +x "$fake_codex"
fake_text="$TEMP_ROOT/fake-text"
printf '%s\n' '#!/bin/sh' \
  'case "$*" in' \
  '  "mcp list --json") printf "%s\n" '\''{"mcpServers":{}}'\'' ;;' \
  'esac' >"$fake_text"
chmod +x "$fake_text"
stack_output=$(UAS_HOME="$bootstrap_home" \
  UAS_CLAUDE_COMMAND="$fake_claude" \
  UAS_CODEX_COMMAND="$fake_codex" \
  UAS_COPILOT_COMMAND="$fake_text" \
  UAS_OPENCODE_COMMAND="$fake_text" \
  UAS_CODE_COMMAND="$fake_text" \
  sh "$ROOT/bootstrap.sh" --dry-run --agents all --with-agent-stack)
printf '%s\n' "$stack_output" | grep -q 'audit complete; no changes were made' ||
  fail "bootstrap did not run the agent stack audit"
[ ! -e "$bootstrap_home" ] || fail "agent stack dry-run wrote to the test home"

target="$UAS_HOME/.agents/skills/coding-style"
sh "$ROOT/install.sh" --mode copy --agents codex --skill coding-style
rm -rf -- "$target"
mkdir -p "$target"
printf '%s\n' user-content >"$target/notes.txt"
sh "$ROOT/install.sh" --uninstall --agents codex --skill coding-style 2>/dev/null
[ -f "$target/notes.txt" ] || fail "uninstall removed an unmanaged replacement"
rm -rf -- "$target"

race_home="$TEMP_ROOT/race-home"
for _ in 1 2 3 4; do
  UAS_HOME="$race_home" UAS_STATE_HOME="$TEMP_ROOT/race-state" \
    sh "$ROOT/install.sh" --agents all --all-skills --mode link >/dev/null 2>&1 &
done
wait
[ -z "$(find "$ROOT/skills" -type l)" ] || fail "concurrent installs linked inside the source skills"
expected_records=$(($(find "$ROOT/skills" -mindepth 1 -maxdepth 1 -type d | wc -l) * 3))
[ "$(wc -l <"$TEMP_ROOT/race-state/installed.tsv" | tr -d ' ')" -eq "$expected_records" ] ||
  fail "concurrent installs lost state records"
[ ! -e "$TEMP_ROOT/race-state/.lock" ] || fail "installer left its lock behind"
mkdir "$TEMP_ROOT/race-state/.lock"
printf '%s\n' 999999 >"$TEMP_ROOT/race-state/.lock/pid"
UAS_HOME="$race_home" UAS_STATE_HOME="$TEMP_ROOT/race-state" sh "$ROOT/install.sh" --agents codex --skill debug >/dev/null ||
  fail "a lock left by a dead process blocked the installer"

printf '%s\n' "POSIX installer tests passed."
