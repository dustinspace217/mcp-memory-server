#!/bin/bash
# test-retry-queue.sh — sandboxed tests for the memory retry queue.
#
# Everything runs against a THROWAWAY sandbox: MQ_ROOT + MQ_LOGFILE point into
# a mktemp dir, HOME is redirected there for the producer tests, and `claude`
# is a fake shim on PATH — no real queue jobs execute, no real logs are
# touched, no real model spawns (QA 2026-07-02: the first mechanics test ran
# against the LIVE queue; the MQ_ROOT/MQ_LOGFILE seams exist for this file).
#
# Covers: worker mechanics (enqueue atomicity, backoff, not-due skip, success
# dequeue, give-up + loud FAIL line, TTL expiry, per-job timeout, corrupted
# meta resilience, label dedup) and the two highest-risk PRODUCER paths
# (pre-compact-agent.sh and sessionend-save.sh enqueue-on-failure), asserted
# down to the payload contents.
#
# Run:  bash harness/tests/test-retry-queue.sh     (from the repo root)
#
# shellcheck disable=SC2319  # `[ cond ]; check "desc" $?` is this harness's
# deliberate assertion idiom — the $? IS the condition's result by design,
# which is exactly what SC2319 warns might be unintended.
set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
HOOKS="$REPO/harness/hooks"

SANDBOX="$(mktemp -d /tmp/claude/mq-test-XXXXXX 2>/dev/null || mktemp -d)"
trap 'rm -rf "$SANDBOX"; rm -f /tmp/claude/*-tsess[0-9]*.jsonl /tmp/claude/sessionend-std*-tsess[0-9]*.txt /tmp/claude/last-memory-save-tsess[0-9]*.txt /tmp/claude/precompact-*-tsess[0-9]*.txt /tmp/claude/transcript-excerpt-tsess[0-9]*' EXIT

export MQ_ROOT="$SANDBOX/queue"
export MQ_LOGFILE="$SANDBOX/hook-execution.log"
LIB="$HOOKS/memory-queue-lib.sh"
WORKER="$HOOKS/memory-retry-worker.sh"

PASS=0; FAIL=0
check() { # check DESC RC
    if [ "$2" -eq 0 ]; then PASS=$((PASS+1)); echo "PASS: $1";
    else FAIL=$((FAIL+1)); echo "FAIL: $1"; fi
}

# shellcheck disable=SC1090
source "$LIB"

# ── Worker mechanics ─────────────────────────────────────────────────────

# 1: failing job gets backoff, not removed
STAGE=$(mq_new_staging "t-fail")
printf '#!/bin/bash\nexit 1\n' > "$STAGE/job.sh"
mq_enqueue "$STAGE" 30
JOB1="$MQ_ROOT/jobs/$(basename "$STAGE")"
[ -d "$JOB1" ]; check "enqueue publishes job atomically" $?
bash "$WORKER"
[ -d "$JOB1" ]; check "failed job stays queued" $?
# shellcheck disable=SC1091
source "$JOB1/meta"
[ "$ATTEMPTS" -eq 1 ]; check "attempts incremented" $?
NOW=$(date +%s)
[ "$NEXT_AFTER" -gt "$NOW" ] && [ "$NEXT_AFTER" -le $((NOW + 901)) ]; check "backoff ~15min set" $?

# 2: not-due job skipped on next tick
bash "$WORKER"
# shellcheck disable=SC1091
source "$JOB1/meta"
[ "$ATTEMPTS" -eq 1 ]; check "not-due job untouched" $?

# 3: due job that succeeds is removed
printf '#!/bin/bash\nexit 0\n' > "$JOB1/job.sh"; chmod +x "$JOB1/job.sh"
sed -i 's/^NEXT_AFTER=.*/NEXT_AFTER=0/' "$JOB1/meta"
bash "$WORKER"
[ ! -d "$JOB1" ]; check "successful job dequeued" $?

# 4: attempts give-up path is LOUD (FAIL line) and moves to failed/
STAGE=$(mq_new_staging "t-giveup")
printf '#!/bin/bash\nexit 1\n' > "$STAGE/job.sh"
mq_enqueue "$STAGE" 30
JOB2="$MQ_ROOT/jobs/$(basename "$STAGE")"
sed -i 's/^ATTEMPTS=.*/ATTEMPTS=24/; s/^NEXT_AFTER=.*/NEXT_AFTER=0/' "$JOB2/meta"
bash "$WORKER"
[ ! -d "$JOB2" ] && [ -d "$MQ_ROOT/failed/$(basename "$STAGE")" ]; check "exhausted job moved to failed/" $?
grep -q "RetryQueue | FAIL: job .*t-giveup.* gave up" "$MQ_LOGFILE"; check "give-up logs a FAIL line (loud, never silent)" $?

# 5: TTL give-up path (age, not attempts)
STAGE=$(mq_new_staging "t-ttl")
printf '#!/bin/bash\nexit 1\n' > "$STAGE/job.sh"
mq_enqueue "$STAGE" 30
JOB3="$MQ_ROOT/jobs/$(basename "$STAGE")"
EIGHT_DAYS_AGO=$(( $(date +%s) - 8 * 24 * 3600 ))
sed -i "s/^CREATED=.*/CREATED=$EIGHT_DAYS_AGO/; s/^NEXT_AFTER=.*/NEXT_AFTER=0/" "$JOB3/meta"
bash "$WORKER"
[ -d "$MQ_ROOT/failed/$(basename "$STAGE")" ]; check "TTL-expired job moved to failed/" $?

# 6: per-job timeout kills a runaway and backs off
STAGE=$(mq_new_staging "t-timeout")
printf '#!/bin/bash\nsleep 60\n' > "$STAGE/job.sh"
mq_enqueue "$STAGE" 2
JOB4="$MQ_ROOT/jobs/$(basename "$STAGE")"
T0=$(date +%s); bash "$WORKER"; T1=$(date +%s)
[ $((T1 - T0)) -lt 30 ]; check "runaway job killed by per-job timeout" $?
# shellcheck disable=SC1091
source "$JOB4/meta"
[ "$ATTEMPTS" -eq 1 ]; check "timed-out job backs off for retry" $?
rm -rf "$JOB4"

# 7: corrupted meta doesn't kill the tick — healthy siblings still run
STAGE=$(mq_new_staging "t-corrupt")
printf '#!/bin/bash\nexit 1\n' > "$STAGE/job.sh"
mq_enqueue "$STAGE" 30
JOBC="$MQ_ROOT/jobs/$(basename "$STAGE")"
printf '(!!$ not shell &&\n' > "$JOBC/meta"
STAGE=$(mq_new_staging "t-healthy")
printf '#!/bin/bash\nexit 0\n' > "$STAGE/job.sh"
mq_enqueue "$STAGE" 30
JOBH="$MQ_ROOT/jobs/$(basename "$STAGE")"
bash "$WORKER"; rc=$?
[ "$rc" -eq 0 ] && [ ! -d "$JOBH" ]; check "corrupt meta doesn't kill the tick (healthy job still ran)" $?
rm -rf "$JOBC"

# 8: label dedup helper
STAGE=$(mq_new_staging "t-dedup")
printf '#!/bin/bash\nexit 0\n' > "$STAGE/job.sh"
mq_enqueue "$STAGE" 30
mq_has_job "t-dedup"; check "mq_has_job finds pending label" $?
if mq_has_job "no-such-label"; then false; else true; fi
check "mq_has_job misses absent label" $?
rm -rf "$MQ_ROOT/jobs/"*t-dedup*

# ── Producer: pre-compact-agent.sh enqueue-on-failure ────────────────────
# Sandboxed HOME + a fake `claude` that fails → the hook must (a) still emit
# fallback instructions on stdout, (b) enqueue a self-contained replay job
# with the -retry session suffix and the persisted excerpt.

export HOME="$SANDBOX/home"
mkdir -p "$HOME/.claude/hooks" "$HOME/Claude" "$SANDBOX/bin"
cp "$HOOKS/pre-compact-agent.sh" "$HOOKS/sessionend-save.sh" \
   "$HOOKS/memory-queue-lib.sh" "$HOOKS/precompact-prompt.md" \
   "$HOOKS/sessionend-prompt.md" "$HOOKS/save-agent-claude.sh" "$HOOKS/condense-transcript.py" \
   "$HOOKS/check-save-run.py" "$HOME/.claude/hooks/"
echo '{"mcpServers":{"memory":{"command":"true"}}}' > "$HOME/.claude.json"
# Every stub records what the queue looked like at the moment claude ran: job dir
# names plus their meta. This is the only honest pin of the write-ahead ORDER
# (a mutant that stages the job AFTER the live run keeps every log line in place;
# QA 2026-10-05, TA-1/TA-2). SESSIONEND_LOCK keeps the harness off the REAL save
# lock so a test never blocks a live save or vice versa (TA-4).
export SESSIONEND_LOCK="$SANDBOX/save.lock"
SNAP="$SANDBOX/snap.txt"
# The stub ALWAYS drains stdin first (real claude reads its prompt from stdin): a stub
# that exits 0 early leaves a writer writing into a closed pipe, and under pipefail
# the pipeline reports 141 (SIGPIPE) instead of 0 (a non-zero stub code would win, as
# pipefail reports the rightmost non-zero status) — seen as a load-dependent flake in
# the yield cell before this line existed.
# good-stream.sh EXCERPT [MEMORY-STATUS] prints what claude prints for a run that
# read the transcript and saved one row (with a status other than "connected": for
# a run whose memory server never came up). Exit 0 alone no longer counts as a save.
cat > "$SANDBOX/good-stream.sh" <<'GOODEOF'
#!/bin/bash
st="${2:-connected}"
echo '{"type":"system","subtype":"init","mcp_servers":[{"name":"memory","status":"'"$st"'"}]}'
echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"r","name":"Read","input":{"file_path":"'"$1"'"}}]}}'
n=$(wc -l < "$1" 2>/dev/null || echo 1)
echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"r","content":"text"}]},"tool_use_result":{"type":"text","file":{"filePath":"'"$1"'","startLine":1,"numLines":'"$n"',"totalLines":'"$((n+1))"'}}}'
if [ "$st" = connected ]; then
    echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"w","name":"mcp__memory__add_observations","input":{}}]}}'
    echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"w","content":"ok"}]}}'
