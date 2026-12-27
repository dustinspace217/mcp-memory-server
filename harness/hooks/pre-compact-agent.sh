#!/bin/bash
# PreCompact hook — saves context to MCP before compaction, writes briefing for PostCompact.
#
# Reads hook input JSON from stdin. Extracts transcript_path, cwd, session_id, trigger.
# Extracts transcript lines since the last compact_boundary (not the full history).
# Spawns claude -p which: saves to MCP, checks sycophancy, writes briefing + instructions.
#
# CRITICAL: claude -p's stdout is redirected to a log file (NOT to this script's stdout).
# Only the contents of the instructions file go to stdout → becomes newCustomInstructions,
# which influences what the compaction model preserves in the summary.
#
# Timeout governed by settings.json (480s); internal claude -p timeout is
# INTERNAL_TIMEOUT below (single source — log lines derive from it).
# Logs success/failure to ~/.claude/hooks/hook-execution.log.

set -uo pipefail

LOGFILE="$HOME/.claude/hooks/hook-execution.log"
mkdir -p /tmp/claude

log() {
    # session= is appended centrally so every line is correlatable to a session —
    # the June 2026 failure forensics required matching /tmp filenames because
    # these log lines carried no session id. SESSION_ID is parsed before the
    # first log call; the :-unset fallback covers any future early call.
    echo "$(date -u '+%Y-%m-%d %H:%M:%S UTC') | PreCompact | $1 (session=${SESSION_ID:-unset})" >> "$LOGFILE"
}

# Recursion guard: this script spawns claude -p; if that child ever compacts
# or otherwise fires lifecycle hooks, we must not spawn grandchildren. The
# spawn site below sets CLAUDE_LIFECYCLE_AGENT=1 in the child's environment.
if [ -n "${CLAUDE_LIFECYCLE_AGENT:-}" ]; then
    log "SKIP: recursion guard (lifecycle agent child)"
    exit 0
fi

# Leave a trace if the harness kills us (shouldn't happen now that claude -p
# has an internal timeout inside the 480s settings.json budget). NOTE: the
# trap only logs — it must NOT write to stdout, which is reserved for
# newCustomInstructions.
JOBDIR=""
trap 'log "FAIL: killed by SIGTERM${JOBDIR:+, a replay job is queued}"; discard_work; drop_excerpt; exit 143' TERM

# Remove this run's own excerpt files (EXCERPT is set below).
EXCERPT=""
drop_excerpt() {
    [ -z "$EXCERPT" ] || rm -f "$EXCERPT" "${EXCERPT%.jsonl}.txt" "${EXCERPT%.jsonl}.stream" "${EXCERPT%.jsonl}.stream.gate"
}

# The agent may write only in a private folder (WORK, made below), because
# /tmp/claude holds files that other sessions run or read (review 2026-12-24,
# HL-01). Move its three files, by exact name, to where PostCompact and the code
# below look for them; then remove the folder.
WORK=""
collect_work() {
    [ -n "$WORK" ] || return 0
    local f
    for f in "compact-briefing-${SESSION_ID}.md" "compact-instructions-${SESSION_ID}.txt" "compact-audited-${SESSION_ID}.txt"; do
        if [ -f "$WORK/$f" ] && [ ! -L "$WORK/$f" ]; then
            # $$: only this run reads its instructions, and two compactions can overlap.
            mv -f "$WORK/$f" "/tmp/claude/${f/%${SESSION_ID}.txt/${SESSION_ID}-$$.txt}" || log "WARN: $f could not be moved out of $WORK"
        fi
    done
    rmdir "$WORK" 2>/dev/null || log "WARN: private folder $WORK is not empty, left in place"
    WORK=""
}
# For a killed hook: its compaction does not happen, and its files, delivered all the
# same, would reach the next one as if they were new.
discard_work() {
    [ -n "$WORK" ] || return 0
    rm -f "$WORK"/compact-*
    rmdir "$WORK" 2>/dev/null
}

INPUT=$(cat)
TRANSCRIPT_PATH=$(echo "$INPUT" | jq -r '.transcript_path // empty')
CWD=$(echo "$INPUT" | jq -r '.cwd // empty')
SESSION_ID=$(echo "$INPUT" | jq -r '.session_id // empty')
TRIGGER=$(echo "$INPUT" | jq -r '.trigger // "auto"')

