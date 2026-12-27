#!/bin/bash
# Runs the unattended memory-save agent with only the tools it needs, and judges
# afterwards whether the run really did its work.
#
# Args:   MODE, "read" (session end) or "write" (before compaction: the agent
#         also writes its briefing files). SESSION_ID, used in "write" mode for
#         the names of the files it may create. EXCERPT, the raw transcript
#         excerpt (.jsonl); a readable copy is written beside it as .txt, and
#         that .txt is the path the prompt must name. WORK ("write" mode,
#         optional), an empty private folder for the agent's files, which the
#         caller collects; without it a throwaway one is made here (replays:
#         their files are of no use once the compaction has happened).
# Stdin:  the prompt. @@WORKDIR@@ in it is replaced by the private folder.
# Stdout: the check's verdict and the agent's closing text (claude's own error first).
# Exit:   claude's own code when that is not 0; 3 when the run could not be
#         prepared; 4 when claude ended normally but check-save-run.py found a
#         fault. The callers log anything but 0 as a FAIL and their replay job
#         retries.
#
# Called by sessionend-save.sh, pre-compact-agent.sh and the replay jobs both of
# them write, so the limits are stated once. claude stays in this process group,
# which `timeout` signals as a whole, so the callers' timeouts still reach it.
#
# WHY (security audit 2026-12-24, SEC-M1): this agent reads raw transcripts,
# which hold text from web pages, with nobody watching. It used to run in
# bypassPermissions with every tool and every MCP server.
#  --tools            the built-in tools that exist at all; no Bash, no web.
#  --strict-mcp-config + --mcp-config   only the memory server. Its entry is taken
#      from ~/.claude.json at run time, because a second copy of the embedding
#      settings could drift and spoil vector search without an error.
#  dontAsk            whatever is not allowed is refused and the run goes on.
#  --disallowedTools  settings.json allows deletes, and edits under ~/Claude and
#      /tmp/claude, for normal sessions; a deny wins over those. /tmp/claude holds
#      scripts and briefings that other sessions run or read (review HL-01), hence
#      the private folder in /var/tmp. The artifacts server is built in and loads
#      even with --strict-mcp-config. The two login files need no reader here.
# The memory tools are the ones the save runs of December 2026 called.
# ENABLE_TOOL_SEARCH=false: with tool search, MCP tools are listed by name only until
# the ToolSearch tool loads them. claude 2.1.358 loads them in full anyway while
# --tools leaves ToolSearch out; this setting makes sure of it. An agent that sees no
# memory tool saves nothing and ends normally, and check-save-run.py could not tell
# that from "nothing worth saving".
# Not set: CLAUDE_CODE_DISABLE_ATTACHMENTS=1. Claude Code attaches a file named as
# @/path in the prompt, past the Read rules, but this prompt holds no outside text:
# the template, a path, the folder and the session id. The variable would also hide
# the names of tools that are still to be loaded, the silent failure described above.
set -uo pipefail

MODE="${1:-read}"
SESSION_ID="${2:-unset}"
EXCERPT="${3:-}"
WORK="${4:-}"
HOOKS="$HOME/.claude/hooks"
LOGFILE="$HOOKS/hook-execution.log"

log() {
    echo "$(date -u '+%Y-%m-%d %H:%M:%S UTC') | SaveAgent | $1 (session=${SESSION_ID})" >> "$LOGFILE"
}

MCP=$(jq -ce '{mcpServers: {memory: (.mcpServers.memory | select(.command))}}' "$HOME/.claude.json" 2>/dev/null) || {
    # stdout, because the callers log the head of stdout.
    echo "save-agent-claude.sh: no usable memory server entry in ~/.claude.json"
    exit 3
}

# Read answers an empty file with a warning, not an error, so the run would count as
# "read it, nothing worth saving" and the replay job would be deleted (review HM-02).
if [ ! -s "$EXCERPT" ]; then
    echo "save-agent-claude.sh: the transcript excerpt is empty or missing: $EXCERPT"
    exit 3
fi

# Without Bash the agent cannot search a multi-megabyte JSONL file, so give it text.
# If that fails, give it the newest part of the raw excerpt, as much as the text would
# be, in lines short enough for Read: an uncut one can have 30 MB, too much to read in
# time. check-save-run.py reports a fault when the agent could not open it.
READABLE="${EXCERPT%.jsonl}.txt"
if CONDENSED=$(python3 "$HOOKS/condense-transcript.py" "$EXCERPT" "$READABLE" 2>&1); then
    log "$CONDENSED"
else
    tail -c 400000 "$EXCERPT" | fold -w 1500 > "$READABLE" || { echo "save-agent-claude.sh: cannot write $READABLE"; exit 3; }
    log "WARN: excerpt could not be made readable, the agent gets the raw file: $(tail -n 1 <<< "$CONDENSED")"
    CONDENSED=""
fi

MEMORY_TOOLS="search_nodes open_nodes add_observations supersede_observations \
create_entities create_relations set_observation_metadata invalidate_relations"
TOOLS="Read"
ALLOW="Read"
for t in $MEMORY_TOOLS; do
    ALLOW+=",mcp__memory__$t"
