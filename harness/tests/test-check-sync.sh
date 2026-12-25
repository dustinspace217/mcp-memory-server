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
#             answer, not against itself. One line holds paths that differ from
#             an origin path only where it has a dot, and must not change (WC-8).
#   check     SKIP / SYNC (with a control proving the rewrite changed files) /
#             DIFFERS on a same-length in-place edit (TA-2: a line-count check
#             would miss it) / MISSING on its own (TA-3), each with the summary
#             count asserted. The same for a skill file, except that a skill
#             whose folder is not deployed only warns (CR-4).
#   ref       --ref HEAD is SYNC; --ref bfe492f (before the #107 sync) DIFFERS;
#             a bad ref and a bad argument are exit 2.
#   scratch   a small repo made here: --ref follows a symlink and ignores a
#             dotfile, as install.sh does (WC-5); the installed pre-push hook
#             is reported when missing or different (FX-1); the secret scan's
#             commit range with several remotes (FY-1, FY-2).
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
		"z /home/dustin/.claude/hooks/a.py" \
		"/home/dustin/xclaude /home/dustin/xlocal/state/claude-memory-audit" | substitute_paths -)"
	want="$(printf '%s\n' "x /opt/st|ate/ts" 'y /opt/my ws\x/proj' "z /opt/a&b/.claude/hooks/a.py" \
		"/home/dustin/xclaude /home/dustin/xlocal/state/claude-memory-audit")"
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
	ok "golden: each rule rewrites once, '&', '|', '\\' and spaces survive literally, and a dot matches only a dot"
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
total=0
for src in "$HARNESS_DIR"/hooks/* "$HARNESS_DIR"/skills/*/*; do
	[[ -f "$src" ]] || continue
	target="$CLAUDE_HOME/${src#"$HARNESS_DIR/"}"
	mkdir -p "$(dirname "$target")"
	substitute_paths "$src" > "$target"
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

expect "rewritten deployment -> SYNC, all $total counted" 0 "^SYNC: all $total harness files" -- "$CHECK"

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
expect "same-length edit is named" 1 "^DIFFERS  hooks/memory-save-gate.sh" -- "$CHECK"
cp "$TMP/gate.orig" "$gate"

mv "$CLAUDE_HOME/hooks/resume_gap.py" "$TMP/resume_gap.py"
expect "removed deployed file -> MISSING, 1 of $total" 1 "^MISSING  hooks/resume_gap.py" -- "$CHECK"
expect "removed deployed file is the only drift" 1 "^check-sync: 1 of $total" -- "$CHECK"
mv "$TMP/resume_gap.py" "$CLAUDE_HOME/hooks/resume_gap.py"

skill="$CLAUDE_HOME/skills/audit-memory"
cp "$skill/SKILL.md" "$TMP/skill.orig"
echo "edited" >> "$skill/SKILL.md"
expect "edited skill -> DIFFERS" 1 "^DIFFERS  skills/audit-memory/SKILL.md" -- "$CHECK"
rm "$skill/SKILL.md"
expect "file gone from a deployed skill -> MISSING" 1 "^MISSING  skills/audit-memory/SKILL.md" -- "$CHECK"
rmdir "$skill"
expect "skill not deployed at all -> WARN" 0 "^WARN: skills/audit-memory/SKILL.md" -- "$CHECK"
expect "skill not deployed at all is not counted" 0 "^SYNC: all $((total - 1)) harness files" -- "$CHECK"
mkdir "$skill" && cp "$TMP/skill.orig" "$skill/SKILL.md"

# --- ref: committed content ---------------------------------------------------
# The fake deployment was built from the working tree; --ref HEAD matches it
# only while the tree has no uncommitted hook edits, so compare HEAD against a
# deployment built from HEAD itself.
# From here on CLAUDE_HOME is the HEAD-built deployment, both while building it
# (the rewrite writes CLAUDE_HOME into the files) and while checking it.
export CLAUDE_HOME="$TMP/claude-head"
git -C "$REPO_ROOT" ls-tree -r --name-only HEAD harness/hooks/ harness/skills/ |
	while IFS= read -r path; do
		target="$CLAUDE_HOME/${path#harness/}"
		mkdir -p "$(dirname "$target")"
		git -C "$REPO_ROOT" show "HEAD:$path" | substitute_paths - > "$target"
	done
expect "--ref HEAD against a HEAD-built deployment -> SYNC" 0 "^SYNC: .*(at HEAD)" -- "$CHECK" --ref HEAD
expect "--ref bfe492f (before the #107 sync) -> DIFFERS" 1 "^DIFFERS  hooks/load-l0-context.py" -- "$CHECK" --ref bfe492f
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