fi
echo '{"type":"result","subtype":"success","is_error":false,"result":"done","permission_denials":[]}'
GOODEOF
MEMORY_STATUS=connected
snapshot_stub() { # snapshot_stub EXIT-CODE [EXTRA-LINE]
    printf '#!/bin/bash\nprintf "%%s\\n" "$@" > "%s/args.txt"\ncat > "%s/last-stdin.txt"\ncat "%s/last-stdin.txt" >> "%s/replay-stdin.txt"\n{ echo "== run $(date +%%s) ==" ; ls "$MQ_ROOT/jobs"; cat "$MQ_ROOT"/jobs/*/meta 2>/dev/null; } >> "%s"\n%s\n[ %s -ne 0 ] || bash "%s/good-stream.sh" "$(sed -n "s/.*[Rr]ead the transcript excerpt at: //p" "%s/last-stdin.txt")" %s\nexit %s\n' \
        "$SANDBOX" "$SANDBOX" "$SANDBOX" "$SANDBOX" "$SNAP" "${2:-:}" "$1" "$SANDBOX" "$SANDBOX" "$MEMORY_STATUS" "$1" > "$SANDBOX/bin/claude"
    chmod +x "$SANDBOX/bin/claude"
}
snapshot_stub 1
export PATH="$SANDBOX/bin:$PATH"
unset CLAUDE_LIFECYCLE_AGENT || true

TRANSCRIPT="$SANDBOX/transcript.jsonl"
for i in $(seq 1 12); do echo "{\"type\":\"user\",\"message\":{\"content\":\"line $i\"}}"; done > "$TRANSCRIPT"

HOOK_STDOUT=$(printf '{"transcript_path":"%s","cwd":"%s","session_id":"tsess1","trigger":"auto"}' \
    "$TRANSCRIPT" "$HOME/Claude" | bash "$HOME/.claude/hooks/pre-compact-agent.sh")
[ -n "$HOOK_STDOUT" ]; check "precompact: instructions still reach stdout on failure" $?

PJOB=$(echo "$MQ_ROOT/jobs/"*precompact-save*)
[ -d "$PJOB" ]; check "precompact: failure enqueued a replay job" $?
grep -q -- "tsess1-retry" "$PJOB/prompt.txt" 2>/dev/null; check "precompact: prompt carries the -retry session suffix" $?
if grep -q "{{" "$PJOB/prompt.txt" 2>/dev/null; then false; else true; fi
check "precompact: no unsubstituted placeholders in prompt" $?
# The excerpt path must be the @@EXCERPT@@ run-time token, NOT a baked path:
# mq_enqueue moves the job dir, so any path baked at staging time dangles
# (real bug this test caught on its first run — see the producers' comments).
grep -q "@@EXCERPT@@" "$PJOB/prompt.txt" 2>/dev/null; check "precompact: prompt carries the run-time excerpt token" $?
[ -s "$PJOB/excerpt.jsonl" ]; check "precompact: excerpt persisted into the job" $?
[ "$(cat "$PJOB/cwd" 2>/dev/null)" = "$HOME/Claude" ]; check "precompact: cwd payload recorded" $?
[ -x "$PJOB/job.sh" ]; check "precompact: job.sh is executable" $?
grep -q "^ATTEMPTS=0$" "$PJOB/meta" 2>/dev/null; check "precompact: meta initialized" $?
[ "$(sed -n 's/^NEXT_AFTER=//p' "$PJOB/meta")" -le "$(date +%s)" ]; check "precompact: enqueue-on-failure job is due now (TA-6)" $?

# ── Producer: sessionend-save.sh enqueue-on-failure ──────────────────────
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess2" "$TRANSCRIPT" "$HOME/Claude"
SJOB=$(echo "$MQ_ROOT/jobs/"*sessionend-save*)
[ -d "$SJOB" ]; check "sessionend: failure enqueued a replay job" $?
# NOTE: sessionend-prompt.md contains no {{SESSION_ID}} placeholder (its
# outputs aren't session-scoped files, unlike precompact's), so there is no
# -retry marker to assert — the enqueue's SESSION_ID sed line is a harmless
# no-op kept for symmetry. What matters: full substitution + payload present.
if grep -q "{{" "$SJOB/prompt.txt" 2>/dev/null; then false; else true; fi
check "sessionend: no unsubstituted placeholders in prompt" $?
grep -q "@@EXCERPT@@" "$SJOB/prompt.txt" 2>/dev/null; check "sessionend: prompt carries the run-time excerpt token" $?
[ -s "$SJOB/excerpt.jsonl" ]; check "sessionend: excerpt persisted into the job" $?
# Write-ahead (2026-10-05): the job is persisted BEFORE the live attempt with the
# write-ahead delay (600 s default); a FAILED attempt must pull it forward so the
# next tick runs it.
[ "$(sed -n 's/^NEXT_AFTER=//p' "$SJOB/meta" 2>/dev/null)" -le "$(date +%s)" ] 2>/dev/null; check "sessionend: failed save makes the write-ahead job due now" $?
grep -q "SessionEndSave | STAGED:" "$HOME/.claude/hooks/hook-execution.log" 2>/dev/null; check "sessionend: STAGED line logged before the live save" $?
L_START=$(grep -n "session=tsess2)" "$HOME/.claude/hooks/hook-execution.log" | grep "START: helper running" | head -1 | cut -d: -f1)
L_STAGED=$(grep -n "session=tsess2)" "$HOME/.claude/hooks/hook-execution.log" | grep "STAGED:" | head -1 | cut -d: -f1)
[ -n "$L_START" ] && [ -n "$L_STAGED" ] && [ "$L_START" -lt "$L_STAGED" ]; check "sessionend: START line precedes STAGED (SLA-3, order pinned)" $?
# Order pin (TA-1): the stub's snapshot must show a sessionend-save job at claude-run time,
# and (TA-2) its NEXT_AFTER must carry the re-armed delay (> now+500 with the 600 s default).
grep -q "sessionend-save" "$SNAP" 2>/dev/null; check "writeahead: job existed when claude ran (failure path, TA-1)" $?
SNAP_NA=$(grep -h "^NEXT_AFTER=" "$SNAP" | tail -1 | cut -d= -f2)
[ -n "$SNAP_NA" ] && [ "$SNAP_NA" -gt $(( $(date +%s) + 500 )) ]; check "writeahead: delay in force at claude-run time (TA-2)" $?
grep -q "REPLAY NOTE" "$SJOB/prompt.txt" 2>/dev/null; check "writeahead: replay prompt carries the [replay] marker (SFH-5)" $?
grep -q "flock -n" "$SJOB/job.sh" 2>/dev/null; check "writeahead: job.sh yields to a live save (flock -n)" $?

# ── E2E replay: worker resolves the token to the MOVED job's excerpt ─────
# Swap the shim for a capturing success stub and run the real worker over the
# two producer jobs. Pins the whole chain: enqueue → move → job.sh run-time
# substitution → claude stdin references a path that actually exists.
snapshot_stub 0 "cat >> \"$SANDBOX/replay-stdin.txt\""
bash "$WORKER"
[ "$(cat "$MQ_ROOT/last-save/tsess2" 2>/dev/null)" = "$(sha256sum <(tail -300 "$TRANSCRIPT") | cut -d' ' -f1)" ]; check "replay: successful replay records the excerpt HASH (SFH-4, content pinned)" $?
grep -q -- "$SJOB/excerpt.txt" "$SANDBOX/replay-stdin.txt" 2>/dev/null; check "replay: sessionend prompt resolves to the moved excerpt path" $?
grep -q -- "$PJOB/excerpt.txt" "$SANDBOX/replay-stdin.txt" 2>/dev/null; check "replay: precompact prompt resolves to the moved excerpt path" $?
[ ! -d "$SJOB" ] && [ ! -d "$PJOB" ]; check "replay: successful jobs dequeued" $?

# ── Write-ahead success path: live save wins → replay job cancelled ──────
# Still on the success stub. The helper must stage a job, run the save, and
# remove the job again, leaving nothing for the worker to replay twice.
SNAP_BEFORE=$(grep -c "^== run" "$SNAP")
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess3" "$TRANSCRIPT" "$HOME/Claude"
HLOG="$HOME/.claude/hooks/hook-execution.log"
# TA-3: assert on THIS session's queue id, not on an empty directory.
QID3=$(grep "session=tsess3" "$HLOG" | grep -o "STAGED: .*queue=[^)]*" | sed 's/.*queue=//')
[ -n "$QID3" ] && [ ! -d "$MQ_ROOT/jobs/$QID3" ]; check "writeahead: successful save cancels ITS replay job (TA-3)" $?
grep -q "session=tsess3" <<< "$(grep "SessionEndSave | OK: save completed; replay job cancelled (queue=$QID3)" "$HLOG")"; check "writeahead: OK line names the cancelled job (SLA-2)" $?
if grep "session=tsess3" "$HLOG" | grep -q -E "QUEUED|WARN"; then false; else true; fi
check "writeahead: no QUEUED/WARN for a clean success (TA-3)" $?
grep -q "transcript-excerpt-tsess3-[0-9]*\.txt" "$SANDBOX/replay-stdin.txt" 2>/dev/null; check "writeahead: live save ran with the live excerpt" $?
[ "$(grep -c "^== run" "$SNAP")" -eq $(( SNAP_BEFORE + 1 )) ] && tail -n +"$(grep -n "^== run" "$SNAP" | tail -1 | cut -d: -f1)" "$SNAP" | grep -q "$QID3"
check "writeahead: job existed when claude ran (success path, TA-1)" $?
[ "$(cat "$MQ_ROOT/last-save/tsess3" 2>/dev/null)" = "$(sha256sum <(tail -300 "$TRANSCRIPT") | cut -d' ' -f1)" ]; check "writeahead: live success records the excerpt hash (SFH-4)" $?

