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

# substitute_paths <file> — print <file> to stdout with every origin path
# rewritten to this machine's path. Receives a path to a repo copy; returns
# the text that install.sh would write to the deployed location.
# Order matters: the longest paths go first so substring matches don't
# clobber each other. AUDIT_STATE_DIR shares a prefix with $HOME but not
# with the others, and SRC_CLAUDE_HOME / SRC_WORKSPACE_BASE share the
# /home/dustin/ prefix but are distinct.
substitute_paths() {
	sed \
		-e "s|$SRC_AUDIT_STATE_DIR|$AUDIT_STATE_DIR|g" \
		-e "s|$SRC_WORKSPACE_BASE|$WORKSPACE_BASE|g" \
		-e "s|$SRC_CLAUDE_HOME|$CLAUDE_HOME|g" \
		"$1"
}
