#!/usr/bin/env python3
"""
Judge a finished save-agent run from the event stream claude printed, and, with
--gate, hold the running agent back until it has read the whole transcript.

Usage: check-save-run.py STREAM EXCERPT "TOOL TOOL ..."
       check-save-run.py --gate STREAM EXCERPT UNTIL      (a hook; see gate)
  STREAM   output of `claude -p --output-format stream-json --verbose`
  EXCERPT  the transcript text the agent had to read
  TOOLs    the memory tools it was allowed, without the mcp__memory__ prefix
Stdout: one line (INFO, WARN or FAULT, counts and tool names only), then the
agent's closing text. Exit 0 when the run counts as a save, 1 when it does not.

Why this exists (review 2026-12-24, HL-02): claude exits 0 when the conversation
ended normally, also if the memory server never started or every save was refused.
The callers would then cancel the replay job and the memories would be gone.

An agent that read the transcript and found nothing worth saving is NOT a fault.
Once at least one save went through, a later problem is only a WARN: a replay
would store the rows that did arrive a second time. A run that saved nothing and
left more than half of the transcript unread is a fault too (review HM-05): no row
can be stored twice, and the newest messages are at the end.

Why the gate exists (2026-12-27): the prompts say to read on, but 28 of 57 saves
before a compaction stopped after a few pages, ended normally and had saved something,
so nothing repeated them. What they had not read was lost.
"""
import json
import os.path
import sys
import time
from pathlib import Path

PREFIX = "mcp__memory__"
LOOKUPS = {"search_nodes", "open_nodes"}   # every other allowed tool writes
HELD = "Not yet: lines "   # start of the gate's message; a call it held back is not a failed call
MAX_STUCK = 3   # messages in a row without a newly read line before the gate lets go


def load_events(path):
    """Return (events, other): the JSON objects, and the start of any other text."""
    events, other = [], ""
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            try:
                event = json.loads(line)
            except ValueError:
                other = (other + line)[:300]
                continue
            if isinstance(event, dict):
                events.append(event)
    return events, other


def same_file(a, b):
    """Whether two paths name the same file. Every replay's excerpt is called excerpt.txt."""
    return os.path.realpath(str(a)) == os.path.realpath(str(b))


def tool_calls(events):
    """Return ([(name, input, worked)] for each call that got a result, names of held calls)."""
    asked, done, held = {}, [], []
    for event in events:
        message = event.get("message")
        content = message.get("content") if isinstance(message, dict) else None
        for block in content if isinstance(content, list) else []:
            if not isinstance(block, dict):
                continue
            if block.get("type") == "tool_use":
                asked[block.get("id")] = (block.get("name") or "", block.get("input") or {})
            elif block.get("type") == "tool_result" and block.get("tool_use_id") in asked:
                name, args = asked.pop(block["tool_use_id"])
                if block.get("is_error") and HELD in str(block.get("content")):
                    held.append(name)
                else:
                    done.append((name, args, not block.get("is_error")))
    return done, held


def unread_lines(events, excerpt):
    """Return (numbers of the transcript lines that no Read call returned, total).

    Read returns a long file in pages and names the lines of each in the event's
    tool_use_result; without that information the answer is ([], 0). Its total counts
    the empty line after the last line break, but no page contains that one.
    """
    seen, total = set(), 0
    for event in events:
        details = event.get("tool_use_result")
        page = details.get("file") if isinstance(details, dict) else None
        if not isinstance(page, dict) or not same_file(page.get("filePath"), excerpt):
            continue
        start, count = page.get("startLine"), page.get("numLines")
        if isinstance(start, int) and isinstance(count, int) and isinstance(page.get("totalLines"), int):
            total = page["totalLines"]
            seen.update(range(start, start + count))
    return [n for n in range(1, total) if n not in seen], total


def first_gap(missing):
    """Return the first and last number of the first unbroken stretch in a sorted list."""
    end = next((n for n, m in zip(missing, missing[1:]) if m != n + 1), missing[-1])
    return missing[0], end