# ── Hash-skip: an unchanged excerpt is not re-saved; a changed one is ────
SNAP_BEFORE=$(grep -c "^== run" "$SNAP")
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess3" "$TRANSCRIPT" "$HOME/Claude"
grep -q "session=tsess3" <<< "$(grep "SessionEndSave | SKIP: excerpt unchanged" "$HLOG")"; check "hash-skip: unchanged excerpt logs SKIP (SFH-4)" $?
[ "$(grep -c "^== run" "$SNAP")" -eq "$SNAP_BEFORE" ]; check "hash-skip: unchanged excerpt runs no claude and stages no job" $?
if ls "$MQ_ROOT/jobs/"*sessionend-save* >/dev/null 2>&1; then false; else true; fi
check "hash-skip: no job left behind by the skip" $?
echo '{"type":"user","message":{"content":"line 13"}}' >> "$TRANSCRIPT"
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess3" "$TRANSCRIPT" "$HOME/Claude"
[ "$(grep -c "^== run" "$SNAP")" -eq $(( SNAP_BEFORE + 1 )) ]; check "hash-skip: changed excerpt saves again" $?

# ── Lib absent: write-ahead disabled LOUDLY (SFH-1) ──────────────────────
mv "$HOME/.claude/hooks/memory-queue-lib.sh" "$SANDBOX/lib-aside.sh"
snapshot_stub 1
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess4" "$TRANSCRIPT" "$HOME/Claude"
grep "session=tsess4" "$HLOG" | grep -q "WARN: queue lib missing"; check "lib-absent: WARN that write-ahead is disabled (SFH-1)" $?
grep "session=tsess4" "$HLOG" | grep -q "WARN: save failed and no replay job was staged"; check "lib-absent: failed save says the tail is lost" $?
if ls "$MQ_ROOT/jobs/"*sessionend-save* >/dev/null 2>&1; then false; else true; fi
check "lib-absent: nothing enqueued" $?
mv "$SANDBOX/lib-aside.sh" "$HOME/.claude/hooks/memory-queue-lib.sh"

# ── Kill cell (a): helper killed while waiting for the lock (the incident) ──
# Pre-hold the sandbox lock, launch the helper, wait (bounded) for STAGED, SIGKILL it,
# release the lock. The job must be on disk, carrying its delay, with no outcome line;
# then a make_due + worker tick must replay it from the moved excerpt (TA-4a).
exec 7>"$SESSIONEND_LOCK"; flock 7
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess5" "$TRANSCRIPT" "$HOME/Claude" &
HPID=$!
for _ in $(seq 1 40); do grep "session=tsess5" "$HLOG" 2>/dev/null | grep -q STAGED && break; sleep 0.25; done
kill -9 "$HPID" 2>/dev/null; wait "$HPID" 2>/dev/null
flock -u 7
QID5=$(grep "session=tsess5" "$HLOG" | grep -o "STAGED: .*queue=[^)]*" | sed 's/.*queue=//')
[ -n "$QID5" ] && [ -d "$MQ_ROOT/jobs/$QID5" ]; check "kill-a: job survives a SIGKILL during the lock wait" $?
[ "$(sed -n 's/^NEXT_AFTER=//p' "$MQ_ROOT/jobs/$QID5/meta")" -gt $(( $(date +%s) + 500 )) ]; check "kill-a: killed helper's job keeps its staging delay" $?
if grep "session=tsess5" "$HLOG" | grep -q -E "OK:|FAIL:|QUEUED:"; then false; else true; fi
check "kill-a: no outcome line (the silent shape the queue now covers)" $?
snapshot_stub 0 "cat >> \"$SANDBOX/replay-stdin.txt\""
mq_make_due "$MQ_ROOT/jobs/$QID5"
bash "$WORKER"
grep -q -- "$MQ_ROOT/jobs/$QID5/excerpt.txt" "$SANDBOX/replay-stdin.txt"; check "kill-a: worker replays the killed save from the moved excerpt" $?
[ ! -d "$MQ_ROOT/jobs/$QID5" ]; check "kill-a: replayed job dequeued" $?

# ── Kill cell (c): helper dies between claude exit 0 and mq_cancel (TA-4c) ──
# The stub kills its grandparent (the helper; its parent is `timeout`) and exits 0.
# The stub's parent is `timeout`, its grandparent the helper (bash forks each pipeline
# element and the child execs the command directly). The walk kills every ancestor
# whose cmdline is the helper script, so it is robust to either process shape. The
# stub writes a "committed" marker first: what this cell pins is that a kill landing
# AFTER the save's output exists but BEFORE the helper's bookkeeping leaves a replay
# job on disk (STA-9/XFA-6: the precise exit-0-to-cancel instant cannot be hit from
# outside; the hash check in job.sh makes that window a no-op replay, see below).
snapshot_stub 0 'echo committed > "$SNAPDIR/committed-tsess6"; p=$PPID; while [ "$p" -gt 1 ]; do tr "\\0" " " < /proc/$p/cmdline 2>/dev/null | grep -q sessionend-save.sh && kill -9 $p; p=$(ps -o ppid= -p $p 2>/dev/null | tr -d " "); [ -n "$p" ] || break; done'
export SNAPDIR="$SANDBOX"
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess6" "$TRANSCRIPT" "$HOME/Claude" 2>/dev/null
QID6=$(grep "session=tsess6" "$HLOG" | grep -o "STAGED: .*queue=[^)]*" | sed 's/.*queue=//')
[ -f "$SANDBOX/committed-tsess6" ] && [ -n "$QID6" ] && [ -d "$MQ_ROOT/jobs/$QID6" ]; check "kill-c: save output committed, helper killed before cancel, replay job survives" $?
if grep "session=tsess6" "$HLOG" | grep -q "OK:"; then false; else true; fi
check "kill-c: no OK line when the helper died before logging" $?
[ -n "$QID6" ] && rm -rf "$MQ_ROOT/jobs/$QID6"

# ── Skip-if-gone: the worker consumed the job while the helper waited ────
snapshot_stub 0
SNAP_BEFORE=$(grep -c "^== run" "$SNAP")
exec 7>"$SESSIONEND_LOCK"; flock 7
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess7" "$TRANSCRIPT" "$HOME/Claude" &
HPID=$!
for _ in $(seq 1 40); do grep "session=tsess7" "$HLOG" 2>/dev/null | grep -q STAGED && break; sleep 0.25; done
QID7=$(grep "session=tsess7" "$HLOG" | grep -o "STAGED: .*queue=[^)]*" | sed 's/.*queue=//')
[ -n "$QID7" ] && rm -rf "$MQ_ROOT/jobs/$QID7"          # simulate: worker replayed and dequeued it
flock -u 7; wait "$HPID" 2>/dev/null
grep "session=tsess7" "$HLOG" | grep -q "SKIP: replay job already consumed"; check "skip-if-gone: live save skipped when the replay already ran (CR-1/SLA-1)" $?
[ "$(grep -c "^== run" "$SNAP")" -eq "$SNAP_BEFORE" ]; check "skip-if-gone: no live claude run" $?

# ── Yield: a due replay job does not run beside a live save (flock -n in job.sh) ──
snapshot_stub 1
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess8" "$TRANSCRIPT" "$HOME/Claude"   # fails -> job due now
QID8=$(grep "session=tsess8" "$HLOG" | grep -o "STAGED: .*queue=[^)]*" | sed 's/.*queue=//')
exec 7>"$SESSIONEND_LOCK"; flock 7
snapshot_stub 0
bash "$WORKER"
flock -u 7
[ -d "$MQ_ROOT/jobs/$QID8" ] && grep "$QID8" "$MQ_LOGFILE" | grep -q "INFO: job .* yielded to a live save"; check "yield: replay exits 75 and stays queued while a live save holds the lock" $?
grep -q "^ATTEMPTS=0$" "$MQ_ROOT/jobs/$QID8/meta"; check "yield: a yield does not count as an attempt (XFK-6)" $?
NA8=$(sed -n 's/^NEXT_AFTER=//p' "$MQ_ROOT/jobs/$QID8/meta"); NOW=$(date +%s)
[ "$NA8" -gt $(( NOW + 200 )) ] && [ "$NA8" -le $(( NOW + 300 )) ]; check "yield: deferred ~5 min, not backed off" $?
sed -i 's/^NEXT_AFTER=.*/NEXT_AFTER=0/' "$MQ_ROOT/jobs/$QID8/meta"
bash "$WORKER"
[ ! -d "$MQ_ROOT/jobs/$QID8" ]; check "yield: replay runs once the lock is free" $?

# ── Re-arm: delay measured from the lock, not from staging (CR-1/SLA-1) ──
# Hold the lock past the staged deadline with a 2 s delay: without the re-arm the
# snapshot would show a NEXT_AFTER already in the past when claude ran.
export SESSIONEND_WRITEAHEAD_DELAY=2
snapshot_stub 0
exec 7>"$SESSIONEND_LOCK"; flock 7
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess9" "$TRANSCRIPT" "$HOME/Claude" &
HPID=$!
for _ in $(seq 1 40); do grep "session=tsess9" "$HLOG" 2>/dev/null | grep -q STAGED && break; sleep 0.25; done
QID9=$(grep "session=tsess9" "$HLOG" | grep -o "STAGED: .*queue=[^)]*" | sed 's/.*queue=//')
NA_STAGED=$(sed -n 's/^NEXT_AFTER=//p' "$MQ_ROOT/jobs/$QID9/meta")
# Hold the lock until the STAGED deadline has passed, so a missing re-arm would leave
# NEXT_AFTER in the past at claude-run time (STA-5: a delta, not a timing inference).
while [ "$(date +%s)" -le "$NA_STAGED" ]; do sleep 0.25; done
T_RELEASE=$(date +%s); flock -u 7; wait "$HPID" 2>/dev/null
SNAP_NA=$(grep -h "^NEXT_AFTER=" "$SNAP" | tail -1 | cut -d= -f2)
[ -n "$SNAP_NA" ] && [ "$SNAP_NA" -gt "$NA_STAGED" ] && [ "$SNAP_NA" -ge "$T_RELEASE" ] && [ "$SNAP_NA" -le $(( T_RELEASE + 2 + 2 )) ]
check "re-arm: NEXT_AFTER re-stamped from the lock acquisition with the seam's delay" $?
unset SESSIONEND_WRITEAHEAD_DELAY

