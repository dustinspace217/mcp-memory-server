#!/usr/bin/env bash
# harness/tests/test-check-sync.sh — falsifying tests for harness/check-sync.sh,
# harness/paths.sh and .githooks/pre-push.
#
# Everything runs against a throwaway deployment in mktemp -d. It never runs
# install.sh and never touches the real ~/.claude: every case points
# CLAUDE_HOME at the temp directory, and a guard refuses to run if that ever
# resolves to the real one. The --ref and pre-push cases read this repo's own
# history (commits HEAD and bfe492f), read-only.
#
# Cases:
#   golden    substitute_paths against literal expected text, one line per
#             rule, with target paths containing '&' and a space (QA
#             2026-12-09 TA-1, SA-5): the rewrite is checked against a fixed
#             answer, not against itself.
#   check     SKIP / SYNC (with a control proving the rewrite changed files) /
#             DIFFERS on a same-length in-place edit (TA-2: a line-count check
#             would miss it) / MISSING on its own (TA-3), each with the summary
#             count asserted.
#   ref       --ref HEAD is SYNC; --ref bfe492f (before the #107 sync) DIFFERS;
#             a bad ref and a bad argument are exit 2.
#   pre-push  the hook itself, fed the stdin git would send (TA-4): a synced
#             commit passes, a drifted commit is blocked, a branch deletion is
#             skipped.
#
# Usage: bash harness/tests/test-check-sync.sh   (exit 0 = all pass)

set -uo pipefail

HARNESS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_ROOT="$(cd "$HARNESS_DIR/.." && pwd)"
CHECK="$HARNESS_DIR/check-sync.sh"
PREPUSH="$REPO_ROOT/.githooks/pre-push"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

pass=0
fail=0
ok()  { echo "PASS  $1"; pass=$((pass + 1)); }
bad() { echo "FAIL  $1"; fail=$((fail + 1)); }

# expect <label> <wanted exit> <grep pattern> -- <command...>
expect() {
	local label="$1" want="$2" pattern="$3" out code
	shift 4
	out="$("$@" 2>&1)"; code=$?
	if [[ $code -eq $want ]] && grep -q -- "$pattern" <<<"$out"; then
		ok "$label"
	else
		bad "$label (exit $code, wanted $want; output: $out)"
	fi
}

# --- golden: the rewrite against a fixed answer ------------------------------
# Each function sets the three paths as locals, so sourcing paths.sh inside it
# leaves the script-level values untouched.
golden_rewrite() {
	local CLAUDE_HOME="/opt/a&b/.claude" WORKSPACE_BASE='/opt/my ws\x' AUDIT_STATE_DIR="/opt/st|ate"
	local got want
	# shellcheck source=SCRIPTDIR/../paths.sh
	source "$HARNESS_DIR/paths.sh"
	got="$(printf '%s\n' \
		"x /home/dustin/.local/state/claude-memory-audit/ts" \
		"y /home/dustin/Claude/proj" \
		"z /home/dustin/.claude/hooks/a.py" | substitute_paths -)"
	want="$(printf '%s\n' "x /opt/st|ate/ts" 'y /opt/my ws\x/proj' "z /opt/a&b/.claude/hooks/a.py")"
	[[ "$got" == "$want" ]]
}
# The guard's own message must appear: GNU sed would also reject a raw newline
# (an unterminated s command), so a bare non-zero exit would not prove the
# guard ran (QA 2026-12-09 FX-4).
golden_newline_refused() {
	local CLAUDE_HOME=$'/opt/bad\nname' WORKSPACE_BASE="/opt/ws" AUDIT_STATE_DIR="/opt/state"
	local err
	# shellcheck source=SCRIPTDIR/../paths.sh
	source "$HARNESS_DIR/paths.sh"
	err="$(echo x | substitute_paths - 2>&1 >/dev/null)" && return 1
	grep -q "refusing a path that contains a newline" <<<"$err"
}
if golden_rewrite; then
	ok "golden: each rule rewrites once, and '&', '|', '\\' and spaces survive literally"