def gate(stream, excerpt, until):
    """Hook before each save and at the end of the run. Returns the exit code.

    2 holds the agent back and tells it on stderr which lines to read next; 0 lets it
    go on. It lets go once every line was read, and in two cases before that, because
    a save from part of the transcript is better than none; the final check then names
    what is missing:
      - after MAX_STUCK messages in a row that read nothing new. Several calls in one
        message count once.
      - after UNTIL (seconds since 1970), so that a slow run still has time to save.
    STREAM is the file claude is still writing. A crash here gives exit 1, which holds
    nothing back.
    """
    if time.time() > float(until):
        return 0
    events, _ = load_events(stream)
    missing, total = unread_lines(events, excerpt)
    if not total:   # no page read yet, so Read has not named the total either
        with open(excerpt, encoding="utf-8", errors="replace") as fh:
            total = sum(1 for _ in fh)
        missing = list(range(1, total + 1))
    if not missing:
        return 0
    said = [e.get("message") for e in events if e.get("type") == "assistant"]
    message = (isinstance(said[-1], dict) and said[-1].get("id") or len(said)) if said else 0
    state = Path(f"{stream}.gate")
    try:
        last_left, last_message, stuck = json.loads(state.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        last_left, last_message, stuck = None, None, 0
    if last_left is None or len(missing) < last_left:
        stuck = 1
    elif message != last_message:
        stuck += 1
    state.write_text(json.dumps([len(missing), message, stuck]), encoding="utf-8")
    if stuck > MAX_STUCK:
        return 0
    start, end = first_gap(missing)
    print(f"{HELD}{start} to {end} of the transcript ({total} lines) have not been read. Read {excerpt} "
          f"from offset {start} on, page by page. When you have read every line, go on, and use what you read "
          "in all you write. Do not repeat saves that already went through.", file=sys.stderr)
    return 2


def judge(events, excerpt, allowed):
    """Return (problems, saved, failed, pages): what went wrong, and the counts."""
    init = next((e for e in events if e.get("subtype") == "init"), {})
    result = next((e for e in reversed(events) if e.get("type") == "result"), None)
    calls, held = tool_calls(events)
    memory = [(n.removeprefix(PREFIX), ok) for n, _, ok in calls if n.startswith(PREFIX)]
    writes = [ok for n, ok in memory if n not in LOOKUPS]
    pages = sum(ok for n, args, ok in calls
                if n == "Read" and same_file(args.get("file_path"), excerpt))
    problems = []
    if result is None or result.get("is_error"):
        problems.append("no normal end of the run in its output")
    status = next((s.get("status") for s in init.get("mcp_servers") or [] if s.get("name") == "memory"), "absent")
    # A call that worked proves the server is there, whatever it reported at the start.
    if status != "connected" and not any(ok for _, ok in memory):
        problems.append(f"memory server {status}")
    if memory and not any(ok for _, ok in memory):
        problems.append(f"all {len(memory)} memory calls failed")
    if not all(writes):
        problems.append(f"{writes.count(False)} of {len(writes)} save calls failed")
    refused = {d.get("tool_name", "") for d in (result or {}).get("permission_denials") or []}
    # claude lists a call that the gate held back as denied, too.
    refused = sorted(refused & {PREFIX + t for t in allowed} - set(held))
    if refused:
        problems.append("refused although allowed: " + ", ".join(refused))
    if not pages:
        problems.append("the transcript was never read")
    if not any(writes) and any(n.startswith(PREFIX) for n in held):
        problems.append("a save was held back until everything was read, and never made")
    return problems, writes.count(True), writes.count(False), pages


def main(stream, excerpt, allowed):
    """Print the verdict and the closing text; return the exit code."""
    events, other = load_events(stream)
    problems, saved, failed, pages = judge(events, excerpt, allowed.split())
    missing, total = unread_lines(events, excerpt)
    # More than half, not "any": a small error in the line count must not make every
    # run without a save repeat for days.
    left = len(missing)
    if left * 2 > total and not saved:
        problems.append("most of the transcript was not read and nothing was saved")
    # Failed save calls followed by successful ones are usually a corrected mistake,
    # and saves that arrived must not be replayed: WARN, not FAULT.
    word = "INFO" if not problems else "WARN" if saved else "FAULT"
    # Otherwise, read in part is a loss, but no reason for a replay: say so.
    # WARN, not FAULT, when nothing is known: if Read ever stops naming its lines, every
    # quiet session would otherwise be replayed for days.
    if left or (pages and not total):
        word = "WARN" if word == "INFO" else word
        problems.append("{} of {} transcript lines were not read (first {} to {})".format(left, total, *first_gap(missing))
                        if left else "how much of the transcript was read is not known")
    counts = f"{pages} transcript pages read, {saved} save calls done, {failed} failed"
    print(f"{word}: run checked: {counts}" + (f"; {'; '.join(problems)}" if problems else ""))
    # Without a result event, claude's error may be plain text (a login problem, say).
    print(next((str(e.get("result") or "") for e in reversed(events) if e.get("type") == "result"), other))
    return 1 if word == "FAULT" else 0


if __name__ == "__main__":
    sys.exit(gate(*sys.argv[2:5]) if sys.argv[1] == "--gate" else main(*sys.argv[1:4]))