# --- scratch: a repo made here, so its commits, remotes and hooks are ours -----
# Copies of the scripts under test, one hook, one symlinked hook, one dotfile.
# git's identity and hooks folder are set in the repo itself, so the user's
# global git config (commit hooks, signing) plays no part.
S="$TMP/scratch"
mkdir -p "$S/harness/hooks" "$S/lib" "$S/.githooks"
cp "$HARNESS_DIR/paths.sh" "$HARNESS_DIR/check-sync.sh" "$S/harness/"
cp "$PREPUSH" "$S/.githooks/pre-push"
echo "plain" > "$S/harness/hooks/plain.sh"
echo "linked" > "$S/lib/real.sh"
ln -s ../../lib/real.sh "$S/harness/hooks/link.sh"
echo "hidden" > "$S/harness/hooks/.hidden"
g() { git -C "$S" "$@"; }
g init -q -b main
g config user.name test
g config user.email test@example.invalid
g config commit.gpgsign false
g config core.hooksPath "$TMP/scratch-hooks"
mkdir -p "$TMP/scratch-hooks"
g add -A && g commit -q -m base
export CLAUDE_HOME="$TMP/claude-scratch"
mkdir -p "$CLAUDE_HOME/hooks"
echo "plain" > "$CLAUDE_HOME/hooks/plain.sh"
echo "linked" > "$CLAUDE_HOME/hooks/link.sh"
SC="$S/harness/check-sync.sh"
expect "scratch: --ref follows a symlink, ignores a dotfile" 0 "^SYNC: all 2 harness files" -- "$SC" --ref HEAD
echo "older" > "$CLAUDE_HOME/hooks/link.sh"
expect "scratch: --ref sees drift behind a symlink" 1 "^DIFFERS  hooks/link.sh" -- "$SC" --ref HEAD
echo "linked" > "$CLAUDE_HOME/hooks/link.sh"

expect "scratch: no installed pre-push hook -> WARN, exit 0" 0 "^WARN: no pre-push hook" -- "$SC"
echo "other" > "$TMP/other-hook"
ln -s "$TMP/other-hook" "$TMP/scratch-hooks/pre-push"
expect "scratch: a symlink to another hook -> WARN naming its target" 0 "a symlink to $TMP/other-hook) is not the current" -- "$SC"
cp --remove-destination "$PREPUSH" "$TMP/scratch-hooks/pre-push"
if [[ "$("$SC")" == *WARN* ]]; then
	bad "scratch: a current pre-push hook still warns"
else
	ok "scratch: a current pre-push hook does not warn"
fi

# Remotes: origin, backup, and origin/x, whose refs sit under origin's prefix.
# `git remote add` may refuse the nested name, so it is written as config.
for r in origin backup origin/x; do g config "remote.$r.url" "$TMP/none"; done
g update-ref refs/remotes/origin/main HEAD
# The commit adds a made-up token, assembled here so this file holds no match
# for a secret scanner. Only the remotes named in each case have the commit.
printf 'token = "%s%s"\n' "ghp_" "$(printf 'a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8')" > "$S/lib/leak.txt"
g add -A && g commit -q -m "adds the token"
tip="$(g rev-parse HEAD)"
push_line="refs/heads/new $tip refs/heads/new $zero"
# spush <PATH prefix> — the hook in the scratch repo, pushing a new branch to origin.
spush() { (cd "$S" && PATH="$1$PATH" "$S/.githooks/pre-push" origin url <<<"$push_line"); }
# in_range <label> <yes|no> — run the hook with the stub scanner, then ask git
# which commits the range it was given holds, and check whether the tip is one.
in_range() {
	local opts got=no
	: > "$STUB_LOG"
	spush "$TMP/bin:" >/dev/null 2>&1
	opts="$(sed -n 's/.*--log-opts=\(.*\) --no-banner.*/\1/p' "$STUB_LOG")"
	# Unquoted on purpose: the options are separated by spaces, as gitleaks splits them.
	# shellcheck disable=SC2086
	[[ -n "$opts" ]] && g rev-list $opts | grep -q "$tip" && got=yes
	if [[ -n "$opts" && "$got" == "$2" ]]; then ok "$1"; else bad "$1 (range '$opts', tip in range: $got)"; fi
}
in_range "scratch: a commit no remote has is scanned" yes
g update-ref refs/remotes/backup/main "$tip"
in_range "scratch: a commit only another remote has is scanned" yes
g update-ref refs/remotes/origin/x/main "$tip"
in_range "scratch: a commit only remote origin/x has is scanned for origin" yes
# The real scanner, once, to prove it accepts the --exclude range (WC-7).
if command -v gitleaks >/dev/null 2>&1; then
	expect "scratch: real gitleaks finds the token in that range" 1 "possible secret in refs/heads/new" -- spush ""
else
	echo "SKIP  scratch: gitleaks is not installed, so the real scan was not run"
fi
g update-ref refs/remotes/origin/main "$tip"
in_range "scratch: a commit origin already has is not scanned again" no

echo
echo "RESULT: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