# Nothing to analyze without a transcript
if [ -z "$TRANSCRIPT_PATH" ] || [ ! -f "$TRANSCRIPT_PATH" ]; then
    log "SKIP: no transcript"
    echo "Preserve all decisions, procedures, user preferences, and project status."
    exit 0
fi

# Extract transcript lines since the last compact_boundary.
# Use a JSON-aware match to avoid false positives from user messages that mention
# the string "compact_boundary" in conversation (which happened in this very session).
# $$ in the name: two compactions of one session can overlap, and a session can end
# during its own compaction. With a shared name the first run to finish deleted the
# other one's files, and each judged the other's events (review HM-01).
EXCERPT="/tmp/claude/transcript-excerpt-${SESSION_ID}-$$.jsonl"
LAST_BOUNDARY_LINE=$(grep -n '"subtype":"compact_boundary"\|"subtype": "compact_boundary"' "$TRANSCRIPT_PATH" | tail -1 | cut -d: -f1)
# copy_excerpt FILE: write that part of the transcript to FILE; not 0 if it is incomplete.
copy_excerpt() {
    if [ -n "$LAST_BOUNDARY_LINE" ]; then
        tail -n "+$((LAST_BOUNDARY_LINE + 1))" "$TRANSCRIPT_PATH" > "$1"
    else
        tail -400 "$TRANSCRIPT_PATH" > "$1"
    fi
}
# A full /tmp leaves an empty or cut copy. An agent that read it would "succeed" and
# the save would be lost (review HM-02), so no agent runs on it: the replay job
# below, on /home, gets its own copy straight from the transcript.
COPIED=true
if ! copy_excerpt "$EXCERPT"; then
    COPIED=false
    log "FAIL: transcript could not be copied to $EXCERPT (disk full?), no save in this run"
fi

# Check excerpt has content worth analyzing
EXCERPT_LINES=$(wc -l < "$EXCERPT")
if [ "$COPIED" = true ] && [ "$EXCERPT_LINES" -lt 5 ]; then
    log "SKIP: excerpt too short ($EXCERPT_LINES lines since last compaction)"
    echo "Preserve all recent context — very little new content since last compaction."
    drop_excerpt
    exit 0
fi

# Which lines of the transcript the excerpt holds.
FIRST_LINE=$((${LAST_BOUNDARY_LINE:-0} + 1))
if [ -z "$LAST_BOUNDARY_LINE" ]; then   # the last 400 lines, see copy_excerpt
    ALL_LINES=$(wc -l < "$TRANSCRIPT_PATH")
    [ "$ALL_LINES" -le 400 ] || FIRST_LINE=$((ALL_LINES - 399))
fi
LAST_LINE=$((FIRST_LINE + EXCERPT_LINES - 1))

# Debounce: when a save less than ten minutes ago left next to nothing new, skip the MCP
# saves but still write the briefing/instructions files. The number of new lines counts
# since 2026-12-27: with the time alone, up to 500 new lines went unsaved.
DEBOUNCE_FILE="/tmp/claude/last-memory-save-${SESSION_ID}.txt"   # time, and last line saved
SKIP_SAVES="false"
if [ -f "$DEBOUNCE_FILE" ]; then
    read -r LAST_SAVE SAVED_TO < "$DEBOUNCE_FILE"
    if [ $(($(date +%s) - ${LAST_SAVE:-0})) -lt 600 ] && [ $((LAST_LINE - ${SAVED_TO:-0})) -le 20 ]; then
        SKIP_SAVES="true"
    fi
fi

# Load the prompt template and inject paths
PROMPT_TEMPLATE="$HOME/.claude/hooks/precompact-prompt.md"
if [ ! -f "$PROMPT_TEMPLATE" ]; then
    log "FAIL: prompt template not found"
    echo "Preserve all decisions, procedures, user preferences, and project status."
    exit 0
fi

# The agent reads the .txt that save-agent-claude.sh makes from the excerpt.
PROMPT=$(sed \
    -e "s|{{TRANSCRIPT_PATH}}|${EXCERPT%.jsonl}.txt|g" \
    -e "s|{{CWD}}|${CWD:-$HOME/Claude}|g" \
    -e "s|{{SESSION_ID}}|${SESSION_ID}|g" \
    -e "s|{{TRIGGER}}|${TRIGGER}|g" \
    -e "s|{{SKIP_SAVES}}|${SKIP_SAVES}|g" \
    "$PROMPT_TEMPLATE")

