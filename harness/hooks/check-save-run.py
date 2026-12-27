#!/usr/bin/env python3
"""
Judge a finished save-agent run from the event stream claude printed.

Usage: check-save-run.py STREAM EXCERPT "TOOL TOOL ..."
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
"""
import json
import sys
from pathlib import Path

PREFIX = "mcp__memory__"
LOOKUPS = {"search_nodes", "open_nodes"}   # every other allowed tool writes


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


def tool_calls(events):
    """Return [(name, input, worked)] for each call that got a result."""
    asked, done = {}, []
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
                done.append((name, args, not block.get("is_error")))
    return done


def unread_lines(events, excerpt):
    """Return (missing, total) lines of the transcript that no Read call returned.

    Read returns a long file in pages and names the lines of each in the event's
    tool_use_result; without that information the answer is (0, 0).
    """
    seen, total = set(), 0
    for event in events:
        details = event.get("tool_use_result")
        page = details.get("file") if isinstance(details, dict) else None
        if not isinstance(page, dict) or Path(str(page.get("filePath"))).name != Path(excerpt).name:
            continue
        start, count = page.get("startLine"), page.get("numLines")
        if isinstance(start, int) and isinstance(count, int) and isinstance(page.get("totalLines"), int):
            total = page["totalLines"]
            seen.update(range(start, start + count))
    return max(total - len(seen), 0), total


def judge(events, excerpt, allowed):
    """Return (problems, saved, failed, pages): what went wrong, and the counts."""
    init = next((e for e in events if e.get("subtype") == "init"), {})
    result = next((e for e in reversed(events) if e.get("type") == "result"), None)
    calls = tool_calls(events)
    memory = [(n.removeprefix(PREFIX), ok) for n, _, ok in calls if n.startswith(PREFIX)]
    writes = [ok for n, ok in memory if n not in LOOKUPS]
    pages = sum(ok for n, args, ok in calls
                if n == "Read" and Path(str(args.get("file_path"))).name == Path(excerpt).name)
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
    refused = sorted(refused & {PREFIX + t for t in allowed})
    if refused:
        problems.append("refused although allowed: " + ", ".join(refused))
    if not pages:
        problems.append("the transcript was never read")
    return problems, writes.count(True), writes.count(False), pages


def main(stream, excerpt, allowed):
    """Print the verdict and the closing text; return the exit code."""
    events, other = load_events(stream)
    problems, saved, failed, pages = judge(events, excerpt, allowed.split())
    missing, total = unread_lines(events, excerpt)
    # More than half, not "any": a small error in the line count must not make every
    # run without a save repeat for days.
    if missing * 2 > total and not saved:
        problems.append("most of the transcript was not read and nothing was saved")
    # Failed save calls followed by successful ones are usually a corrected mistake,
    # and saves that arrived must not be replayed: WARN, not FAULT.
    word = "INFO" if not problems else "WARN" if saved else "FAULT"
    # Otherwise, read in part is a loss, but no reason for a replay: say so.
    if missing:
        word = "WARN" if word == "INFO" else word
        problems.append(f"{missing} of {total} transcript lines were not read")
    counts = f"{pages} transcript pages read, {saved} save calls done, {failed} failed"
    print(f"{word}: run checked: {counts}" + (f"; {'; '.join(problems)}" if problems else ""))
    # Without a result event, claude's error may be plain text (a login problem, say).
    print(next((str(e.get("result") or "") for e in reversed(events) if e.get("type") == "result"), other))
    return 1 if word == "FAULT" else 0


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:4]))
