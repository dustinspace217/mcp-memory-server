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
#             is reported when missing or different (FX-1); --ref must
#             not print SYNC over a file it left out or compared with itself
#             (export-ignore, no hooks, symlinks: AT-1 to AT-3); hooks or skills
#             deployed without the other (XFA-4); the secret scan's commit range
#             with several remotes (FY-1, FY-2), an unlistable one (XFA-5) or a
#             space in a name (XFN-5); a git failure that gitleaks hides; a token
#             added in a merge, tags on non-commits, refs with spaces, and the
#             other cases of the last review (HT-1 to HT-7).
#   pre-push  the hook itself, fed the stdin git would send (TA-4): a synced
#             commit passes, a drifted commit is blocked, a branch deletion is
#             skipped.
#
# Usage: bash harness/tests/test-check-sync.sh   (exit 0 = all pass)

set -uo pipefail

# Forget any repository the caller's environment names. Git sets GIT_DIR and the
# like when it runs a hook, and they override `git -C`, so the scratch commits,
# config and refs made below would land in the caller's repository (XFA-1).
git_vars="$(git rev-parse --local-env-vars)" || exit 2
# Unquoted on purpose: one variable name per word.
# shellcheck disable=SC2086
unset $git_vars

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
# deploy <harness folder> — fill $CLAUDE_HOME from it with install.sh's file
# selection and path rewrite, and set $deployed to the number of files written.
deploy() {
	local src target
	deployed=0
	for src in "$1"/hooks/* "$1"/skills/*/*; do
		[[ -f "$src" ]] || continue
		target="$CLAUDE_HOME/${src#"$1/"}"
		mkdir -p "$(dirname "$target")"
		substitute_paths "$src" > "$target"
		deployed=$((deployed + 1))
	done
}
deploy "$HARNESS_DIR"
total=$deployed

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

expect "rewritten deployment -> SYNC, all $total counted" 0 "^SYNC: all $total hook and skill files" -- "$CHECK"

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
expect "skill not deployed at all is not counted" 0 "^SYNC: all $((total - 1)) hook and skill files" -- "$CHECK"
mkdir "$skill" && cp "$TMP/skill.orig" "$skill/SKILL.md"

# --- ref: committed content ---------------------------------------------------
# The fake deployment was built from the working tree; --ref HEAD matches it
# only while the tree has no uncommitted hook edits, so compare HEAD against a
# deployment built from HEAD itself.
# From here on CLAUDE_HOME is the HEAD-built deployment, both while building it
# (the rewrite writes CLAUDE_HOME into the files) and while checking it.
export CLAUDE_HOME="$TMP/claude-head"
# A real checkout of HEAD, so a symlink is installed as the file it points to
# (XFA-10; `git show` prints the link's target path instead). The count is
# asserted, so --ref leaving out the skills would show (TA-4).
if ! { git clone -q --shared --no-checkout "$REPO_ROOT" "$TMP/head" &&
	git -C "$TMP/head" checkout -q --detach "$(git -C "$REPO_ROOT" rev-parse HEAD)"; }; then
	echo "REFUSING: could not check out HEAD"
	exit 2
fi
deploy "$TMP/head/harness"
expect "--ref HEAD against a HEAD-built deployment -> SYNC, all $deployed counted" 0 "^SYNC: all $deployed hook and skill files.*(at HEAD)" -- "$CHECK" --ref HEAD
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
expect "pre-push: the block names the fingerprint form that survives a merge" 1 "without the commit ID (file:rule:line)" -- prepush "refs/heads/main $head_sha refs/heads/main $old_sha" 42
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
# Stop before the first config change or commit if git would act on another repository.
if [[ "$(g rev-parse --show-toplevel --absolute-git-dir)" != "$(realpath "$S")"$'\n'"$(realpath "$S")/.git" ]]; then
	echo "REFUSING: git does not treat $S as its own repository"
	exit 2