# Durable retry (2026-07-02), written ahead since 2026-12-27. A failed save goes to
# ~/.local/state/claude-memory-queue as a self-contained job (the prompt and a copy of
# the excerpt), and memory-retry.timer (plain bash and systemd, no Claude) retries it
# until it works. The job is stored BEFORE the live run, like in sessionend-save.sh: it
# used to be made after a failure, so a save killed in the middle, by a shutdown or a
# cancelled compaction, left nothing to redo.
# The delay is long because a cancelled compaction is mostly followed by another one of
# the same text: within 70 minutes in all seven cases from 2026-12-22 to 12-26. That one
# then cancels the older job (cancel_covered).
# Only when there is something to save: a SKIP_SAVES run has nothing to replay. The
# replay prompt has SESSION_ID suffixed "-retry", so that its briefing files, useless
# after the compaction, can never collide with a live run of the same session.
WRITEAHEAD_DELAY=5400
stage_replay() {
    local stage
    stage=$(mq_new_staging "precompact-save")
    # The same text the live run gets; from the transcript itself when that copy was cut
    # (HM-02).
    if ! if [ "$COPIED" = true ]; then cp "$EXCERPT" "$stage/excerpt.jsonl"; else copy_excerpt "$stage/excerpt.jsonl"; fi; then
        log "WARN: could not persist excerpt, a killed or failed save will not be redone"
        return
    fi
    # The excerpt path is left as the @@EXCERPT@@ token, resolved by job.sh AT RUN TIME
    # against its own directory: mq_enqueue MOVES the job from staging/ to jobs/, so a
    # path written here would dangle (found by the harness test, 2026-07-02).
    sed \
        -e "s|{{TRANSCRIPT_PATH}}|@@EXCERPT@@|g" \
        -e "s|{{CWD}}|${CWD:-$HOME/Claude}|g" \
        -e "s|{{SESSION_ID}}|${SESSION_ID}-retry|g" \
        -e "s|{{TRIGGER}}|${TRIGGER}|g" \
        -e "s|{{SKIP_SAVES}}|false|g" \
        "$PROMPT_TEMPLATE" > "$stage/prompt.txt"
    # Payload files, so that the job script below needs no values written into it.
    echo "${SESSION_ID}-retry" > "$stage/session"
    echo "${CWD:-$HOME/Claude}" > "$stage/cwd"
    echo "$FIRST_LINE $LAST_LINE" > "$stage/range"   # read by cancel_covered of a later run
    cat > "$stage/job.sh" <<'JOBEOF'
#!/bin/bash
# Replays a PreCompact memory save that died in the live hook (see run.log
# for attempts). Payload lives beside this script; the worker moves the whole
# directory, so locate everything relative to $0 — including the excerpt path,
# substituted into the prompt here rather than at staging time.
set -uo pipefail
# Wait for the launcher on TERM. Without this line this script dies first, `timeout`
# ends with it, and its KILL never reaches a claude that ignores TERM (review HL-03).
trap 'exit 143' TERM
DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$(cat "$DIR/cwd" 2>/dev/null)" 2>/dev/null || cd "$HOME/Claude" || exit 1
# Prompt via a FILE, not a pipe (issue #99 FR-2): a claude that exits 0 before
# reading all of stdin would kill a piping sed with SIGPIPE, and pipefail would
# report 141, counting a successful save as a failed attempt.
sed "s|@@EXCERPT@@|$DIR/excerpt.txt|g" "$DIR/prompt.txt" > "$DIR/prompt.resolved" || exit 1
bash "$HOME/.claude/hooks/save-agent-claude.sh" write "$(cat "$DIR/session")" "$DIR/excerpt.jsonl" \
    < "$DIR/prompt.resolved"
JOBEOF
    if mq_enqueue "$stage" 420 "$WRITEAHEAD_DELAY"; then
        JOBDIR="$MQ_LAST_JOB"
    else
        log "WARN: enqueue failed, a killed or failed save will not be redone"
    fi
}
if [ "$SKIP_SAVES" = "false" ]; then
    QUEUE_LIB="$HOME/.claude/hooks/memory-queue-lib.sh"
    if [ -f "$QUEUE_LIB" ]; then
        # shellcheck disable=SC1090
        source "$QUEUE_LIB"
        stage_replay
    else
        log "WARN: queue lib missing at $QUEUE_LIB, a killed or failed save will not be redone"
    fi
