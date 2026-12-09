#!/usr/bin/env bash
# harness/check-sync.sh — report harness hooks whose deployed copy differs.
#
# What it does: for every file directly under harness/hooks/ (the files
# install.sh installs), rewrite its origin paths exactly as install.sh would
# (substitute_paths from paths.sh) and compare the result byte for byte with
# the deployed copy in $CLAUDE_HOME/hooks/. Prints one line per file that
# differs or is not deployed, then a summary line.
#
# Receives: no arguments. Honors CLAUDE_HOME / WORKSPACE_BASE / AUDIT_STATE_DIR
# like install.sh does.
# Returns (exit code): 0 = every hook in sync, or SKIP (no deployed hooks on
# this machine); 1 = at least one hook differs or is missing.
#
# Why byte comparison: a line-count comparison missed real drift during the
# 2026-12-08 review (memory-save-gate.sh had equal line counts in both copies
# and still differed on one line). Why the path rewrite first: the repo keeps
# the origin machine's paths, so a plain cmp would flag every file on any
# other machine.
#
# Not covered: harness/hooks/tests/ (install.sh does not install it), skills
# and prompts outside harness/hooks/, and hooks deployed on this machine that
# the repo does not ship. Direction is reported, not decided: when a file
# differs, look at both copies before copying either way.
#
# Alarm budget (workspace rule): output classes SYNC / DIFFERS / MISSING /
# SKIP. Run from .githooks/pre-push, a difference blocks the push every time
# until the copies match (re-surfaces until resolved); `git push --no-verify`
# is the deliberate override.

set -euo pipefail

HARNESS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=SCRIPTDIR/paths.sh
source "$HARNESS_DIR/paths.sh"

DEPLOYED_DIR="$CLAUDE_HOME/hooks"
if [[ ! -d "$DEPLOYED_DIR" ]]; then
	echo "SKIP: no deployed hooks at $DEPLOYED_DIR (nothing to compare on this machine)"
	exit 0
fi

checked=0
drifted=0
# Bounded by the number of files in harness/hooks/ (a fixed, small directory).
for src in "$HARNESS_DIR"/hooks/*; do
	[[ -f "$src" ]] || continue   # skips tests/ and __pycache__/, as install.sh does
	name="$(basename "$src")"
	target="$DEPLOYED_DIR/$name"
	checked=$((checked + 1))
	if [[ ! -f "$target" ]]; then
		echo "MISSING  $name (in the repo, not deployed at $target)"
		drifted=$((drifted + 1))
	elif ! substitute_paths "$src" | cmp -s - "$target"; then
		echo "DIFFERS  $name (repo copy vs $target)"
		drifted=$((drifted + 1))
	fi
done

if [[ $drifted -gt 0 ]]; then
	echo "check-sync: $drifted of $checked hook files differ from the deployed copies."
	exit 1
fi
echo "SYNC: all $checked hook files match the deployed copies."
exit 0