fi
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
expect "scratch: --ref follows a symlink, ignores a dotfile" 0 "^SYNC: all 2 hook and skill files" -- "$SC" --ref HEAD
echo "older" > "$CLAUDE_HOME/hooks/link.sh"
expect "scratch: --ref sees drift behind a symlink" 1 "^DIFFERS  hooks/link.sh" -- "$SC" --ref HEAD
echo "linked" > "$CLAUDE_HOME/hooks/link.sh"

expect "scratch: no installed pre-push hook -> WARN, exit 0" 0 "^WARN: no pre-push hook" -- "$SC"
echo "other" > "$TMP/other-hook"
chmod +x "$TMP/other-hook"
ln -s "$TMP/other-hook" "$TMP/scratch-hooks/pre-push"
expect "scratch: a symlink to another hook -> WARN naming its target" 0 "a symlink to $TMP/other-hook) differs from .githooks/pre-push in this working tree" -- "$SC"
cp --remove-destination "$PREPUSH" "$TMP/scratch-hooks/pre-push"
# The run must also succeed: a check that crashed prints no WARN either (XFA-11).
if out="$("$SC" 2>&1)" && [[ "$out" == SYNC:* && "$out" != *WARN* ]]; then
	ok "scratch: a current pre-push hook does not warn"
else
	bad "scratch: a current pre-push hook still warns, or the check failed ($out)"
fi
chmod -x "$TMP/scratch-hooks/pre-push"
expect "scratch: a pre-push hook that is not executable -> WARN" 0 "^WARN: .*not executable" -- "$SC"
ln -sf "$S/.githooks/pre-push" "$TMP/scratch-hooks/pre-push"
expect "scratch: a link to the repo's own .githooks -> WARN" 0 "^WARN: .*not a copy" -- "$SC"
# A copy kept in some other folder named .githooks is a copy (FX-7).
mkdir -p "$TMP/personal/.githooks"
cp "$PREPUSH" "$TMP/personal/.githooks/pre-push"
g config core.hooksPath "$TMP/personal/.githooks"
if out="$("$SC" 2>&1)" && [[ "$out" == SYNC:* && "$out" != *WARN* ]]; then
	ok "scratch: a copy in another .githooks folder does not warn"
else
	bad "scratch: a copy in another .githooks folder warns, or the check failed ($out)"
fi
g config core.hooksPath .githooks
expect "scratch: core.hooksPath set to .githooks -> WARN" 0 "^WARN: .*not a copy" -- "$SC"
g config core.hooksPath "$TMP/scratch-hooks"
# The setup the README describes: no core.hooksPath, an older plain copy in the
# clone's own hooks folder (TA-5). git then names that folder relative to the repo
# root, so the check runs from another folder, where that path leads nowhere. The
# user's global git config is left out because it may set core.hooksPath too.
g config --unset core.hooksPath
mkdir -p "$S/.git/hooks"
{ cat "$PREPUSH"; echo "# older"; } > "$S/.git/hooks/pre-push"
chmod +x "$S/.git/hooks/pre-push"
expect "scratch: an older plain copy in the default folder -> WARN" 0 "^WARN: $S/.git/hooks/pre-push differs from" -- env -C "$TMP" GIT_CONFIG_GLOBAL=/dev/null "$SC"
g config core.hooksPath "$TMP/scratch-hooks"

# --ref must not print SYNC over a file it did not compare. Each case is a commit
# on a throwaway branch, checked by name, so main and the working tree stay as
# they were. commit_as <branch>: commit the edits just made there, then go back.
commit_as() { g checkout -q -b "$1" && g add -A && g commit -q -m "$1" && g checkout -q main; }
echo "drifted" > "$S/harness/hooks/plain.sh"
echo "harness/hooks/plain.sh export-ignore" > "$S/.gitattributes"
commit_as export-ignore
expect "scratch: --ref compares a file marked export-ignore" 1 "^DIFFERS  hooks/plain.sh" -- "$SC" --ref export-ignore

