#!/usr/bin/env bash
# harness/check-sync.sh — report harness files whose deployed copy differs.
#
# What it does: for every file install.sh installs (those directly under
# harness/hooks/ and inside each harness/skills/ folder), rewrite its origin
# paths exactly as install.sh would (substitute_paths from paths.sh) and compare
# the result byte for byte with the deployed copy under $CLAUDE_HOME. Prints
# one line per file that differs or is not deployed, then a summary line. Also
# warns when this clone's copied pre-push hook is missing or out of date.
#
# Receives: optionally `--ref <commit>`. Without it the files are read from the
# working tree; with it they are read from that commit (git archive),
# which is what .githooks/pre-push uses so it checks the commit being PUSHED,
# not whatever happens to be in the working tree (QA 2026-12-09 CR-1/XFA-1:
# a synced but uncommitted tree let a drifted commit through). Honors
# CLAUDE_HOME / WORKSPACE_BASE / AUDIT_STATE_DIR like install.sh does.
# Returns (exit code): 0 = every file in sync, or SKIP (no deployed hooks on
# this machine); 1 = at least one file differs or is missing; 2 = the check
# could not run (bad argument, unreadable commit, a path paths.sh refuses, or
# zero files found, which would otherwise read as a vacuous "all in sync").
#
# Why byte comparison: a line-count comparison missed real drift during the
# 2026-12-08 review (memory-save-gate.sh had equal line counts in both copies
# and still differed on one line). Why the path rewrite first: the repo keeps
# the origin machine's paths, so a plain cmp would flag every file on any
# other machine.
#
# Not covered: harness/hooks/tests/ and harness/prompts/ (install.sh installs
# neither), and hooks or skills deployed on this machine that the repo does not
# ship (most of those are private and unrelated, so they cannot be treated as
# drift). Direction is reported, not decided: when a
# file differs, look at both copies before copying either way.
#
# Alarm budget (workspace rule): output classes SYNC / DIFFERS / MISSING /
# WARN / SKIP / ERROR. A WARN repeats on every run until resolved and never
# changes the exit code. Run from .githooks/pre-push, a difference blocks the
# push every time until the copies match (re-surfaces until resolved); `git push
# --no-verify` is the deliberate override.

set -euo pipefail

HARNESS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$HARNESS_DIR/.." && pwd)"
# shellcheck source=SCRIPTDIR/paths.sh
source "$HARNESS_DIR/paths.sh"

ref=""
if [[ $# -gt 0 ]]; then
	if [[ $# -eq 2 && "$1" == "--ref" && -n "$2" ]]; then
		ref="$2"
	else
		echo "ERROR: usage: check-sync.sh [--ref <commit>]" >&2
		exit 2
	fi
fi

DEPLOYED_DIR="$CLAUDE_HOME/hooks"
if [[ ! -d "$DEPLOYED_DIR" ]]; then
	echo "SKIP: no deployed hooks at $DEPLOYED_DIR (nothing to compare on this machine)"
	exit 0
fi

# The harness/ folder to compare: this clone's working tree, or with --ref the
# commit unpacked into a temporary folder. Unpacking (rather than listing the
# commit with git ls-tree) lets both modes walk the files with the same globs
# install.sh uses, so they agree on dotfiles (never installed) and on symlinks
# (the content they point to is installed); ls-tree got both wrong (WC-5).
# A link that points outside the repo resolves against this machine, or, if it
# is a relative one, is skipped here as a dangling link.
src_dir="$HARNESS_DIR"
if [[ -n "$ref" ]]; then
	if ! git -C "$REPO_ROOT" rev-parse --verify --quiet "$ref^{commit}" >/dev/null; then
		echo "ERROR: cannot read commit '$ref' in $REPO_ROOT" >&2
		exit 2
	fi
	unpacked="$(mktemp -d)" || exit 2
	trap 'rm -rf "$unpacked"' EXIT
	git -C "$REPO_ROOT" archive --format=tar "$ref" | tar -x -C "$unpacked" ||
		{ echo "ERROR: could not unpack commit '$ref'" >&2; exit 2; }
	src_dir="$unpacked/harness"
fi
# Refuse up front if paths.sh rejects a configured path, so that failure is an
# ERROR (exit 2), not a DIFFERS line for every file.
substitute_paths - </dev/null >/dev/null || exit 2

# Warn when the pre-push hook installed in this clone is absent or is not the
# current .githooks/pre-push: it is a hand-made copy, so nothing else notices
# (FX-1). A warning only, since the hook says nothing about the files compared
# below. git names the hooks folder (a linked worktree shares its main clone's)
# relative to the repo root unless it lies elsewhere. Outside a git clone there
# is no hook to check.
if hook="$(git -C "$REPO_ROOT" rev-parse --git-path hooks/pre-push 2>/dev/null)"; then
	[[ "$hook" == /* ]] || hook="$REPO_ROOT/$hook"
	if [[ ! -f "$hook" ]]; then
		echo "WARN: no pre-push hook at $hook, so pushes from this clone are not checked (install: harness/README.md, Updating the harness)."
	elif ! cmp -s "$REPO_ROOT/.githooks/pre-push" "$hook"; then
		# Name a symlink's target: a plain cp would overwrite that file instead.
		link=""
		[[ -L "$hook" ]] && link=" (a symlink to $(readlink "$hook"))"
		echo "WARN: $hook$link is not the current .githooks/pre-push (install: harness/README.md, Updating the harness)."
	fi
fi

checked=0
drifted=0
# Bounded by the number of files in the two folders (small, fixed directories).
# The globs are install.sh's: files directly under hooks/, and files directly
# inside each skill folder.
for src in "$src_dir"/hooks/* "$src_dir"/skills/*/*; do
	[[ -f "$src" ]] || continue
	name="${src#"$src_dir/"}"
	target="$CLAUDE_HOME/$name"
	# A skill whose whole folder is absent was left out or removed on this
	# machine, which breaks nothing (skills load one by one, unlike the hooks
	# settings.json names), so it is reported but does not count as drift.
	if [[ "$name" == skills/* && ! -d "${target%/*}" ]]; then
		echo "WARN: $name is in the repo, but that skill is not deployed on this machine."
		continue
	fi
	checked=$((checked + 1))
	if [[ ! -f "$target" ]]; then
		echo "MISSING  $name (in the repo, not deployed at $target)"
		drifted=$((drifted + 1))
	elif ! substitute_paths "$src" | cmp -s - "$target"; then
		echo "DIFFERS  $name (repo copy${ref:+ at $ref} vs $target)"
		drifted=$((drifted + 1))
	fi
done

if [[ $checked -eq 0 ]]; then
	echo "ERROR: found no files under harness/hooks or harness/skills${ref:+ at $ref}" >&2
	exit 2
fi
if [[ $drifted -gt 0 ]]; then
	echo "check-sync: $drifted of $checked harness files differ from the deployed copies${ref:+ (at $ref)}."
	exit 1
fi
echo "SYNC: all $checked harness files match the deployed copies${ref:+ (at $ref)}."
exit 0
