#!/usr/bin/env bash
# harness/check-sync.sh — report harness hooks whose deployed copy differs.
#
# What it does: for every file directly under harness/hooks/ (the hook files
# install.sh installs; its skills are not checked), rewrite its origin paths
# exactly as install.sh would (substitute_paths from paths.sh) and compare the
# result byte for byte with the deployed copy in $CLAUDE_HOME/hooks/. Prints
# one line per file that differs or is not deployed, then a summary line.
#
# Receives: optionally `--ref <commit>`. Without it the files are read from the
# working tree; with it they are read from that commit (git ls-tree / git show),
# which is what .githooks/pre-push uses so it checks the commit being PUSHED,
# not whatever happens to be in the working tree (QA 2026-12-09 CR-1/XFA-1:
# a synced but uncommitted tree let a drifted commit through). Honors
# CLAUDE_HOME / WORKSPACE_BASE / AUDIT_STATE_DIR like install.sh does.
# Returns (exit code): 0 = every hook in sync, or SKIP (no deployed hooks on
# this machine); 1 = at least one hook differs or is missing; 2 = the check
# could not run (bad argument, unreadable commit, a path paths.sh refuses, or
# zero hook files found, which would otherwise read as a vacuous "all in sync").
#
# Why byte comparison: a line-count comparison missed real drift during the
# 2026-12-08 review (memory-save-gate.sh had equal line counts in both copies
# and still differed on one line). Why the path rewrite first: the repo keeps
# the origin machine's paths, so a plain cmp would flag every file on any
# other machine.
#
# Not covered: harness/hooks/tests/ (install.sh does not install it), skills
# and prompts outside harness/hooks/, and hooks deployed on this machine that
# the repo does not ship (most deployed hooks are private and unrelated, so
# they cannot be treated as drift). Direction is reported, not decided: when a
# file differs, look at both copies before copying either way.
#
# Alarm budget (workspace rule): output classes SYNC / DIFFERS / MISSING /
# SKIP / ERROR. Run from .githooks/pre-push, a difference blocks the push every
# time until the copies match (re-surfaces until resolved); `git push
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

# list_hooks — print the hook file names to check, one per line: the regular
# files directly under harness/hooks/ in the working tree, or in commit $ref.
list_hooks() {
	if [[ -z "$ref" ]]; then
		local src
		for src in "$HARNESS_DIR"/hooks/*; do
			[[ -f "$src" ]] && basename "$src"
		done
		return 0
	fi
	# Regular files only ("100644 blob <sha>\t<name>", or 100755 if executable):
	# tree entries such as tests/ and __pycache__/ are skipped, as install.sh
	# skips directories, and so are symlinks (mode 120000), whose blob is the
	# link target rather than the content install.sh would copy (FX-5).
	# core.quotePath=false keeps non-ASCII names unquoted.
	git -C "$REPO_ROOT" -c core.quotePath=false ls-tree "$ref" harness/hooks/ |
		awk -F'\t' '$1 ~ /^100(644|755) blob / {n=$2; sub(/^harness\/hooks\//, "", n); print n}'
}

# repo_copy <name> — print the repo's copy of one hook (working tree or $ref).
repo_copy() {
	if [[ -z "$ref" ]]; then
		cat "$HARNESS_DIR/hooks/$1"
	else
		git -C "$REPO_ROOT" show "$ref:harness/hooks/$1"
	fi
}

if [[ -n "$ref" ]] && ! git -C "$REPO_ROOT" rev-parse --verify --quiet "$ref^{commit}" >/dev/null; then
	echo "ERROR: cannot read commit '$ref' in $REPO_ROOT" >&2
	exit 2
fi
names="$(list_hooks)" || { echo "ERROR: could not list hook files" >&2; exit 2; }
# Refuse up front if paths.sh rejects a configured path, so that failure is an
# ERROR (exit 2), not a DIFFERS line for every file.
substitute_paths - </dev/null >/dev/null || exit 2

checked=0
drifted=0
# Bounded by the number of files in harness/hooks/ (a fixed, small directory).
while IFS= read -r name; do
	[[ -n "$name" ]] || continue
	target="$DEPLOYED_DIR/$name"
	checked=$((checked + 1))
	if [[ ! -f "$target" ]]; then
		echo "MISSING  $name (in the repo, not deployed at $target)"
		drifted=$((drifted + 1))
	elif ! repo_copy "$name" | substitute_paths - | cmp -s - "$target"; then
		echo "DIFFERS  $name (repo copy${ref:+ at $ref} vs $target)"
		drifted=$((drifted + 1))
	fi
done <<<"$names"

if [[ $checked -eq 0 ]]; then
	echo "ERROR: found no hook files under harness/hooks${ref:+ at $ref}" >&2
	exit 2
fi
if [[ $drifted -gt 0 ]]; then
	echo "check-sync: $drifted of $checked hook files differ from the deployed copies${ref:+ (at $ref)}."
	exit 1
fi
echo "SYNC: all $checked hook files match the deployed copies${ref:+ (at $ref)}."
exit 0