# ── XFK-1: a replay whose live save already completed is a no-op (hash check in job.sh) ──
snapshot_stub 1
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess10" "$TRANSCRIPT" "$HOME/Claude"   # fails -> due job
QID10=$(grep "session=tsess10" "$HLOG" | grep -o "STAGED: .*queue=[^)]*" | sed 's/.*queue=//')
mkdir -p "$MQ_ROOT/last-save"; sha256sum <(tail -300 "$TRANSCRIPT") | cut -d' ' -f1 > "$MQ_ROOT/last-save/tsess10"
SNAP_BEFORE=$(grep -c "^== run" "$SNAP")
snapshot_stub 0
bash "$WORKER"
[ ! -d "$MQ_ROOT/jobs/$QID10" ] && [ "$(grep -c "^== run" "$SNAP")" -eq "$SNAP_BEFORE" ]; check "xfk-1: replay skips claude and dequeues when the live save already recorded this excerpt" $?

# ── XFA-1: replay must create the lock's parent dir (a reboot erases /tmp/claude) ──
echo '{"type":"user","message":{"content":"line 16"}}' >> "$TRANSCRIPT"
SAVED_LOCK="$SESSIONEND_LOCK"; export SESSIONEND_LOCK="$SANDBOX/not-yet/lock"
snapshot_stub 1
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess14" "$TRANSCRIPT" "$HOME/Claude"   # stages job.sh with the new lock path, fails -> due
QID14=$(grep "session=tsess14" "$HLOG" | grep -o "STAGED: .*queue=[^)]*" | sed 's/.*queue=//')
rm -rf "$SANDBOX/not-yet"                      # the parent is gone when the replay runs
snapshot_stub 0
bash "$WORKER"
[ -n "$QID14" ] && [ ! -d "$MQ_ROOT/jobs/$QID14" ] && [ -e "$SANDBOX/not-yet/lock" ]; check "xfa-1: replay creates the lock dir and succeeds when /tmp/claude is absent" $?
export SESSIONEND_LOCK="$SAVED_LOCK"

# ── XFA-3/XFK-3: .done marker closes the replay-exit -> dequeue gap ──
STAGE=$(mq_new_staging "t-done"); printf '#!/bin/bash\nexit 0\n' > "$STAGE/job.sh"; mq_enqueue "$STAGE" 30
DONEJOB="$MQ_LAST_JOB"
mq_job_present "$DONEJOB"; check "done-marker: job without marker is present" $?
touch "$DONEJOB/.done"
if mq_job_present "$DONEJOB"; then false; else true; fi
check "done-marker: a completed job reads as consumed before the worker removes it (XFA-3/XFK-3)" $?
rm -rf "$DONEJOB"

# ── job.sh writes the .done marker itself on success (run it directly: the worker would rm the dir) ──
echo '{"type":"user","message":{"content":"line 17"}}' >> "$TRANSCRIPT"
snapshot_stub 1
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess15" "$TRANSCRIPT" "$HOME/Claude"   # fails -> due job
QID15=$(grep "session=tsess15" "$HLOG" | grep -o "STAGED: .*queue=[^)]*" | sed 's/.*queue=//')
snapshot_stub 0
bash "$MQ_ROOT/jobs/$QID15/job.sh" >/dev/null 2>&1
[ -n "$QID15" ] && [ -e "$MQ_ROOT/jobs/$QID15/.done" ]; check "done-marker: job.sh marks itself done on success (XFA-3/XFK-3)" $?
[ "$(cat "$MQ_ROOT/last-save/tsess15" 2>/dev/null)" = "$(sha256sum <(tail -300 "$TRANSCRIPT") | cut -d' ' -f1)" ]; check "done-marker: job.sh records the excerpt hash on success" $?
rm -rf "$MQ_ROOT/jobs/$QID15"

# ── SCR-12: job.sh exits 0 at entry when its own .done already exists (worker died before rm) ──
echo '{"type":"user","message":{"content":"line 18"}}' >> "$TRANSCRIPT"
snapshot_stub 1
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess16" "$TRANSCRIPT" "$HOME/Claude"   # fails -> due job
QID16=$(grep "session=tsess16" "$HLOG" | grep -o "STAGED: .*queue=[^)]*" | sed 's/.*queue=//')
touch "$MQ_ROOT/jobs/$QID16/.done"
SNAP_BEFORE=$(grep -c "^== run" "$SNAP")
snapshot_stub 0
bash "$MQ_ROOT/jobs/$QID16/job.sh" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ] && [ "$(grep -c "^== run" "$SNAP")" -eq "$SNAP_BEFORE" ]; check "scr-12: a job already marked .done exits 0 without running claude" $?
# Match the fd-close on the claude INVOCATION line (the explanatory comment in job.sh
# also contains the token, which made a bare grep vacuous — caught by mutant M19).
grep -q 'prompt.resolved" 8>&-' "$MQ_ROOT/jobs/$QID16/job.sh"; check "scr-4: job.sh closes the lock fd for the claude child" $?
# (Since #99 FR-4 the comparison is a set lookup, `grep -Fxq <hash> <file>`; the
# non-empty guard in front of it is what this cell pins.)
grep -q -- '-n "[0-9a-f]\{64\}" \] && grep -Fxq "[0-9a-f]\{64\}"' "$MQ_ROOT/jobs/$QID16/job.sh"; check "scr-11: job.sh hash check is guarded by a non-empty baked hash" $?
rm -rf "$MQ_ROOT/jobs/$QID16"

