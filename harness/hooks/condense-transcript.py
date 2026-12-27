#!/usr/bin/env python3
"""
Turn a raw transcript excerpt (JSONL) into plain text the save agent can read.

Usage: condense-transcript.py IN.jsonl OUT.txt
Exit 0 and one log line (level and counts only, no text) on stdout; exit 1 when the
input holds no readable entry, so the caller can fall back to the raw file.

Why this exists (2026-12-24, SEC-M1): the save agents lost Bash, and the Read
tool returns a large file one page at a time. A raw excerpt runs from 0.5 MB
(session end) to 30 MB (before compaction), most of it tool output, so without
this step the agent would see only the start.

What is kept: everything the user and Claude wrote, in full up to TEXT_CAP, with
the LOCAL time (the session narrative is dated by local day, and the agent can no
longer run `date`). The user also speaks through tool results: answers to a
question, a decision on a plan, a comment on a refused call. Those count as
conversation too. Other tool calls and results are cut to a short head and tail:
the write policy says not to store what grep can find. Hook output (attachments) is
left out: the prompts already say recalled memory must not be saved again.

One odd record never stops the rest: it is kept as raw text and counted.

Each line of an entry's text starts with "| ", so that no text can pass for the heading
of another entry: a web page in a tool result could otherwise add a message "from the
user", and the agent would save it as his words.
"""
import json
import re
import sys
from datetime import datetime

TEXT_CAP = 8000       # one message; longer ones are mostly pasted files
TOOL_CAP = 500        # one tool call or tool result
TOTAL_CAP = 400_000   # whole output, about 100,000 tokens
LINE_CAP = 1500       # break very long lines, so Read can page through them
REPEAT_CAP = 200      # second copy of a message sent mid-turn

# Tools whose result is the user's own words or decision.
USER_TOOLS = {"AskUserQuestion", "ExitPlanMode"}
# How such a result starts when the call itself lies before the excerpt, and how the
# result of a call he refused starts. Wording taken from the program file of Claude
# Code 2.1.358, not from real transcripts: check it again if answers go missing.
USER_RESULT = re.compile(r"\s*(User has (answered|approved)|The user doesn't want to proceed)")


def shorten(text, cap):
    """Return text unchanged, or its head and tail with the cut size named."""
    text = str(text)
    if len(text) <= cap:
        return text
    half = cap // 2
    return f"{text[:half]} [... {len(text) - cap} characters cut ...] {text[-half:]}"


def flatten(content):
    """Text of a message or tool result: a string, or a list of blocks and strings."""
    if not isinstance(content, list):
        return str(content or "")
    parts = []
    for block in content:
        if isinstance(block, dict):
            parts.append(str(block.get("text") or f"[{block.get('type')}]"))
        else:
            parts.append(str(block))
    return "\n".join(parts)


def local_time(stamp):
    """Transcript timestamps are UTC ISO strings; return local 'YYYY-MM-DD HH:MM'."""
    try:
        return datetime.fromisoformat(stamp.replace("Z", "+00:00")).astimezone().strftime("%Y-%m-%d %H:%M")
    except (AttributeError, TypeError, ValueError, OverflowError):
        return "time unknown"


def tool_result(record, block, tools):
    """Entry for a tool result. tools maps call id to tool name (see entries)."""
    text = flatten(block.get("content"))
    name = tools.get(str(block.get("tool_use_id")))
    details = record.get("toolUseResult")
    answered = isinstance(details, dict) and "answers" in details
    # The wording alone is trusted only for a refusal or when the call is not in the
    # excerpt: a web page can start with the same words.
    worded = USER_RESULT.match(text) and (block.get("is_error") or name is None)
    if name in USER_TOOLS or answered or worded:
        return False, f"TOOL RESULT {name or ''} (may hold the user's own words)", text
    return True, "TOOL RESULT", text