else
	bad "golden: substitute_paths output differs from the fixed answer"
fi
if golden_newline_refused; then
	ok "golden: a path containing a newline is refused by the guard"
else
	bad "golden: a path containing a newline was not refused by the guard"
fi

# --- check: working-tree mode against a fake deployment ----------------------
export CLAUDE_HOME="$TMP/claude" WORKSPACE_BASE="$TMP/ws" AUDIT_STATE_DIR="$TMP/audit"
if [[ "$(realpath -m "$CLAUDE_HOME")" == "$(realpath -m "$HOME/.claude")" ]]; then
	echo "REFUSING: CLAUDE_HOME resolves to the real ~/.claude"
	exit 2
fi

expect "no deployed dir -> SKIP, exit 0" 0 "^SKIP:" -- "$CHECK"

# shellcheck source=SCRIPTDIR/../paths.sh
source "$HARNESS_DIR/paths.sh"
mkdir -p "$CLAUDE_HOME/hooks"
total=0
for src in "$HARNESS_DIR"/hooks/*; do
	[[ -f "$src" ]] || continue
	substitute_paths "$src" > "$CLAUDE_HOME/hooks/$(basename "$src")"
	total=$((total + 1))
done

changed=0
for src in "$HARNESS_DIR"/hooks/*; do
	[[ -f "$src" ]] || continue
	cmp -s "$src" "$CLAUDE_HOME/hooks/$(basename "$src")" || changed=$((changed + 1))
done
if [[ $changed -gt 0 ]]; then
	ok "control: the path rewrite changed $changed deployed file(s)"
else
	bad "control: the path rewrite changed nothing, so the SYNC case is vacuous"
fi

expect "rewritten deployment -> SYNC, all $total counted" 0 "^SYNC: all $total hook files" -- "$CHECK"

gate="$CLAUDE_HOME/hooks/memory-save-gate.sh"
cp "$gate" "$TMP/gate.orig"
# Same-length, in-place edit: flip the first character of the last line, so
# line and byte counts stay equal and only a byte comparison sees it.
last="$(tail -n 1 "$gate")"
first="${last:0:1}"; [[ "$first" == "X" ]] && repl="Y" || repl="X"
{ head -n -1 "$gate"; printf '%s%s\n' "$repl" "${last:1}"; } > "$TMP/gate.new"
mv "$TMP/gate.new" "$gate"
if [[ "$(wc -c < "$gate")" == "$(wc -c < "$TMP/gate.orig")" ]]; then
	ok "control: the edit kept the byte count"
else
	bad "control: the edit changed the byte count"
fi
expect "same-length edit -> DIFFERS memory-save-gate.sh, 1 of $total" 1 "^check-sync: 1 of $total" -- "$CHECK"
expect "same-length edit is named" 1 "^DIFFERS  memory-save-gate.sh" -- "$CHECK"
cp "$TMP/gate.orig" "$gate"

mv "$CLAUDE_HOME/hooks/resume_gap.py" "$TMP/resume_gap.py"
expect "removed deployed file -> MISSING, 1 of $total" 1 "^MISSING  resume_gap.py" -- "$CHECK"
expect "removed deployed file is the only drift" 1 "^check-sync: 1 of $total" -- "$CHECK"
mv "$TMP/resume_gap.py" "$CLAUDE_HOME/hooks/resume_gap.py"

# --- ref: committed content ---------------------------------------------------
# The fake deployment was built from the working tree; --ref HEAD matches it
# only while the tree has no uncommitted hook edits, so compare HEAD against a
# deployment built from HEAD itself.
# From here on CLAUDE_HOME is the HEAD-built deployment, both while building it
# (the rewrite writes CLAUDE_HOME into the files) and while checking it.
export CLAUDE_HOME="$TMP/claude-head"
mkdir -p "$CLAUDE_HOME/hooks"
git -C "$REPO_ROOT" ls-tree HEAD harness/hooks/ | awk -F'\t' '$1 ~ / blob / {print $2}' |
	while IFS= read -r path; do
		git -C "$REPO_ROOT" show "HEAD:$path" | substitute_paths - > "$CLAUDE_HOME/hooks/${path#harness/hooks/}"
	done
expect "--ref HEAD against a HEAD-built deployment -> SYNC" 0 "^SYNC: .*(at HEAD)" -- "$CHECK" --ref HEAD
expect "--ref bfe492f (before the #107 sync) -> DIFFERS" 1 "^DIFFERS  load-l0-context.py" -- "$CHECK" --ref bfe492f
expect "--ref with an unknown commit -> exit 2" 2 "^ERROR: cannot read commit" -- "$CHECK" --ref no-such-ref
expect "an unknown argument -> exit 2" 2 "^ERROR: usage" -- "$CHECK" --bogus

expect "a path paths.sh refuses -> exit 2" 2 "refusing a path" -- env AUDIT_STATE_DIR=$'/opt/bad\nname' "$CHECK"

# --- pre-push: the hook fed the stdin git sends --------------------------------
# A stub gitleaks on PATH records its arguments and exits with $STUB_EXIT, so
# these cases do not depend on the real scanner or on what it would find.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/gitleaks" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_LOG"
exit "${STUB_EXIT:-0}"
STUB
chmod +x "$TMP/bin/gitleaks"
export STUB_LOG="$TMP/gitleaks-args.log"
zero="0000000000000000000000000000000000000000"
head_sha="$(git -C "$REPO_ROOT" rev-parse HEAD)"
old_sha="$(git -C "$REPO_ROOT" rev-parse bfe492f)"
# prepush <stdin line> [stub exit] — run the hook from the repo root as git would.
prepush() { (cd "$REPO_ROOT" && PATH="$TMP/bin:$PATH" STUB_EXIT="${2:-0}" "$PREPUSH" origin url <<<"$1"); }
expect "pre-push: a synced branch tip is allowed" 0 "^SYNC: .*at $head_sha" -- prepush "refs/heads/main $head_sha refs/heads/main $old_sha"
expect "pre-push: a drifted branch tip is blocked" 1 "^pre-push: blocked. The tip of refs/heads/old" -- prepush "refs/heads/old $old_sha refs/heads/old $zero"
expect "pre-push: a branch deletion is skipped" 0 "" -- prepush "(delete) $zero refs/heads/gone $old_sha"
expect "pre-push: a tag on an old commit is not drift-checked" 0 "" -- prepush "refs/tags/v0 $old_sha refs/tags/v0 $zero"
expect "pre-push: a gitleaks finding blocks" 1 "possible secret" -- prepush "refs/heads/main $head_sha refs/heads/main $old_sha" 42
expect "pre-push: a failed scan blocks as could-not-run" 1 "secret scan could not run" -- prepush "refs/heads/main $head_sha refs/heads/main $old_sha" 3
: > "$STUB_LOG"
prepush "refs/heads/main $head_sha refs/heads/main $old_sha" >/dev/null 2>&1
if grep -q -- "--log-opts=$old_sha..$head_sha" "$STUB_LOG"; then
	ok "pre-push: a normal update scans remote..local"
else
	bad "pre-push: normal update range wrong: $(cat "$STUB_LOG")"
fi
: > "$STUB_LOG"
prepush "refs/heads/main $head_sha refs/heads/main 1111111111111111111111111111111111111111" >/dev/null 2>&1
if grep -q -- "--log-opts=$head_sha --not --remotes=origin" "$STUB_LOG"; then
	ok "pre-push: an unfetched remote tip falls back to --not --remotes"
else
	bad "pre-push: unfetched remote tip range wrong: $(cat "$STUB_LOG")"
fi

echo
echo "RESULT: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