# ── STA-3: the three producer branches that only execute when the job vanishes mid-run ──
# (a) success, job gone -> OK "already gone — may have written a duplicate"
snapshot_stub 0 'rm -rf "$MQ_ROOT"/jobs/*sessionend-save*'
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess11" "$TRANSCRIPT" "$HOME/Claude"
grep "session=tsess11" "$HLOG" | grep -q "OK: save completed; replay job was already gone"; check "sta-3a: success with a vanished job logs the possible duplicate" $?
# (b) failure, job gone -> WARN "already gone — the worker replayed it"
echo '{"type":"user","message":{"content":"line 14"}}' >> "$TRANSCRIPT"
snapshot_stub 1 'rm -rf "$MQ_ROOT"/jobs/*sessionend-save*'
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess12" "$TRANSCRIPT" "$HOME/Claude"
grep "session=tsess12" "$HLOG" | grep -q "WARN: save failed but the replay job is already gone"; check "sta-3b: failure with a vanished job says the worker replayed it" $?
# (c) success, cancel fails -> WARN "could not be removed"
echo '{"type":"user","message":{"content":"line 15"}}' >> "$TRANSCRIPT"
snapshot_stub 0 'chmod a-w "$MQ_ROOT/jobs"'
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess13" "$TRANSCRIPT" "$HOME/Claude" 2>/dev/null
chmod u+w "$MQ_ROOT/jobs"
grep "session=tsess13" "$HLOG" | grep -q "WARN: save completed but the replay job could not be removed"; check "sta-3c: a failed cancel is a WARN, not a false OK" $?
rm -rf "$MQ_ROOT"/jobs/*sessionend-save*

# ── Lib: initial delay + cancel + make_due ───────────────────────────────
STAGE=$(mq_new_staging "t-delay"); printf '#!/bin/bash\nexit 0\n' > "$STAGE/job.sh"
mq_enqueue "$STAGE" 30 1800
DJOB="$MQ_ROOT/jobs/$(basename "$STAGE")"
NA=$(sed -n 's/^NEXT_AFTER=//p' "$DJOB/meta"); NOW=$(date +%s)
[ "$NA" -gt $(( NOW + 1700 )) ] && [ "$NA" -le $(( NOW + 1800 )) ]; check "lib: initial delay sets NEXT_AFTER ~1800 s ahead" $?
bash "$WORKER"
[ -d "$DJOB" ]; check "lib: delayed job is skipped by the worker (not due)" $?
mq_defer "$DJOB" 300
NA=$(sed -n 's/^NEXT_AFTER=//p' "$DJOB/meta"); NOW=$(date +%s)
[ "$NA" -gt $(( NOW + 290 )) ] && [ "$NA" -le $(( NOW + 300 )) ]; check "lib: mq_defer re-stamps NEXT_AFTER from now" $?
mq_make_due "$DJOB"
NA=$(sed -n 's/^NEXT_AFTER=//p' "$DJOB/meta"); NOW=$(date +%s)
[ "$NA" -le "$NOW" ] && [ "$NA" -gt $(( NOW - 5 )) ]; check "lib: mq_make_due stamps the job due NOW (not a literal 0; XFA-4)" $?
mq_job_present "$DJOB"; check "lib: mq_job_present sees a live job" $?
# rm failure must be REPORTED (CR-3): make the jobs dir read-only so rm -rf fails.
chmod a-w "$MQ_ROOT/jobs"
if mq_cancel "$DJOB"; then false; else true; fi
check "lib: mq_cancel returns nonzero when the job could not be removed (CR-3)" $?
chmod u+w "$MQ_ROOT/jobs"
mq_cancel "$DJOB"
[ ! -d "$DJOB" ]; check "lib: mq_cancel removes the job" $?
mq_cancel "$DJOB"; check "lib: mq_cancel is idempotent on a missing dir" $?
mq_cancel ""; check "lib: mq_cancel tolerates an empty path" $?
if mq_make_due "$DJOB"; then false; else true; fi
check "lib: mq_make_due reports a consumed job (CR-3)" $?
if mq_job_present "$DJOB"; then false; else true; fi
check "lib: mq_job_present is false for a consumed job" $?
STAGE=$(mq_new_staging "t-empty"); : > "$STAGE/job.sh"
if mq_enqueue "$STAGE" 30; then false; else true; fi
check "lib: mq_enqueue refuses an EMPTY job.sh (SFH-6)" $?
STAGE=$(mq_new_staging "t-lastjob"); printf '#!/bin/bash\nexit 0\n' > "$STAGE/job.sh"
mq_enqueue "$STAGE" 30 && [ -d "$MQ_LAST_JOB" ] && [ "$MQ_LAST_JOB" = "$MQ_ROOT/jobs/$(basename "$STAGE")" ]
check "lib: mq_enqueue exposes the published path in MQ_LAST_JOB (CR-4)" $?
rm -rf "$MQ_LAST_JOB"

# ── Issue #99 (2026-11-23 pre-push review FR-2..FR-5) ────────────────────

# FR-2: PreCompact passes its prompt without a pipe. With the old
# `echo "$PROMPT" | claude`, a prompt larger than the 64 KiB pipe buffer and a
# claude that exits 0 WITHOUT reading all of stdin killed the echo with SIGPIPE;
# pipefail reports the rightmost non-zero status, so the SUCCESSFUL save came back
# as rc 141 and was logged as a failure. (A failing claude's own code wins anyway,
# which is why this cell uses exit 0.)
cp "$HOME/.claude/hooks/precompact-prompt.md" "$SANDBOX/precompact-prompt.md.orig"
head -c 70000 /dev/zero | tr '\0' 'x' >> "$HOME/.claude/hooks/precompact-prompt.md"
printf '#!/bin/bash\nbash "%s/good-stream.sh" /tmp/claude/transcript-excerpt-tsess24-*.txt\nexit 0\n' "$SANDBOX" > "$SANDBOX/bin/claude"; chmod +x "$SANDBOX/bin/claude"
printf '{"transcript_path":"%s","cwd":"%s","session_id":"tsess24","trigger":"auto"}' \
    "$TRANSCRIPT" "$HOME/Claude" | bash "$HOME/.claude/hooks/pre-compact-agent.sh" >/dev/null
if grep "session=tsess24)" "$HLOG" | grep -q "FAIL:"; then false; else grep "session=tsess24)" "$HLOG" | grep -q "OK: claude -p completed"; fi
check "FR-2: a successful precompact save with a >64 KiB prompt is logged OK, not as a failure (no 141)" $?
cp "$SANDBOX/precompact-prompt.md.orig" "$HOME/.claude/hooks/precompact-prompt.md"

# FR-3: the excerpt hash is recorded on a successful live save even when the
# write-ahead replay job could not be staged (read-only jobs dir).
snapshot_stub 0
chmod a-w "$MQ_ROOT/jobs"
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess21" "$TRANSCRIPT" "$HOME/Claude"
chmod u+w "$MQ_ROOT/jobs"
grep -Fxq "$(sha256sum <(tail -300 "$TRANSCRIPT") | cut -d' ' -f1)" "$MQ_ROOT/last-save/tsess21" 2>/dev/null && grep "session=tsess21)" "$HLOG" | grep -q "OK: save completed (no replay job was staged)"
check "FR-3: live success records the hash even when no replay job was staged" $?

# FR-4: a replay of an OLDER excerpt adds its hash to the per-session set and
# keeps the newer one already recorded (it used to overwrite it).
mkdir -p "$MQ_ROOT/last-save"; echo "newer-hash-already-recorded" > "$MQ_ROOT/last-save/tsess20"
snapshot_stub 1
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess20" "$TRANSCRIPT" "$HOME/Claude"   # fails -> job due now
snapshot_stub 0
bash "$WORKER"
grep -Fxq "newer-hash-already-recorded" "$MQ_ROOT/last-save/tsess20" && grep -Fxq "$(sha256sum <(tail -300 "$TRANSCRIPT") | cut -d' ' -f1)" "$MQ_ROOT/last-save/tsess20"
check "FR-4: replay adds its hash and keeps the newer one" $?
CUR_HASH=$(sha256sum <(tail -300 "$TRANSCRIPT") | cut -d' ' -f1)
# Cap: a set of 25 older hashes plus this save's hash is rewritten to the last 20,
# ending with this save's hash.
for i in $(seq 1 25); do echo "filler-hash-$i"; done > "$MQ_ROOT/last-save/tsess25"
snapshot_stub 0
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess25" "$TRANSCRIPT" "$HOME/Claude"
EXPECT25=$( { seq 7 25 | sed 's/^/filler-hash-/'; echo "$CUR_HASH"; } )
[ "$(cat "$MQ_ROOT/last-save/tsess25")" = "$EXPECT25" ]
check "FR-4: the hash set keeps the newest 20 (oldest dropped), current hash last" $?
# Skip: an excerpt whose hash sits anywhere in the set (not just the last line) is
# not saved again.
{ echo "filler-a"; echo "$CUR_HASH"; echo "filler-b"; } > "$MQ_ROOT/last-save/tsess26"
SNAP_BEFORE26=$(grep -c "^== run" "$SNAP")
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess26" "$TRANSCRIPT" "$HOME/Claude"
grep "session=tsess26" "$HLOG" | grep -q "SKIP: excerpt unchanged" && [ "$(grep -c "^== run" "$SNAP")" -eq "$SNAP_BEFORE26" ]
check "FR-4: an excerpt whose hash is anywhere in the set is skipped (no claude run)" $?

# FR-5: a claude that itself exits 75 must not be read as a replay "yield"
# (which defers without counting an attempt): without the job's .yield marker the
# worker counts it as an ordinary failed attempt (review CR-1, XFK-3).
snapshot_stub 1
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess22" "$TRANSCRIPT" "$HOME/Claude"   # fails -> job due now
QID22=$(grep "session=tsess22" "$HLOG" | grep -o "STAGED: .*queue=[^)]*" | sed 's/.*queue=//')
snapshot_stub 75
RUNS22=$(grep -c "^== run" "$SNAP")
bash "$WORKER"
grep -q "^ATTEMPTS=1$" "$MQ_ROOT/jobs/$QID22/meta" 2>/dev/null && [ "$(grep -c "^== run" "$SNAP")" -eq $(( RUNS22 + 1 )) ]
check "FR-5: sessionend job: claude ran and its exit 75 counts as a failed attempt, not a yield" $?
rm -rf "${MQ_ROOT:?}/jobs/$QID22"
snapshot_stub 1
printf '{"transcript_path":"%s","cwd":"%s","session_id":"tsess23","trigger":"auto"}' \
    "$TRANSCRIPT" "$HOME/Claude" | bash "$HOME/.claude/hooks/pre-compact-agent.sh" >/dev/null
PJOB23=$(grep -l "tsess23-retry" "$MQ_ROOT"/jobs/*precompact-save*/prompt.txt 2>/dev/null | head -1 | xargs -r dirname)
[ -n "$PJOB23" ] && sed -i 's/^NEXT_AFTER=.*/NEXT_AFTER=0/' "$PJOB23/meta"
snapshot_stub 75
RUNS23=$(grep -c "^== run" "$SNAP")
bash "$WORKER"
grep -q "^ATTEMPTS=1$" "$PJOB23/meta" 2>/dev/null && [ "$(grep -c "^== run" "$SNAP")" -eq $(( RUNS23 + 1 )) ]
check "FR-5: precompact job: claude ran and its exit 75 counts as a failed attempt, not a yield" $?
[ -n "$PJOB23" ] && rm -rf "$PJOB23"

# SL-5: a skipped (unchanged) excerpt refreshes the set's age, so the worker's
# 30-day prune never drops the set of a session that is still being resumed.
echo "$CUR_HASH" > "$MQ_ROOT/last-save/tsess33"; touch -d '40 days ago' "$MQ_ROOT/last-save/tsess33"
snapshot_stub 0
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess33" "$TRANSCRIPT" "$HOME/Claude"
[ -n "$(find "$MQ_ROOT/last-save/tsess33" -mmin -5)" ]; check "SL-5: a skip refreshes the hash set's age" $?

# TA-2: job.sh's set lookup finds a hash anywhere in the set, not just the last line:
# a due replay whose excerpt hash sits in the MIDDLE of the set runs no claude and is
# dequeued.
snapshot_stub 1
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess27" "$TRANSCRIPT" "$HOME/Claude"   # fails -> job due now
QID27=$(grep "session=tsess27)" "$HLOG" | grep -o "STAGED: .*queue=[^)]*" | sed 's/.*queue=//')
{ echo "filler-a"; echo "$CUR_HASH"; echo "filler-b"; } > "$MQ_ROOT/last-save/tsess27"
snapshot_stub 0
RUNS27=$(grep -c "^== run" "$SNAP")
bash "$WORKER"
[ "$(grep -c "^== run" "$SNAP")" -eq "$RUNS27" ] && [ ! -d "$MQ_ROOT/jobs/$QID27" ]
check "TA-2: job.sh finds a hash in the middle of the set (no claude run, job dequeued)" $?

# TA-4: the replay path's write keeps the newest 20 (oldest dropped), like the live path.
snapshot_stub 1
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess28" "$TRANSCRIPT" "$HOME/Claude"   # fails -> job due now
for i in $(seq 1 25); do echo "filler-hash-$i"; done > "$MQ_ROOT/last-save/tsess28"
snapshot_stub 0
bash "$WORKER"
EXPECT28=$( { seq 7 25 | sed 's/^/filler-hash-/'; echo "$CUR_HASH"; } )
[ "$(cat "$MQ_ROOT/last-save/tsess28")" = "$EXPECT28" ]; check "TA-4: replay write keeps the newest 20, oldest dropped, current hash last" $?

# TA-5 / SL-2: a live hash write that fails is logged (WARN) and the save still counts.
chmod a-w "$MQ_ROOT/last-save"
snapshot_stub 0
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess29" "$TRANSCRIPT" "$HOME/Claude"
chmod u+w "$MQ_ROOT/last-save"
grep "session=tsess29)" "$HLOG" | grep -q "WARN: save completed but its excerpt hash could not be recorded" && grep "session=tsess29)" "$HLOG" | grep -q "OK: save completed"
check "TA-5: a failed live hash write is logged as WARN and the save still completes" $?

# CR-4: an unreadable hash file aborts the write (WARN) instead of silently shrinking
# the set to just the new hash.
echo "older-hash" > "$MQ_ROOT/last-save/tsess30"; chmod a-r "$MQ_ROOT/last-save/tsess30"
snapshot_stub 0
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess30" "$TRANSCRIPT" "$HOME/Claude"
chmod u+r "$MQ_ROOT/last-save/tsess30"
grep "session=tsess30)" "$HLOG" | grep -q "WARN: save completed but its excerpt hash could not be recorded" && [ "$(cat "$MQ_ROOT/last-save/tsess30")" = "older-hash" ]
check "CR-4: an unreadable hash file is left intact and the failed write is logged" $?

