#!/usr/bin/env bash
# harness/tests/test-check-sync.sh — falsifying tests for harness/check-sync.sh.
#
# Builds a fake deployment in a throwaway directory (mktemp -d) by writing each
# harness hook through substitute_paths() (the same rewrite install.sh uses),
# then checks that check-sync.sh reports SYNC for it and catches each kind of
# drift. It never runs install.sh and never touches the real ~/.claude: every
# case points CLAUDE_HOME at the temp directory, and a guard below refuses to
# run if that ever resolves to the real one.
#
# Cases: SKIP (no deployed dir), SYNC under a rewritten path (proves the
# rewrite is applied before comparing), DIFFERS (one edited file), MISSING
# (one removed file), and a control showing the rewritten deployment really
# differs from the raw repo copy (so case 2 cannot pass vacuously).
#
# Usage: bash harness/tests/test-check-sync.sh   (exit 0 = all pass)

set -uo pipefail

HARNESS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHECK="$HARNESS_DIR/check-sync.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

export CLAUDE_HOME="$TMP/claude" WORKSPACE_BASE="$TMP/ws" AUDIT_STATE_DIR="$TMP/audit"
if [[ "$(realpath -m "$CLAUDE_HOME")" == "$(realpath -m "$HOME/.claude")" ]]; then
	echo "REFUSING: CLAUDE_HOME resolves to the real ~/.claude"
	exit 2
fi

pass=0
fail=0
# expect <label> <wanted exit> <grep pattern the output must contain>
expect() {
	local label="$1" want="$2" pattern="$3" out code
	out="$("$CHECK" 2>&1)"; code=$?
	if [[ $code -eq $want ]] && grep -q -- "$pattern" <<<"$out"; then
		echo "PASS  $label"; pass=$((pass + 1))
	else
		echo "FAIL  $label (exit $code, wanted $want; output: $out)"; fail=$((fail + 1))
	fi
}

expect "no deployed dir -> SKIP, exit 0" 0 "^SKIP:"

# Fake deployment, written exactly as install.sh would write it.
# shellcheck source=SCRIPTDIR/../paths.sh
source "$HARNESS_DIR/paths.sh"
mkdir -p "$CLAUDE_HOME/hooks"
for src in "$HARNESS_DIR"/hooks/*; do
	[[ -f "$src" ]] || continue
	substitute_paths "$src" > "$CLAUDE_HOME/hooks/$(basename "$src")"
done

# Control: the rewrite must actually change at least one file, or the SYNC
# case below would pass even if check-sync skipped the rewrite.
changed=0
for src in "$HARNESS_DIR"/hooks/*; do
	[[ -f "$src" ]] || continue
	cmp -s "$src" "$CLAUDE_HOME/hooks/$(basename "$src")" || changed=$((changed + 1))
done
if [[ $changed -gt 0 ]]; then
	echo "PASS  control: the path rewrite changed $changed deployed file(s)"; pass=$((pass + 1))
else
	echo "FAIL  control: the path rewrite changed nothing, so the SYNC case is vacuous"; fail=$((fail + 1))
fi

expect "rewritten deployment -> SYNC, exit 0" 0 "^SYNC:"

echo "# local edit" >> "$CLAUDE_HOME/hooks/memory-save-gate.sh"
expect "edited deployed file -> DIFFERS, exit 1" 1 "^DIFFERS  memory-save-gate.sh"

rm "$CLAUDE_HOME/hooks/resume_gap.py"
expect "removed deployed file -> MISSING, exit 1" 1 "^MISSING  resume_gap.py"

echo
echo "RESULT: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