fi

# Spawn claude -p.
# IMPORTANT: stdout goes to a LOG FILE, not to this script's stdout.
# This prevents claude -p's reasoning text from contaminating newCustomInstructions.
# Internal timeout (420s + 10s kill grace) fires BEFORE the settings.json hook
# budget (480s): a harness kill would skip the instructions delivery below and
# hand the compaction model EMPTY newCustomInstructions (worse than the designed
# fallback); an internal timeout (exit 124) flows through normally so the
# fallback text still ships. The CLI reports errors — including usage-limit
# exhaustion, the June 2026 failure cluster — on stdout/exit code, NOT stderr,
# so FAIL lines log the stdout head and the capture files are kept on failure.
# 240→420 (2026-07-02): 240s was CHRONICALLY short — five internal timeouts in
# three days, including one where the agent was killed while PRINTING ITS
# COMPLETION SUMMARY (the work was done; only the exit was late). The ceiling
# only costs wall-clock in runs that would otherwise die: fast runs are
# unaffected, and compaction blocks on this hook either way (docs confirm
# PreCompact blocks; per-hook command default is 600s, so 480 is conservative).
cd "${CWD:-$HOME/Claude}" 2>/dev/null || cd "$HOME/Claude"

# Task 5 of the prompt audits stale memories. The agent has no shell, so the two
# commands of that task run here: refresh a flags file from another day now, and
# write the watermark after the run, once the agent left its marker file.
FLAGS_FILE="/tmp/claude/memory-stale-flags.json"
AUDIT_MARKER="/tmp/claude/compact-audited-${SESSION_ID}-$$.txt"
if [ -s "$FLAGS_FILE" ] && [ "$(jq -r '.generated_at[:10]' "$FLAGS_FILE" 2>/dev/null)" != "$(date -u +%F)" ]; then
    jq -n --arg cwd "${CWD:-$HOME/Claude}" '{cwd: $cwd}' \
        | timeout 30 python3 "$HOME/.claude/hooks/check-memory-freshness.py" >/dev/null 2>&1 \
        || log "WARN: stale-memory flags could not be refreshed"
fi

CLAUDE_LOG="/tmp/claude/precompact-claude-output-${SESSION_ID}.txt"
# Single source of truth for the internal ceiling — the rc=124 log line derives
# from this variable so the logged duration can never drift from the real one
# again (QA 2026-07-02: the 240→420 bump left "after 240s" in the FAIL line).
INTERNAL_TIMEOUT=420
# Prompt via a here-string, not `echo | claude` (issue #99 FR-2; same fix as
# sessionend-save.sh XFK-5): with `echo |` and a prompt larger than the pipe
# buffer, a claude that exits 0 before reading all of stdin kills the echo with
# SIGPIPE; pipefail then reports 141 and a successful save is logged as a failure.
PRECOMPACT_RC=3   # the launcher's code for "could not be prepared"
if [ "$COPIED" = true ]; then
    # Without the folder the launcher tries to make its own, or runs without one: the
    # save still runs, only the briefing is lost, and the fallback text below is used.
    WORK=$(mktemp -d /var/tmp/claude-save-XXXXXXXX) || log "WARN: no private folder for the agent's files"
    timeout -k 10 "$INTERNAL_TIMEOUT" bash "$HOME/.claude/hooks/save-agent-claude.sh" write "$SESSION_ID" "$EXCERPT" "$WORK" \
        <<< "$PROMPT" > "$CLAUDE_LOG" 2>/tmp/claude/precompact-stderr-${SESSION_ID}.txt
    PRECOMPACT_RC=$?
    collect_work   # also after a timeout: the files are written first, the saves later
fi
if [ "$COPIED" = false ]; then
    :   # logged above
elif [ "$PRECOMPACT_RC" -eq 0 ]; then
    log "OK: claude -p completed (trigger=$TRIGGER, skip_saves=$SKIP_SAVES, excerpt=$EXCERPT_LINES lines)"
elif [ "$PRECOMPACT_RC" -eq 124 ]; then
    log "FAIL: internal timeout after ${INTERNAL_TIMEOUT}s (stdout=$(head -c 300 "$CLAUDE_LOG" 2>/dev/null | tr '\n' ' '))"