mkdir -p "$S/harness/skills/demo" "$CLAUDE_HOME/skills/demo"
echo "skill" | tee "$S/harness/skills/demo/SKILL.md" > "$CLAUDE_HOME/skills/demo/SKILL.md"
g mv harness/hooks harness/lifecycle
commit_as no-hooks
expect "scratch: a commit with a matching skill but no hooks -> exit 2" 2 "^ERROR: found no hook files" -- "$SC" --ref no-hooks

ln -sf "$CLAUDE_HOME/hooks/plain.sh" "$S/harness/hooks/plain.sh"
commit_as file-link-out
expect "scratch: a hook that links to its deployed copy -> exit 2" 2 "^ERROR: harness/hooks/plain.sh .*not in the repo" -- "$SC" --ref file-link-out

g mv harness/hooks harness/lifecycle
ln -s "$CLAUDE_HOME/hooks" "$S/harness/hooks"
commit_as folder-link-out
expect "scratch: a hooks folder that links to the deployed one -> exit 2" 2 "^ERROR: harness/hooks/.*not in the repo" -- "$SC" --ref folder-link-out

# This one works in the working tree, where install.sh follows it, but not in the
# unpacked commit (XFK-2).
echo "outside" > "$TMP/outside.sh"
ln -s ../../../outside.sh "$S/harness/hooks/beside.sh"
commit_as relative-link-out
expect "scratch: a relative link to a file beside the repo -> exit 2" 2 "^ERROR: harness/hooks/beside.sh .*not in the repo" -- "$SC" --ref relative-link-out

mkdir -p "$S/harness/skills"
ln -s ../../no-such-folder "$S/harness/skills/demo"
commit_as broken-skill
expect "scratch: a broken skill-folder symlink -> exit 2" 2 "^ERROR: harness/skills/demo .*not in the repo" -- "$SC" --ref broken-skill

# Links to things that are never compared must not block a push (FX-3): a folder,
# which install.sh does not install, and a file of a skill that is not deployed.
mkdir -p "$TMP/shared"
ln -s ../../../shared "$S/harness/hooks/fixtures"
commit_as folder-link
expect "scratch: a link to a folder outside the repo is ignored" 0 "^SYNC: all 2 hook and skill files" -- "$SC" --ref folder-link
mkdir -p "$S/harness/skills/absent"
ln -s ../../../../outside.sh "$S/harness/skills/absent/SKILL.md"
commit_as absent-skill-link
expect "scratch: a link in a skill that is not deployed only warns" 0 "^WARN: skills/absent/SKILL.md" -- "$SC" --ref absent-skill-link
mkdir -p "$S/harness/skills/absent"
ln -s no-such-file "$S/harness/skills/absent/SKILL.md"
commit_as absent-skill-broken
expect "scratch: a broken link in a skill that is not deployed -> exit 2" 2 "^ERROR: harness/skills/absent/SKILL.md .*not in the repo" -- "$SC" --ref absent-skill-broken

chmod 000 "$CLAUDE_HOME/hooks/plain.sh"
expect "scratch: an unreadable deployed file -> exit 2, not DIFFERS" 2 "^ERROR: cannot read" -- "$SC"
chmod 644 "$CLAUDE_HOME/hooks/plain.sh"