# SL-3: the replay path logs a failed hash write to the hook log (run.log is deleted
# on success, so it cannot carry the evidence).
snapshot_stub 1
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess31" "$TRANSCRIPT" "$HOME/Claude"   # fails -> job due now
chmod a-w "$MQ_ROOT/last-save"
snapshot_stub 0
bash "$WORKER"
chmod u+w "$MQ_ROOT/last-save"
grep "session=tsess31)" "$HLOG" | grep -q "WARN: replay completed but its excerpt hash could not be recorded"
check "SL-3: a failed replay hash write is logged to the hook log" $?

# TA-6: the precompact replay passes its prompt through a file. With a >64 KiB prompt
# and a claude that exits 0 without reading stdin, the old `sed | claude` gave 141
# (pipefail) and counted a failed attempt; now the job succeeds and is dequeued.
cp "$HOME/.claude/hooks/precompact-prompt.md" "$SANDBOX/precompact-prompt.md.orig"
head -c 70000 /dev/zero | tr '\0' 'x' >> "$HOME/.claude/hooks/precompact-prompt.md"
snapshot_stub 1
printf '{"transcript_path":"%s","cwd":"%s","session_id":"tsess32","trigger":"auto"}' \
    "$TRANSCRIPT" "$HOME/Claude" | bash "$HOME/.claude/hooks/pre-compact-agent.sh" >/dev/null
cp "$SANDBOX/precompact-prompt.md.orig" "$HOME/.claude/hooks/precompact-prompt.md"
PJOB32=$(grep -l "tsess32-retry" "$MQ_ROOT"/jobs/*precompact-save*/prompt.txt 2>/dev/null | head -1 | xargs -r dirname)
[ -n "$PJOB32" ] && sed -i 's/^NEXT_AFTER=.*/NEXT_AFTER=0/' "$PJOB32/meta"
printf '#!/bin/bash\nbash "%s/good-stream.sh" "%s/excerpt.txt"\nexit 0\n' "$SANDBOX" "$PJOB32" > "$SANDBOX/bin/claude"; chmod +x "$SANDBOX/bin/claude"
bash "$WORKER"
[ -n "$PJOB32" ] && [ ! -d "$PJOB32" ] && [ ! -d "$MQ_ROOT/failed/$(basename "$PJOB32")" ]
check "TA-6: precompact replay with a >64 KiB prompt and a non-reading claude succeeds (no 141)" $?

# CR-1 (root fix): exit 75 counts as a yield only with the job's .yield marker. A job
# that returns 75 without it (as claude, or run-consolidation.sh passing claude's code
# through, could) is an ordinary failed attempt.
STAGE=$(mq_new_staging "t-75-nomarker"); printf '#!/bin/bash\nexit 75\n' > "$STAGE/job.sh"
mq_enqueue "$STAGE" 30
J75="$MQ_ROOT/jobs/$(basename "$STAGE")"
bash "$WORKER"
grep -q "^ATTEMPTS=1$" "$J75/meta" 2>/dev/null && ! grep "$(basename "$STAGE")" "$MQ_LOGFILE" | grep -q "yielded"
check "CR-1: exit 75 without the .yield marker is a failed attempt, not a yield" $?
rm -rf "$J75"

# XFA-1: a STALE .yield marker (a worker that died after a yield, before its
# cleanup) must not turn a later real exit 75 into a yield: the worker clears the
# marker before each attempt.
STAGE=$(mq_new_staging "t-75-stale"); printf '#!/bin/bash\necho ran >> "$(dirname "$0")/ran.txt"\nexit 75\n' > "$STAGE/job.sh"
mq_enqueue "$STAGE" 30
JST="$MQ_ROOT/jobs/$(basename "$STAGE")"
touch "$JST/.yield"
bash "$WORKER"
grep -q "^ran$" "$JST/ran.txt" 2>/dev/null && grep -q "^ATTEMPTS=1$" "$JST/meta" 2>/dev/null && [ ! -e "$JST/.yield" ] && ! grep "$(basename "$STAGE")" "$MQ_LOGFILE" | grep -q "yielded"
check "XFA-1: a stale .yield marker is cleared before the attempt (real 75 counts as a failure)" $?
rm -rf "$JST"

# XFK-1: a job cancelled DURING its attempt (a yielded replay whose live save then
# finished and removed it) is not logged as a failed attempt. Simulated by a job
# that marks its yield and removes its own directory before exiting 75.
STAGE=$(mq_new_staging "t-cancel-mid"); printf '#!/bin/bash\nD="$(cd "$(dirname "$0")" && pwd)"\ntouch "$D/.yield"\nrm -rf "$D"\nexit 75\n' > "$STAGE/job.sh"
mq_enqueue "$STAGE" 30
JCM=$(basename "$STAGE")
bash "$WORKER"
grep "$JCM" "$MQ_LOGFILE" | grep -q "cancelled during its attempt" && ! grep "$JCM" "$MQ_LOGFILE" | grep -q "WARN"
check "XFK-1: a job cancelled mid-attempt is logged as cancelled, not as a failed attempt" $?

# XFK-2: if the hash path is a DIRECTORY, the write must fail loudly (mv -T), not
# move the temp file inside it and report success.
mkdir -p "$MQ_ROOT/last-save/tsess34"
snapshot_stub 0
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess34" "$TRANSCRIPT" "$HOME/Claude"
grep "session=tsess34)" "$HLOG" | grep -q "WARN: save completed but its excerpt hash could not be recorded"
check "XFK-2: a hash path that is a directory makes the write fail with a WARN" $?
rm -rf "$MQ_ROOT/last-save/tsess34"

# ── Limits review 2026-12-24 ─────────────────────────────────────────────
# precompact SID: run the PreCompact hook for one invented session, stdout shown.
precompact() {
    printf '{"transcript_path":"%s","cwd":"%s","session_id":"%s","trigger":"auto"}' "$TRANSCRIPT" "$HOME/Claude" "$1" \
        | bash "$HOME/.claude/hooks/pre-compact-agent.sh"
}

# HL-02: claude ends normally (exit 0) but the memory server never came up. That is
# a FAIL, the excerpt is not recorded as saved, and the replay job stays.
echo '{"type":"user","message":{"content":"line 40"}}' >> "$TRANSCRIPT"
MEMORY_STATUS=failed; snapshot_stub 0
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess40" "$TRANSCRIPT" "$HOME/Claude"
QID40=$(grep "session=tsess40)" "$HLOG" | grep -o "STAGED: .*queue=[^)]*" | sed 's/.*queue=//')
grep "session=tsess40)" "$HLOG" | grep -q "FAIL: claude -p exit=4 (stdout=FAULT.*memory server failed"
check "HL-02: sessionend: exit 0 without a memory server is logged as FAIL with the reason" $?
[ -n "$QID40" ] && [ -d "$MQ_ROOT/jobs/$QID40" ] && [ ! -e "$MQ_ROOT/last-save/tsess40" ]
check "HL-02: sessionend: the replay job stays and no hash is recorded" $?
bash "$WORKER"
grep -q "^ATTEMPTS=1$" "$MQ_ROOT/jobs/$QID40/meta" 2>/dev/null; check "HL-02: a replay with the same fault counts as a failed attempt" $?
precompact tsess41 >/dev/null
grep "session=tsess41)" "$HLOG" | grep -q "FAIL: claude -p exit=4" && [ ! -e /tmp/claude/last-memory-save-tsess41.txt ] \
    && grep -q "tsess41-retry" "$MQ_ROOT"/jobs/*precompact-save*/prompt.txt