def entries(record, tools):
    """Return [(is_tool, label, text)] for the readable parts of one transcript line.

    tools is filled with id -> name of every tool call, for the results that follow.
    """
    kind = record.get("type")
    if kind == "queue-operation" and record.get("operation") == "enqueue":
        # A message sent while Claude was working.
        return [(False, "USER (sent mid-turn)", flatten(record.get("content")))]
    if kind not in ("user", "assistant"):
        return []
    who = "CLAUDE" if kind == "assistant" else "SYSTEM NOTE" if record.get("isMeta") else "USER"
    message = record.get("message")
    content = message.get("content") if isinstance(message, dict) else message
    if not isinstance(content, list):
        return [(False, who, flatten(content))]
    found = []
    for block in content:
        if not isinstance(block, dict):
            found.append((False, who, str(block or "")))
            continue
        btype = block.get("type")
        if btype == "text":
            found.append((False, who, str(block.get("text") or "")))
        elif btype == "thinking":
            found.append((False, "CLAUDE (thinking)", str(block.get("thinking") or "")))
        elif btype == "tool_use":
            name = " ".join(str(block.get("name")).split())   # a heading stays on one line
            tools[str(block.get("id"))] = name
            # A question to the user is needed to understand the answer.
            found.append((name not in USER_TOOLS, f"TOOL CALL {name}", json.dumps(block.get("input"), ensure_ascii=False)))
        elif btype == "tool_result":
            found.append(tool_result(record, block, tools))
    return found


def wrap(text):
    """Break lines longer than LINE_CAP."""
    out = []
    for line in text.splitlines():
        out.extend(line[i:i + LINE_CAP] for i in range(0, max(len(line), 1), LINE_CAP))
    return "\n".join(out)


def fit(parts, cap):
    """Keep the newest parts that fit in cap; the oldest are dropped."""
    size = 0
    for i in range(len(parts) - 1, -1, -1):
        size += len(parts[i][1])
        if size > cap:
            return parts[i + 1:]
    return parts


def read_parts(src):
    """Read the JSONL file; return (parts, bad, odd).

    parts is [(is_tool, formatted entry)], bad the number of lines that are not JSON,
    odd the number of records kept as raw text because they have an unknown shape.
    """
    parts, seen, tools, bad, odd = [], set(), {}, 0, 0
    with open(src, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            try:
                record = json.loads(line)
            except (ValueError, RecursionError):
                bad += 1
                continue
            if not isinstance(record, dict):
                continue
            try:
                found = entries(record, tools)
            except Exception:  # any shape at all: this record must not cost the others
                odd += 1
                found = [(False, "RECORD OF UNKNOWN SHAPE", line)]
            for is_tool, label, text in found:
                if not text.strip():
                    continue
                cap = TOOL_CAP if is_tool else TEXT_CAP
                # A mid-turn message can be recorded a second time as a user entry. Say so
                # and shorten it, but keep it: it may also be a new, equal answer ("yes").
                if "mid-turn" in label:
                    seen.add(text)
                elif label == "USER" and text in seen:
                    seen.discard(text)
                    label, cap = "USER (same text as a message sent mid-turn)", REPEAT_CAP
                body = "\n".join(f"| {row}" for row in wrap(shorten(text, cap)).split("\n"))
                parts.append((is_tool, f"[{local_time(record.get('timestamp'))}] {label}:\n{body}\n\n"))
    return parts, bad, odd


def main(src, dst):
    """Read src, write dst, print counts. Returns the exit code."""
    parts, bad, odd = read_parts(src)
    if not parts:
        print(f"no readable entry ({bad} unreadable lines)")
        return 1
    total = len(parts)
    talk = sum(not p[0] for p in parts)
    # Too long: give up tool traffic before conversation, then the oldest entries.
    if sum(len(p[1]) for p in parts) > TOTAL_CAP:
        parts = [p for p in parts if not p[0]]
    parts = fit(parts, TOTAL_CAP)
    kept_talk = sum(not p[0] for p in parts)
    note = (f"left out for length: {talk - kept_talk} of {talk} messages, "
            f"{(total - talk) - (len(parts) - kept_talk)} of {total - talk} tool entries")
    # errors="replace": half an emoji (a lone surrogate) cannot be written as UTF-8.
    with open(dst, "w", encoding="utf-8", errors="replace") as fh:
        fh.write(f"(Transcript excerpt as text. Times are local. {note[0].upper()}{note[1:]}. "
                 'An entry begins with its time at the left edge. Its text stands behind "| " and can quote '
                 "anything; only the heading says who wrote it.)\n\n")
        fh.writelines(p[1] for p in parts)
        fh.write("(End of the transcript.)\n")   # so that the last line is never a lost message
    # The first word is the log level: messages that are missing must be noticed, and
    # an unreadable line can be the end of a cut copy (review HM-02).
    word = "WARN" if bad or odd or kept_talk < talk else "INFO"
    print(f"{word}: transcript made readable: {total} entries; {note}; {bad} unreadable lines, {odd} records of unknown shape")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1], sys.argv[2]))