# Hooks and skills are deployed separately, so one can be missing without the
# other. no-hooks-home has the skill only, edited; empty-home has nothing.
mkdir -p "$S/harness/skills/demo" "$TMP/no-hooks-home/skills/demo"
echo "skill" > "$S/harness/skills/demo/SKILL.md"
echo "edited" > "$TMP/no-hooks-home/skills/demo/SKILL.md"
expect "scratch: without deployed hooks, an edited skill is listed" 0 "^DIFFERS  skills/demo/SKILL.md" -- env CLAUDE_HOME="$TMP/no-hooks-home" "$SC"
expect "scratch: without deployed hooks, an edited skill warns and does not block" 0 "^WARN: 1 of 1 hook and skill files" -- env CLAUDE_HOME="$TMP/no-hooks-home" "$SC"
rm "$TMP/no-hooks-home/skills/demo/SKILL.md" && rmdir "$TMP/no-hooks-home/skills/demo"
expect "scratch: only other skills deployed -> SKIP, exit 0" 0 "^SKIP: none of" -- env CLAUDE_HOME="$TMP/no-hooks-home" "$SC"
rm "$S/harness/skills/demo/SKILL.md"
rm "$TMP/scratch-hooks/pre-push"
expect "scratch: nothing deployed still warns about a missing pre-push hook" 0 "^WARN: no pre-push hook" -- env CLAUDE_HOME="$TMP/empty-home" "$SC"
cp "$PREPUSH" "$TMP/scratch-hooks/pre-push"