check "HL-02: precompact: same fault is a FAIL, queued, and sets no debounce stamp" $?
MEMORY_STATUS=connected; snapshot_stub 0
sed -i 's/^NEXT_AFTER=.*/NEXT_AFTER=0/' "$MQ_ROOT"/jobs/*/meta
bash "$WORKER"
[ -z "$(ls "$MQ_ROOT/jobs")" ] && [ -e "$MQ_ROOT/last-save/tsess40" ]; check "HL-02: once the server is back, both replays succeed" $?

# Write-ahead before a compaction (2026-12-27): the replay job is on disk before claude
# starts, so a shutdown or a cancelled compaction in the middle leaves something to redo.
echo '{"type":"user","message":{"content":"line 60"}}' >> "$TRANSCRIPT"
snapshot_stub 0 'ls "$MQ_ROOT"/jobs/*/prompt.txt > "$SNAPDIR/jobs-during.txt" 2>/dev/null'
precompact tsess60 >/dev/null
grep -q "precompact-save" "$SANDBOX/jobs-during.txt" && [ -z "$(ls "$MQ_ROOT/jobs")" ]
check "WA: precompact: the job exists while claude runs and is gone after a success" $?
# Killed in the middle: every process of the save gets TERM, as at a shutdown.
snapshot_stub 0 'touch "$SNAPDIR/started"; sleep 20'; rm -f "$SANDBOX/started"
export -f precompact; export TRANSCRIPT
setsid bash -c 'precompact tsess61' >/dev/null 2>&1 & KPID=$!
for _ in $(seq 100); do [ -e "$SANDBOX/started" ] && break; sleep 0.1; done
pkill -TERM -s "$KPID"; wait "$KPID" 2>/dev/null   # the session, not the group: timeout makes a group of its own
J61=$(echo "$MQ_ROOT"/jobs/*precompact-save*)
[ -d "$J61" ] && [ "$(sed -n 's/^NEXT_AFTER=//p' "$J61/meta")" -gt "$(( $(date +%s) + 3600 ))" ]
check "WA: precompact: killed by TERM, the job stays, and waits long enough for a second compaction" $?
for _ in $(seq 50); do grep -q "killed by SIGTERM.*session=tsess61)" "$HLOG" && break; sleep 0.1; done   # its trap runs after its child is gone
grep "session=tsess61)" "$HLOG" | grep -q "killed by SIGTERM.*replay job is queued"; check "WA: precompact: the log says that it will be redone" $?
snapshot_stub 0; RUNS61=$(grep -c "^== run" "$SNAP"); sed -i 's/^NEXT_AFTER=.*/NEXT_AFTER=0/' "$J61/meta"; cp -r "$J61" "$SANDBOX/j61"
bash "$WORKER"
[ ! -d "$J61" ] && [ "$(grep -c "^== run" "$SNAP")" -eq $(( RUNS61 + 1 )) ]; check "WA: precompact: the killed save is redone" $?
# A killed attempt leaves its gate count beside the excerpt; the next one must not inherit it.
cp -r "$SANDBOX/j61" "$J61"; echo '[1, 0, 9]' > "$J61/excerpt.stream.gate"
snapshot_stub 0 'ls "$MQ_ROOT"/jobs/*/excerpt.stream.gate > "$SNAPDIR/gate-during.txt" 2>/dev/null'
bash "$WORKER"
[ -e "$SANDBOX/gate-during.txt" ] && [ ! -s "$SANDBOX/gate-during.txt" ]; check "gate: a killed attempt's count is gone before the next run starts" $?
# A second compaction that read every line of the job's text leaves nothing to redo.
again() { # again RANGE: put the killed job back with this range, compact once more; is the job still there?
    rm -rf "$J61"; cp -r "$SANDBOX/j61" "$J61"; sed -i 's/^NEXT_AFTER=.*/NEXT_AFTER=9999999999/' "$J61/meta"; echo "$1" > "$J61/range"
    rm -f /tmp/claude/last-memory-save-tsess61.txt; precompact tsess61 >/dev/null; [ -d "$J61" ]
}
snapshot_stub 0; N61=$(wc -l < "$TRANSCRIPT")
if again "1 $N61"; then false; else true; fi; check "WA: precompact: a later save of the same lines cancels the old job" $?
again "1 $((N61 + 1))"; check "WA: precompact: not when the job reaches further" $?
again "0 $N61"; check "WA: precompact: not when the job begins earlier" $?
echo "someone-else-retry" > "$SANDBOX/j61/session"; again "1 $N61"; check "WA: precompact: not a job of another session" $?
echo "tsess61-retry" > "$SANDBOX/j61/session"
sed -i 's/"totalLines":.*$/"totalLines":999}}}'"'"'/' "$SANDBOX/good-stream.sh"; again "1 $N61"; check "WA: precompact: not when that save had not read everything" $?
[ "$(ls "$MQ_ROOT/jobs" | wc -l)" -eq 1 ]; check "WA: precompact: but its own job is gone, or the save would be made twice" $?
sed -i 's/"totalLines":999}}}/"totalLines":'"'"'"$((n+1))"'"'"'}}}/' "$SANDBOX/good-stream.sh"
if again "1 $N61"; then false; else true; fi; check "WA: precompact: (the stand-in reads everything again)" $?
cp "$TRANSCRIPT" "$SANDBOX/t.orig"; for i in $(seq 90); do printf '{"type":"user","message":{"content":"%s"}}\n' "$(head -c 7000 /dev/zero | tr '\0' 'm')"; done >> "$TRANSCRIPT"
again "1 $N61"; check "WA: precompact: not when older messages did not fit into that save" $?
cp "$SANDBOX/t.orig" "$TRANSCRIPT"; rm -rf "$J61"
# A save is skipped only when next to nothing is new since the last one, however recent that is.
snapshot_stub 0; precompact tsess62 >/dev/null; precompact tsess62 >/dev/null
grep "session=tsess62)" "$HLOG" | grep -c "skip_saves=true" | grep -qx 1; check "debounce: a second compaction with nothing new skips the save" $?
for i in $(seq 40); do echo '{"type":"user","message":{"content":"new"}}'; done >> "$TRANSCRIPT"
precompact tsess62 >/dev/null
grep "session=tsess62)" "$HLOG" | tail -4 | grep -q "skip_saves=false"; check "debounce: forty new lines are saved, though the last save was a moment ago" $?
cp "$SANDBOX/t.orig" "$TRANSCRIPT"
# Instructions of a cancelled compaction must not reach the next one.
rm -f /tmp/claude/compact-instructions-tsess63*.txt
snapshot_stub 0 'W=$(sed -n "s|.* \\(/var/tmp/claude-save-[A-Za-z0-9]*\\)/compact-instructions-.*|\\1|p" "$SNAPDIR/last-stdin.txt"); echo "STALE" > "$W/compact-instructions-tsess63.txt"; touch "$SNAPDIR/started"; sleep 20'; rm -f "$SANDBOX/started"
setsid bash -c 'precompact tsess63' >/dev/null 2>&1 & KPID=$!
for _ in $(seq 100); do [ -e "$SANDBOX/started" ] && break; sleep 0.1; done
pkill -TERM -s "$KPID"; wait "$KPID" 2>/dev/null
for _ in $(seq 50); do grep -q "killed by SIGTERM.*session=tsess63)" "$HLOG" && break; sleep 0.1; done; sleep 0.3
[ -z "$(ls /tmp/claude/compact-instructions-tsess63*.txt 2>/dev/null)" ] && [ -z "$(ls -d /var/tmp/claude-save-* 2>/dev/null | xargs -r -I{} sh -c 'ls {} | grep tsess63')" ]; check "a cancelled compaction leaves no instructions behind" $?
rm -rf "${MQ_ROOT:?}"/jobs/*precompact-save*
snapshot_stub 0; precompact tsess64 >/dev/null

# The gate is really passed, and a missing script cannot hold every save back.
GATE60=$(grep -Fx -A1 -- --settings "$SANDBOX/args.txt" | sed -n 2p)
CMD60=$(jq -r '.hooks.PreToolUse[0].hooks[0].command' <<< "$GATE60")
[ "$CMD60" = "$(jq -r '.hooks.Stop[0].hooks[0].command' <<< "$GATE60")" ] && grep -q "check-save-run.py --gate" <<< "$CMD60"; check "gate: one command, before each save and at the end" $?
M60=$(jq -r '.hooks.PreToolUse[0].matcher' <<< "$GATE60")
FREE60=$(for t in Write Edit mcp__memory__add_observations mcp__memory__supersede_observations mcp__memory__create_entities mcp__memory__create_relations mcp__memory__set_observation_metadata mcp__memory__invalidate_relations; do grep -Eqx "$M60" <<< "$t" || echo "$t"; done)
[ -z "$FREE60" ]; check "gate: covers every tool that writes" $?
if grep -Eqx "$M60" <<< "Read" || grep -Eqx "$M60" <<< "mcp__memory__search_nodes"; then false; else true; fi; check "gate: reading and searching stay free" $?
bash -c "$(sed 's|check-save-run.py|no-such-script.py|g' <<< "$CMD60")" </dev/null >/dev/null 2>&1; [ $? -ne 2 ]; check "gate: a missing script holds nothing back" $?

# HL-01: the agent writes in a private folder; the hook delivers from there.
snapshot_stub 0 'W=$(sed -n "s|.* \\(/var/tmp/claude-save-[A-Za-z0-9]*\\)/compact-instructions-.*|\\1|p" "$SNAPDIR/last-stdin.txt"); echo "$W" > "$SNAPDIR/workdir.txt"; echo "KEEP-THIS" > "$W/compact-instructions-tsess42.txt"; echo "BRIEF" > "$W/compact-briefing-tsess42.md"'
rm -f /tmp/claude/last-memory-save-tsess42.txt
OUT42=$(precompact tsess42); W42=$(cat "$SANDBOX/workdir.txt")
[ "$OUT42" = "KEEP-THIS" ] && [ "$(cat /tmp/claude/compact-briefing-tsess42.md 2>/dev/null)" = "BRIEF" ]
check "HL-01: instructions and briefing written in the private folder are delivered" $?
[ -n "$W42" ] && [ ! -e "$W42" ]; check "HL-01: the private folder is gone afterwards" $?
rm -f /tmp/claude/compact-briefing-tsess42.md

# HL-06: every limit is really passed (args.txt holds one argument per line). The
# line after a flag is its value.
arg() { grep -Fx -A1 -- "$1" "$SANDBOX/args.txt" | sed -n 2p; }
[ "$(arg --permission-mode)" = dontAsk ] && [ "$(arg --tools)" = "Read,Write,Edit" ]; check "HL-06: write mode: dontAsk and three built-in tools" $?
grep -Fxq -- --strict-mcp-config "$SANDBOX/args.txt" && [ "$(arg --mcp-config)" = '{"mcpServers":{"memory":{"command":"true"}}}' ]
check "HL-06: only the memory server" $?
case ",$(arg --allowedTools)," in *",Edit(/$W42/compact-*-tsess42.*),"*) true;; *) false;; esac
check "HL-06: write mode may edit only in its private folder" $?
[ "$(arg --allowedTools | tr ',' '\n' | grep -c .)" -eq 10 ]; check "HL-06: Read, eight memory tools and that one rule are allowed, nothing else" $?
for rule in 'mcp__memory__delete_*' 'mcp__claude-artifacts__*' 'Edit(//home/**)' 'Edit(//tmp/**)' 'Read(~/.claude.json*)' 'Read(~/.claude/.credentials.json)'; do
    arg --disallowedTools | tr ',' '\n' | grep -Fxq -- "$rule"; check "HL-06: denied: $rule" $?
done
# Claude Code attaches a file named as @/path after a blank or at a line start.
no_mention() { ! grep -Eq "(^|[[:space:]\"'(])@" "$SANDBOX/last-stdin.txt" && [ -s "$SANDBOX/last-stdin.txt" ]; }
no_mention; check "the prompt before compaction names no file with @" $?
snapshot_stub 0 'echo "${ENABLE_TOOL_SEARCH:-unset} ${CLAUDE_LIFECYCLE_AGENT:-unset}" > "$SNAPDIR/env.txt"'
echo '{"type":"user","message":{"content":"line 43"}}' >> "$TRANSCRIPT"
bash "$HOME/.claude/hooks/sessionend-save.sh" "tsess43" "$TRANSCRIPT" "$HOME/Claude"
[ "$(arg --tools)" = Read ] && ! arg --allowedTools | grep -q Edit; check "HL-06: read mode has Read only and no edit rule" $?
[ "$(cat "$SANDBOX/env.txt")" = "false 1" ]; check "tool search is off (memory tools load in full), recursion guard is on" $?
no_mention; check "the session-end prompt names no file with @" $?

# A timeout still reaches claude, and leaves neither a stream nor a private folder.
snapshot_stub 0 'sed -n "s|.*\\(/var/tmp/claude-save-[A-Za-z0-9]*\\)/compact-instructions-.*|\\1|p" "$SNAPDIR/last-stdin.txt" > "$SNAPDIR/workdir.txt"; echo $$ > "$SNAPDIR/pid.txt"; sleep 30'
cp "$TRANSCRIPT" "$SANDBOX/t44.jsonl"; T0=$(date +%s)
timeout -k 5 2 bash "$HOME/.claude/hooks/save-agent-claude.sh" write tsess44 "$SANDBOX/t44.jsonl" < "$HOME/.claude/hooks/precompact-prompt.md" >/dev/null; rc=$?
[ "$rc" -eq 124 ] && [ $(( $(date +%s) - T0 )) -lt 6 ] && ! kill -0 "$(cat "$SANDBOX/pid.txt")" 2>/dev/null; check "timeout: rc 124 and claude is gone" $?
[ ! -e "$SANDBOX/t44.stream" ] && [ -s "$SANDBOX/workdir.txt" ] && [ ! -e "$(cat "$SANDBOX/workdir.txt")" ]; check "timeout: nothing left behind" $?

# ── Second review 2026-12-24 (HM) ────────────────────────────────────────
rm -rf "$MQ_ROOT"/jobs/*
sessionend() { bash "$HOME/.claude/hooks/sessionend-save.sh" "$1" "$TRANSCRIPT" "$HOME/Claude"; }
# overlap SID HOOK HOOK SIGN: two runs of one session at once. claude in the first run
# waits until the log shows SIGN for the second one, so each needs its files while the
# other one works and cleans up.
overlap() {
    local sid="$1" first second
    cat > "$SANDBOX/bin/claude" <<STUB
#!/bin/bash
p=\$(sed -n 's/.*[Rr]ead the transcript excerpt at: //p')
if mkdir "$SANDBOX/first-$sid" 2>/dev/null; then
    for _ in \$(seq 60); do [ -e "$SANDBOX/go-$sid" ] && break; sleep 0.25; done
fi
[ -s "\$p" ] || exit 9
bash "$SANDBOX/good-stream.sh" "\$p"
STUB
    "$2" "$sid" >/dev/null & first=$!
    for _ in $(seq 40); do [ -d "$SANDBOX/first-$sid" ] && break; sleep 0.25; done
    "$3" "$sid" >/dev/null & second=$!
    for _ in $(seq 40); do [ "$(grep "session=$sid)" "$HLOG" | grep -c "$4")" -ge "$5" ] && break; sleep 0.25; done
    touch "$SANDBOX/go-$sid"
    wait "$first" "$second"
    [ "$(grep "session=$sid)" "$HLOG" | grep -cE "OK: (claude -p|save) completed")" -eq 2 ] \
        && ! grep "session=$sid)" "$HLOG" | grep -q FAIL && ! ls /tmp/claude/transcript-excerpt-"$sid"* >/dev/null 2>&1
}
echo '{"type":"user","message":{"content":"line 50"}}' >> "$TRANSCRIPT"
overlap tsess50 precompact precompact "OK: claude -p" 1; check "HM-01: two compactions of one session at once: both saved, no FAIL, no file left" $?
overlap tsess51 sessionend sessionend "STAGED" 2; check "HM-01: two ends of one session at once: both saved, no FAIL, no file left" $?
overlap tsess52 precompact sessionend "OK: save" 1; check "HM-01: a session that ends during its own compaction: both saved" $?

rm -rf "$MQ_ROOT"/jobs/*
# HM-02: /tmp is full: `tail` leaves a cut copy there and exits 1, /home has room.
cat > "$SANDBOX/bin/tail" <<'STUB'
#!/bin/bash
case "$(readlink /proc/$$/fd/1)" in
    /tmp/claude/transcript-excerpt-*) /usr/bin/tail "$@" | head -n 6; echo "tail: write error: No space left on device" >&2; exit 1;;
esac
exec /usr/bin/tail "$@"
STUB
chmod +x "$SANDBOX/bin/tail"; hash -r; snapshot_stub 0
RUNS=$(grep -c "^== run" "$SNAP")
sessionend tsess53 2>/dev/null; J53=$(echo "$MQ_ROOT"/jobs/*sessionend-save*)
grep "session=tsess53)" "$HLOG" | grep -q "FAIL: transcript could not be copied"; check "HM-02: sessionend: a cut copy is a FAIL" $?
[ "$(grep -c "^== run" "$SNAP")" -eq "$RUNS" ] && [ ! -e "$MQ_ROOT/last-save/tsess53" ]; check "HM-02: sessionend: no agent runs on it, no hash is recorded" $?
cmp -s "$J53/excerpt.jsonl" <(/usr/bin/tail -300 "$TRANSCRIPT") && [ "$(sed -n 's/^NEXT_AFTER=//p' "$J53/meta")" -le "$(date +%s)" ]; check "HM-02: sessionend: the replay job holds the whole excerpt and is due" $?
OUT54=$(precompact tsess54 2>/dev/null); J54=$(echo "$MQ_ROOT"/jobs/*precompact-save*)
grep "session=tsess54)" "$HLOG" | grep -q "FAIL: transcript could not be copied" && [ -n "$OUT54" ] && [ "$(grep -c "^== run" "$SNAP")" -eq "$RUNS" ]; check "HM-02: precompact: a cut copy is a FAIL, the fallback text is delivered, no agent runs" $?
cmp -s "$J54/excerpt.jsonl" <(/usr/bin/tail -400 "$TRANSCRIPT") && [ ! -e /tmp/claude/last-memory-save-tsess54.txt ]; check "HM-02: precompact: the replay job holds the whole excerpt, no debounce stamp" $?
bash "$WORKER"; [ -z "$(ls "$MQ_ROOT/jobs")" ] && [ "$(grep -c "^== run" "$SNAP")" -eq $(( RUNS + 2 )) ]; check "HM-02: both replays succeed" $?
rm -f "$SANDBOX/bin/tail"; hash -r
STAGE=$(mq_new_staging "t-empty"); : > "$STAGE/excerpt.jsonl"
printf '#!/bin/bash\nbash "$HOME/.claude/hooks/save-agent-claude.sh" read tsess55 "$(dirname "$0")/excerpt.jsonl" <<< save\n' > "$STAGE/job.sh"
mq_enqueue "$STAGE" 30; bash "$WORKER"
grep -q "^ATTEMPTS=1$" "$MQ_LAST_JOB/meta" 2>/dev/null && grep -q "excerpt is empty" "$MQ_LAST_JOB/run.log"; check "HM-02: a replay on an empty transcript fails, the job stays" $?
rm -rf "$MQ_LAST_JOB"

# HM-07: a claude that ignores TERM is killed after the grace period, and the log says how far a stopped run got.
grep "session=tsess44)" "$HLOG" | grep -q "WARN: stopped by TERM: FAULT: run checked"; check "HM-07: the verdict of a stopped run is logged" $?
printf '#!/bin/bash\ntrap "" TERM\necho $$ > "%s/pid56.txt"\nsleep 30\n' "$SANDBOX" > "$SANDBOX/bin/claude"; cp "$TRANSCRIPT" "$SANDBOX/t56.jsonl"
timeout -k 2 2 bash "$HOME/.claude/hooks/save-agent-claude.sh" read tsess56 "$SANDBOX/t56.jsonl" <<< save >/dev/null 2>&1; rc=$?
sleep 0.5; [ "$rc" -eq 137 ] && ! kill -0 "$(cat "$SANDBOX/pid56.txt")" 2>/dev/null; check "HM-07: a claude that ignores TERM is killed" $?
kill -9 "$(cat "$SANDBOX/pid56.txt")" 2>/dev/null

# HL-03: the same for a replay, through the job.sh that each hook writes.
rm -rf "$MQ_ROOT"/jobs/*; snapshot_stub 1
echo '{"type":"user","message":{"content":"line 58"}}' >> "$TRANSCRIPT"
sessionend tsess58; precompact tsess59 >/dev/null
printf '#!/bin/bash\ntrap "" TERM\necho $$ > "%s/pid58.txt"\nsleep 30\n' "$SANDBOX" > "$SANDBOX/bin/claude"
for kind in sessionend precompact; do
    rm -f "$SANDBOX/pid58.txt"
    timeout -k 2 2 bash "$MQ_ROOT"/jobs/*"$kind"-save*/job.sh >/dev/null 2>&1; rc=$?
    sleep 0.5; [ "$rc" -eq 137 ] && [ -s "$SANDBOX/pid58.txt" ] && ! kill -0 "$(cat "$SANDBOX/pid58.txt")" 2>/dev/null; check "HL-03: $kind replay: a claude that ignores TERM is killed" $?
    kill -9 "$(cat "$SANDBOX/pid58.txt")" 2>/dev/null
done
rm -rf "$MQ_ROOT"/jobs/*

# HM-08: no private folder can be made: the rows are saved, without the right to write files.
printf '#!/bin/bash\ncase "$*" in *claude-save-*) exit 1;; esac\nexec /usr/bin/mktemp "$@"\n' > "$SANDBOX/bin/mktemp"; chmod +x "$SANDBOX/bin/mktemp"; hash -r
snapshot_stub 0; precompact tsess57 >/dev/null
grep "session=tsess57)" "$HLOG" | grep -q "OK: claude -p completed" && grep "session=tsess57)" "$HLOG" | grep -q "WARN: no private folder in /var/tmp" && [ "$(arg --tools)" = Read ]; check "HM-08: without /var/tmp the save still runs, read-only" $?
rm -f "$SANDBOX/bin/mktemp"; hash -r

echo "---"
echo "RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
