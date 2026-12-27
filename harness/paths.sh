# shellcheck shell=bash
# harness/paths.sh — the path mapping shared by install.sh and check-sync.sh.
#
# Sourced, not run. It defines where this machine keeps its Claude Code files
# (CLAUDE_HOME and friends, overridable from the environment) and where the
# ORIGIN machine kept them when the repo copies were taken (SRC_*), plus the
# one function that rewrites an origin path into a local one.
#
# Why a shared file: install.sh rewrites the origin paths when it installs a
# hook, and check-sync.sh must apply the exact same rewrite before comparing a
# repo copy with a deployed copy. Two hand-kept copies of the mapping could
# drift apart, and a check-sync that rewrote differently from install.sh would
# report drift that install.sh would never produce (or miss drift it would).

CLAUDE_HOME="${CLAUDE_HOME:-$HOME/.claude}"
WORKSPACE_BASE="${WORKSPACE_BASE:-$HOME/Claude}"
AUDIT_STATE_DIR="${AUDIT_STATE_DIR:-$HOME/.local/state/claude-memory-audit}"

# These were hardcoded into the hook scripts on the original installation.
# The installer rewrites occurrences of these in the copies before placing
# them under $CLAUDE_HOME/hooks/. The source files in harness/hooks/ are kept
# verbatim so they remain a faithful record of what's deployed.
SRC_CLAUDE_HOME="/home/dustin/.claude"
SRC_WORKSPACE_BASE="/home/dustin/Claude"
SRC_AUDIT_STATE_DIR="/home/dustin/.local/state/claude-memory-audit"

# _sed_replacement <text> — print <text> escaped for the replacement side of a
# sed s|||g expression. In a replacement, \ and & are special (& inserts the
# matched text) and | is this script's delimiter, so each gets a backslash.
# A newline cannot be escaped this way and would let the value add sed
# commands, so it is refused (returns 1). Receives one env-supplied path.
# Why (QA 2026-12-09 SA-5/XFK-5): a legal path containing & silently inserted
# the origin path, and check-sync applied the same wrong rewrite, so it
# reported SYNC over a mis-installed path.
_sed_replacement() {
	if [[ "$1" == *$'\n'* ]]; then
		echo "paths.sh: refusing a path that contains a newline" >&2
		return 1
	fi
	printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'
}

# substitute_paths [file] — print [file] (or stdin when no file is given) with
# every origin path rewritten to this machine's path. Receives a repo copy;
# returns the text that install.sh would write to the deployed location.
# Returns non-zero if a configured path cannot be used (see _sed_replacement).
# Order matters: the longest paths go first so substring matches don't
# clobber each other. The dots in the origin paths become [.], because a bare
# dot in a sed pattern matches any character ("/home/dustin/xclaude" would be
# rewritten too, WC-8); [.] rather than \. avoids bash's own backslash rules.
# AUDIT_STATE_DIR shares a prefix with $HOME but not
# with the others, and SRC_CLAUDE_HOME / SRC_WORKSPACE_BASE share the
# /home/dustin/ prefix but are distinct.
substitute_paths() {
	local audit workspace home
	audit="$(_sed_replacement "$AUDIT_STATE_DIR")" || return 1
	workspace="$(_sed_replacement "$WORKSPACE_BASE")" || return 1
	home="$(_sed_replacement "$CLAUDE_HOME")" || return 1
	sed \
		-e "s|${SRC_AUDIT_STATE_DIR//./[.]}|$audit|g" \
		-e "s|${SRC_WORKSPACE_BASE//./[.]}|$workspace|g" \
		-e "s|${SRC_CLAUDE_HOME//./[.]}|$home|g" \
		"$@"
}