elif [ "$PRECOMPACT_RC" -eq 137 ]; then
    # timeout's -k grace expired and it escalated to SIGKILL — label it as a
    # timeout escalation, not a generic exit (QA: 137 was mislabeled before)
    log "FAIL: hard-killed (SIGKILL after timeout grace; stdout=$(head -c 300 "$CLAUDE_LOG" 2>/dev/null | tr '\n' ' '))"
else
    log "FAIL: claude -p exit=$PRECOMPACT_RC (stdout=$(head -c 300 "$CLAUDE_LOG" 2>/dev/null | tr '\n' ' ') stderr=$(head -c 120 /tmp/claude/precompact-stderr-${SESSION_ID}.txt 2>/dev/null | tr '\n' ' '))"
fi

if [ -f "$AUDIT_MARKER" ]; then
    rm -f "$AUDIT_MARKER"
    mkdir -p "$HOME/.local/state/claude-memory-audit" \
        && date -u +'%Y-%m-%dT%H:%M:%SZ' > "$HOME/.local/state/claude-memory-audit/last-audit.timestamp" \
        || log "WARN: memory audit watermark could not be written"
fi

# Update debounce timestamp — only when we attempted saves AND the agent
# exited 0. Stamping on failure converts ONE failed save into TWO missed
# saves: the next PreCompact within 10 minutes would read the stamp and set
# SKIP_SAVES=true, suppressing its own save with no trace (QA 2026-06-09,
# found independently by two reviewers). Exit code is the contract — the
# CLI's prose can lie, its exit code doesn't (reference_claude_cli_behavior.md).
if [ "$SKIP_SAVES" = "false" ] && [ "$PRECOMPACT_RC" -eq 0 ]; then
    echo "$(date +%s) $LAST_LINE" > "$DEBOUNCE_FILE"
fi

# Cancel jobs of earlier, killed compactions of this session whose lines all lie in this
# excerpt. Only after a run that read every line of its text and whose text had room for
# every message: the launcher says so in its last line.
cancel_covered() {
    local job from to
    [ "$(tail -n 1 "$CLAUDE_LOG")" = "COMPLETE" ] || return 0
    for job in "$MQ_ROOT"/jobs/*precompact-save*; do
        [ "$(cat "$job/session" 2>/dev/null)" = "${SESSION_ID}-retry" ] || continue
        read -r from to 2>/dev/null < "$job/range" || continue   # queued by an older version
        [ "$from" -ge "$FIRST_LINE" ] && [ "$to" -le "$LAST_LINE" ] || continue
        mq_cancel "$job" && log "OK: older replay job cancelled, this save read its lines (queue=$(basename "$job"))"
    done
}

# After the live run: a success cancels the job, a failure makes it due now.
if [ "$SKIP_SAVES" = "false" ]; then
    if [ "$PRECOMPACT_RC" -eq 0 ]; then
        if [ -n "$JOBDIR" ]; then
            mq_cancel "$JOBDIR" || log "WARN: replay job could not be removed, this save will be made twice (queue=$(basename "$JOBDIR"))"
            cancel_covered
        fi
    elif [ -n "$JOBDIR" ] && mq_make_due "$JOBDIR"; then
        log "QUEUED: failed save enqueued for retry (queue=$(basename "$JOBDIR"))"
    else
        log "WARN: save not queued for retry"
    fi
fi

# Output ONLY the preservation instructions to stdout → becomes newCustomInstructions.
# This is the ONLY thing that should reach stdout — it tells the compaction model what to preserve.
INSTRUCTIONS_FILE="/tmp/claude/compact-instructions-${SESSION_ID}-$$.txt"
if [ -f "$INSTRUCTIONS_FILE" ]; then
    cat "$INSTRUCTIONS_FILE"
    rm -f "$INSTRUCTIONS_FILE"
    log "OK: instructions file delivered to compaction model"
else
    # Fallback: generic preservation guidance
    echo "Preserve all decisions, procedures, user preferences, project status, and relational context in the compaction summary. Do not discard any information about what was being worked on or why."
    log "WARN: instructions file not found — using fallback"
fi

# Clean up. The excerpt always goes; claude -p's stdout/stderr captures are
# KEPT on failure as evidence for session-health-check.py's surfacing at the
# next session start (the CLI reports errors on stdout, not stderr).
drop_excerpt
if [ "${PRECOMPACT_RC:-1}" -eq 0 ]; then
    rm -f "$CLAUDE_LOG" "/tmp/claude/precompact-stderr-${SESSION_ID}.txt"
fi