done
DENY="mcp__memory__delete_*,mcp__memory__*_prospective_trigger*,mcp__claude-artifacts__*"
DENY+=",Edit(//home/**),Edit(//tmp/**),Read(~/.claude.json*),Read(~/.claude/.credentials.json)"
OWN_WORK=""
if [ "$MODE" = "write" ] && [ -z "$WORK" ]; then
    # The rows matter more than the briefing files: without a folder, save them anyway
    # and give the agent no way to write files (review HM-08).
    if WORK=$(mktemp -d /var/tmp/claude-save-XXXXXXXX); then
        OWN_WORK="$WORK"
    else
        MODE="read"
        log "WARN: no private folder in /var/tmp, saving without the briefing files"
    fi
fi
if [ "$MODE" = "write" ]; then
    # Edit(path) rules also cover the Write tool; a Write(path) rule matches nothing.
    TOOLS="Read,Write,Edit"
    ALLOW+=",Edit(/$WORK/compact-*-${SESSION_ID}.*)"   # "/" + absolute path = "//..."
fi

STREAM="${EXCERPT%.jsonl}.stream"
# Runs on every exit, a TERM from `timeout` included. Only a KILL leaves the files.
cleanup() {
    rm -f "$STREAM" "$STREAM.gate"
    if [ -n "$OWN_WORK" ]; then
        rm -f "$OWN_WORK"/compact-*
        rmdir "$OWN_WORK" 2>/dev/null
    fi
}
trap cleanup EXIT
# `timeout` sends TERM to the whole group. Without this trap the launcher died at once,
# `timeout` ended with it, and its KILL never came for a claude that ignores TERM
# (review HM-07). With it, bash first waits for claude, then says how far the run got.
on_term() {
    log "WARN: stopped by TERM: $(python3 "$HOOKS/check-save-run.py" "$STREAM" "$READABLE" "$MEMORY_TOOLS" 2>&1 | head -n 1)"
    exit 143
}
trap on_term TERM

# The prompts used to have the agent run `date`. Added here, not in the callers,
# because a replay runs hours after its prompt was stored.
PROMPT="$(cat)"
PROMPT="${PROMPT//@@WORKDIR@@/"$WORK"}

CURRENT TIME: $(date -u +'%Y-%m-%d %H:%M UTC'), which is $(date +'%Y-%m-%d %H:%M %Z (UTC%z)') local time."

# The gate: a hook that holds back every save, and the end of the run, until the agent has
# read all of the text it was given (see gate in check-save-run.py). The prompts asked for that
# all along; half of the saves before a compaction stopped after a few pages.
# It lets go after GATE_SECONDS: the callers stop this script after 300 or 420 seconds,
# and reading takes 45 to 95. "test -r" first, because python3 itself exits 2 when it
# cannot open a script, and 2 means "hold". A killed attempt leaves its count behind, and
# a replay uses the same names.
GATE_SECONDS=200
rm -f "$STREAM.gate"
GATE=$(jq -nc --arg c "$(printf 'test -r %q && python3 %q --gate %q %q %q' "$HOOKS/check-save-run.py" "$HOOKS/check-save-run.py" \
        "$STREAM" "$READABLE" "$(($(date +%s) + GATE_SECONDS))")" \
    '[{type: "command", command: $c, timeout: 30}] as $h
     | {hooks: {PreToolUse: [{matcher: "Write|Edit|mcp__memory__(add|supersede|create|set|invalidate)_.*", hooks: $h}],
                Stop: [{hooks: $h}]}}')

export CLAUDE_LIFECYCLE_AGENT=1 ENABLE_TOOL_SEARCH=false
claude -p \
    --settings "$GATE" \
    --permission-mode dontAsk \
    --tools "$TOOLS" \
    --allowedTools "$ALLOW" \
    --disallowedTools "$DENY" \
    --strict-mcp-config --mcp-config "$MCP" \
    --model sonnet \
    --no-session-persistence \
    --output-format stream-json --verbose \
    <<< "$PROMPT" > "$STREAM"
RC=$?

# Exit 0 only says that the conversation ended normally: it also comes back when the
# memory server never started or every save was refused (review HL-02).
SUMMARY=$(python3 "$HOOKS/check-save-run.py" "$STREAM" "$READABLE" "$MEMORY_TOOLS")
CHECK_RC=$?
if [ "$RC" -ne 0 ]; then
    # claude's own message first: the callers log only the first 300 characters.
    tail -n +2 <<< "$SUMMARY"
    head -n 1 <<< "$SUMMARY"
    exit "$RC"
fi
printf '%s\n' "$SUMMARY"
if [ "$CHECK_RC" -ne 0 ]; then
    exit 4
fi
log "$(head -n 1 <<< "$SUMMARY")"
# For pre-compact-agent.sh: no message was left out of the text, and all of it was read.
if [[ "$CONDENSED" == INFO:* && "$SUMMARY" == INFO:* ]]; then
    echo "COMPLETE"
fi