# Remotes: origin, backup, and two whose refs sit under origin's prefix. Two, so
# that excluding only the last one listed is caught (TA-1).
# `git remote add` may refuse the nested names, so they are written as config.
for r in origin backup origin/x origin/y; do g config "remote.$r.url" "$TMP/none"; done
g update-ref refs/remotes/origin/main HEAD
# The commit adds a made-up token, assembled here so this file holds no match
# for a secret scanner. Only the remotes named in each case have the commit.
printf 'token = "%s%s"\n' "ghp_" "$(printf 'a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8')" > "$S/lib/leak.txt"
g add -A && g commit -q -m "adds the token"
tip="$(g rev-parse HEAD)"
push_line="refs/heads/new $tip refs/heads/new $zero"
# spush <PATH prefix> [remote] — the hook in the scratch repo, pushing a new branch
# to origin or to the given remote name or path.
spush() { (cd "$S" && PATH="$1$PATH" "$S/.githooks/pre-push" "${2:-origin}" url <<<"$push_line"); }
# in_range <label> <yes|no> [remote] — run the hook with the stub scanner, then ask git
# which commits the range it was given holds, and check whether the tip is one.
in_range() {
	local opts commits got=no
	local -a args
	: > "$STUB_LOG"
	spush "$TMP/bin:" "${3:-origin}" >/dev/null 2>&1
	opts="$(sed -n 's/.*--log-opts=\(.*\) --no-banner.*/\1/p' "$STUB_LOG")"
	# Split at spaces, as gitleaks does, but without the shell expanding the /*.
	read -ra args <<<"$opts"
	# A range git rejects holds no commits either, so it must not pass as "no" (XFA-11).
	if [[ -z "$opts" ]] || ! commits="$(g rev-list "${args[@]}")"; then
		bad "$1 (no usable range: '$opts')"
		return
	fi
	grep -q "$tip" <<<"$commits" && got=yes
	if [[ "$got" == "$2" ]]; then ok "$1"; else bad "$1 (range '$opts', tip in range: $got)"; fi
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
# A fetch setting git cannot parse makes `git remote` fail (XFA-5).
g config remote.backup.fetch "::bad"
in_range "scratch: when git cannot list the remotes, the commit is still scanned" yes
expect "scratch: when git cannot list the remotes, the hook says so" 0 "WARNING: git could not list" -- spush "$TMP/bin:"
g config --unset remote.backup.fetch

# gitleaks splits the range at spaces, so a name that holds one cannot be part of it
# (XFN-5): another remote under origin's name, then a push straight to a path.
g config "remote.origin/my copy.url" "$TMP/none"
in_range "scratch: with a remote named 'origin/my copy', the commit is scanned" yes
expect "scratch: with a remote named 'origin/my copy', the hook says why" 0 "WARNING: .* holds a space" -- spush "$TMP/bin:"
if command -v gitleaks >/dev/null 2>&1; then
	expect "scratch: real gitleaks finds the token despite 'origin/my copy'" 1 "possible secret in refs/heads/new" -- spush ""
	expect "scratch: real gitleaks finds the token in a push to a path with a space" 1 "possible secret in refs/heads/new" -- spush "" "$TMP/my repo"
else
	echo "SKIP  scratch: gitleaks is not installed, so the two real scans with a space were not run"
fi
g config --remove-section "remote.origin/my copy"
in_range "scratch: a push to a path with a space is scanned" yes "$TMP/my repo"
expect "scratch: a push to a path with a space says why" 0 "WARNING: .* holds a space" -- spush "$TMP/bin:" "$TMP/my repo"
# A space in a remote that is not part of the range changes nothing.
g config "remote.my fork.url" "$TMP/none"
if spush "$TMP/bin:" 2>&1 | grep -q WARNING; then
	bad "scratch: an unrelated remote with a space triggers the full scan"
else
	ok "scratch: an unrelated remote with a space does not trigger the full scan"
fi
g config --remove-section "remote.my fork"

# gitleaks exits 0 when the git log it runs fails. A git that fails only for `log`
# shows whether the hook notices, with the real scanner, whose wording it relies on.
if command -v gitleaks >/dev/null 2>&1; then
	mkdir -p "$TMP/badgit"
	cat > "$TMP/badgit/git" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do [[ "\$a" == log ]] && { echo "fatal: made-up failure" >&2; exit 128; }; done
exec "$(command -v git)" "\$@"
STUB
	chmod +x "$TMP/badgit/git"
	expect "scratch: a git failure inside gitleaks blocks as could-not-run" 1 "secret scan could not run" -- spush "$TMP/badgit:"
else
	echo "SKIP  scratch: gitleaks is not installed, so the git failure inside it was not tried"
fi
g update-ref refs/remotes/origin/main "$tip"
in_range "scratch: a commit origin already has is not scanned again" no

# From here on origin has the token commit, so each case below scans only what it adds.
# A clean push must pass the real scanner: every real case above expects a block (HT-7).
g checkout -q -b side && echo "side" > "$S/lib/both.txt" && g add -A && g commit -q -m "side"
g checkout -q main && echo "main" > "$S/lib/both.txt" && g add -A && g commit -q -m "main"
clean="$(g rev-parse HEAD)"
clean_line="refs/heads/clean $clean refs/heads/clean $zero"
# A token typed in while resolving a conflict is in the merge commit only (HT-1).
g merge -q side >/dev/null 2>&1
printf 'token = "%s%s"\n' "ghp_" "$(printf 'z9Y8x7W6v5U4t3S2r1Q0p9O8n7M6l5K4j3I2')" > "$S/lib/both.txt"
g add -A && g commit -q -m "merge side"
merge_line="refs/heads/merged $(g rev-parse HEAD) refs/heads/merged $zero"
if [[ "$(g rev-list --count --merges "$clean..HEAD")" != 1 ]]; then
	bad "control: the token commit is not a merge commit"
fi
if command -v gitleaks >/dev/null 2>&1; then
	push_line="$clean_line"
	expect "scratch: real gitleaks lets a clean new branch through" 0 "^SYNC" -- spush ""
	push_line="$merge_line"
	expect "scratch: real gitleaks finds a token added in a merge commit" 1 "possible secret in refs/heads/merged" -- spush ""
	# A clean ref after a blocked one must not undo the block (HT-7).
	push_line="$merge_line"$'\n'"$clean_line"
	expect "scratch: a blocked ref stays blocked when a clean one follows" 1 "possible secret in refs/heads/merged" -- spush ""
else
	echo "SKIP  scratch: gitleaks is not installed, so the clean, merge and two-ref scans were not run"
fi

# Without gitleaks the push is allowed, with a warning (HT-7). PATH holds links to
# just the programs the two scripts call, so gitleaks is absent wherever it lives.
mkdir -p "$TMP/no-gitleaks"
for tool in bash env git mktemp rm realpath dirname readlink cmp sed cat; do
	ln -s "$(command -v "$tool")" "$TMP/no-gitleaks/$tool"
done
push_line="$clean_line"
without_gitleaks() { (cd "$S" && PATH="$TMP/no-gitleaks" "$S/.githooks/pre-push" origin url <<<"$push_line"); }
expect "scratch: without gitleaks the push is allowed with a warning" 0 "WARNING: gitleaks is not installed" -- without_gitleaks

# A tag that names a file or folder holds no commit for git log to list (HT-2).
for object in "$(g rev-parse HEAD:lib/both.txt)" "$(g rev-parse HEAD:lib)"; do
	push_line="refs/tags/cfg $object refs/tags/cfg $zero"
	expect "scratch: a tag on a $(g cat-file -t "$object") blocks as not scannable" 1 "refs/tags/cfg does not point at a commit" -- spush "$TMP/bin:"
done
g tag -a -m "a release" v1 "$clean"
push_line="refs/tags/v1 $(g rev-parse v1) refs/tags/v1 $zero"
expect "scratch: an annotated tag on a commit is allowed" 0 "" -- spush "$TMP/bin:"

# git passes the local ref as typed, so it can hold spaces (HT-3).
push_line="HEAD@{1 day ago} $clean refs/heads/new $zero"
: > "$STUB_LOG"
expect "scratch: a source ref with spaces is still drift-checked" 0 "^SYNC: .*at $clean" -- spush "$TMP/bin:"
if grep -q -- "--log-opts=$clean --not .*--remotes=origin " "$STUB_LOG"; then
	ok "scratch: a source ref with spaces is scanned at its own commit"
else
	bad "scratch: a source ref with spaces gives the wrong range: $(cat "$STUB_LOG")"
fi

# A checkout older than check-sync.sh blocks only the pushes that need it (HT-5).
mv "$SC" "$TMP/check-sync.moved"
push_line="(delete) $zero refs/heads/old $clean"
expect "scratch: a deletion needs no check-sync.sh" 0 "" -- spush "$TMP/bin:"
push_line="refs/tags/v1 $clean refs/tags/v1 $zero"
expect "scratch: a tag needs no check-sync.sh" 0 "" -- spush "$TMP/bin:"
push_line="$clean_line"
expect "scratch: a branch without check-sync.sh is blocked" 1 "is missing or not executable" -- spush "$TMP/bin:"
mv "$TMP/check-sync.moved" "$SC"

# A push straight to a URL has the URL as its remote name, and it can hold a
# token. No message may print it (HT-6). The second one also holds a space.
for url in "https://someone:made-up-word@example.invalid/r" "https://someone:made-up-word@example.invalid/my r"; do
	out="$(STUB_EXIT=42 spush "$TMP/bin:" "$url" 2>&1)"; code=$?
	if [[ $code -eq 1 && "$out" == *"possible secret"* && "$out" != *made-up-word* ]]; then
		ok "scratch: a blocked push does not print the remote's URL (${url##*/})"
	else
		bad "scratch: a blocked push prints the remote's URL, or did not block (exit $code; output: $out)"
	fi
done

# A machine with its own hooks folder and none of this repo's hooks (HT-4).
mkdir -p "$TMP/other-home/hooks" && echo "mine" > "$TMP/other-home/hooks/unrelated.sh"
expect "scratch: a hooks folder with only other hooks warns and does not block" 0 "^WARN: 2 of 2 hook and skill files" -- env CLAUDE_HOME="$TMP/other-home" "$SC"
echo "plain" > "$TMP/other-home/hooks/plain.sh"
expect "scratch: one of this repo's hooks deployed, the other missing -> exit 1" 1 "^MISSING  hooks/link.sh" -- env CLAUDE_HOME="$TMP/other-home" "$SC"

echo
echo "RESULT: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
