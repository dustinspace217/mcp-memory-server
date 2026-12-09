#!/usr/bin/env python3
"""
resume_gap.py — should a `source == "resume"` SessionStart RELOAD its context?

Shared by the four SessionStart loader hooks (load-l0-context, load-continuity-
thread, load-inflight-roster, load-episodic-autobiography). Importable from a
sibling hook with a bare `import resume_gap` because Python puts the running
script's own directory first on sys.path — no packaging, no PYTHONPATH. The
hooks guard that import: if this file is missing or broken they fall back to
"every resume reloads", never to a crash (QA 2026-09-14, CR-2).

# Why this exists (2026-09-14, Dustin: "good idea. Do it. Apply it to the other
# harnesses too.")
Every loader skipped its reload whenever Claude Code said the session was a
resume, on the theory that a resumed session already carries its context. True
for a ten-minute resume. False for the case that actually happened: a session
started 2026-09-08 and resumed on 09-14 still carried a six-day-old in-flight
roster. The skip is now conditional: a resume reloads when THIS hook last
loaded THIS session more than STALE_SECONDS ago, or never.

# What the clock measures (QA 2026-09-14, CR-7 / SLA-3 — stated, not hidden)
Time since this hook's last FULL LOAD of the session (startup, clear, compact,
or a stale resume), NOT time since the user was last active. A seven-hour
sitting with no compaction, then Ctrl+C and `--resume`, reloads everything into
a context that already holds it. That is the benign direction (a duplicate,
never a stale skip) and compaction re-records the marker, which bounds it. An
activity clock (a marker touch from a UserPromptSubmit hook) is the upgrade if
the duplicate cost is ever observed; it is deliberately not built yet.

# The sibling window (QA 2026-09-14, CR-1 / TA-1 / SLA-1 — a real defect)
Claude Code runs all matching SessionStart hooks in parallel, and settings.json
registers ~50 l0-context chunks plus 9 autobiography chunks as SEPARATE
processes. Each asks stale_resume and, on the reload path, records the load.
Without a window the first sibling to record makes every later sibling read a
marker aged ~0 s and skip: a stale resume reloaded a random subset of chunks
(confirmed: 8 concurrent chunks, chunk 0 skipped). So a marker younger than
SIBLING_WINDOW is read as "a sibling of this very start already decided to
reload; reload too". The only false positive is a human resuming within the
window of a full load, which costs one duplicate. A NEGATIVE age (marker in the
future: a wall-clock step backwards after suspend/resume or an NTP fix) is
younger than the window too, so it also reloads instead of skipping until the
clock catches up (TA-10 / SLA).

# Why a marker file rather than the transcript's mtime
Whether Claude Code writes the transcript BEFORE firing SessionStart on resume
is unverified, and a wrong guess there fails silently in the direction this
module exists to fix. A marker the hook writes itself is deterministic.

# State layout
~/.claude/hooks/state/lastload-<hook>.json  ->  {"<session_id>": <epoch seconds>}
One file PER HOOK so the parallel loaders never drop each other's entries; two
SESSIONS starting in the same instant can still race one file, which loses one
entry and costs one extra reload (benign, accepted).

# Failure contract
Hooks must never block session start. Every filesystem error is caught, logged
to stderr, and resolved toward RELOAD (an extra context injection) rather than
toward a silent stale skip. A stale-resume reload announces itself
(stale_banner) and writes one line to hook-execution.log, so the field can
show whether STALE_SECONDS is right (directive 6: act loudly).

Tabs, matching the hooks that import this (the autobiography hook is the
directory's one 4-space file).
"""

import datetime as _dt
import json
import os
import sys
import time
from pathlib import Path

# Default marker directory. Resolved at CALL time (state_dir=None below), not bound
# at definition time, so a test can redirect it by reassigning STATE_DIR (TA-8).
STATE_DIR = Path.home() / ".claude" / "hooks" / "state"

# The shared hook log that session-health-check.py already scans; one line per
# stale-resume reload lands here so the corrective path is never silent.
HOOK_LOG = Path.home() / ".claude" / "hooks" / "hook-execution.log"

# A resume older than this reloads (measured from the last full load, see above).
STALE_SECONDS = 6 * 3600

# A marker younger than this means a sibling process of the SAME session start
# wrote it; reload too. 30 s is far beyond the fan-out spread of ~60 interpreter
# start-ups and far below any human resume gap worth skipping.
SIBLING_WINDOW = 30

# Bounded growth (Power of Ten rule 3): entries older than this are pruned on
# every write, and the file is capped at MAX_ENTRIES newest sessions. The cap is
# shared with non-interactive `claude -p` sessions (wake, consolidation); heavy
# traffic can evict an idle interactive entry, which costs one reload (SLA-6).
KEEP_SECONDS = 30 * 86400
MAX_ENTRIES = 500


def _state_path(hook, state_dir):
	"""The marker file for one hook. `hook` is a short label ("inflight-roster")."""
	return Path(state_dir if state_dir is not None else STATE_DIR) / f"lastload-{hook}.json"


def _read_entries(path):
	"""Parse a marker file into {session_id: epoch}. A missing file is an empty
	dict; anything unparsable or of the wrong shape raises, and the caller decides
	the direction (stale_resume -> reload; record_load -> start fresh)."""
	if not path.exists():
		return {}
	with path.open("r", encoding="utf-8") as fh:
		data = json.load(fh)
	if not isinstance(data, dict):
		raise ValueError(f"{path}: expected a JSON object, got {type(data).__name__}")
	return data


def _session_id(payload):
	"""The payload's session_id, or None when it is absent or not a string."""
	sid = payload.get("session_id") if isinstance(payload, dict) else None
	return sid if isinstance(sid, str) and sid else None


def load_age(payload, hook, now=None, state_dir=None):
	"""Seconds since this hook last recorded a full load of this session, or None
	when there is no usable record (never recorded, unreadable state, no
	session_id). A negative value means the marker is in the future. Read-only."""
	sid = _session_id(payload)
	if sid is None:
		return None
	now = time.time() if now is None else now
	try:
		last = _read_entries(_state_path(hook, state_dir)).get(sid)
	except (OSError, ValueError) as e:
		print(f"resume_gap[{hook}]: state unreadable, treating as never loaded: {e}", file=sys.stderr)
		return None
	# A JSON boolean also passes this isinstance (True == 1): it would read as epoch 1,
	# i.e. very stale -> reload. Harmless, so no extra guard (TA-10).
	if not isinstance(last, (int, float)):
		return None
	return now - last


def _is_stale(age):
	"""The decision rule on an observed age (None = no usable record)."""
	return age is None or age < SIBLING_WINDOW or age >= STALE_SECONDS


def _banner_for(age):
	"""The one-line corrective-reload header for an observed age."""
	if age is None:
		reason = "no record of a prior load"
	elif age < SIBLING_WINDOW:
		reason = f"last load {age:.1f} s ago (sibling process of this same start)"
	else:
		reason = f"last load {age / 3600:.1f} h ago"
	return f"STALE RESUME: {reason}; reloaded."


def stale_check(payload, hook, now=None, state_dir=None):
	"""(stale, banner) from ONE marker read — the form the hooks call.

	`stale` is True when a resume should RELOAD (skip the resume shortcut), False
	to skip; `banner` is the header to prefix on the reload path ("" otherwise).
	Decision and description come from the same read on purpose: with two reads a
	sibling process could record in between and the banner would say "sibling
	process of this same start" for a resume that was really 7 h stale, corrupting
	the very signal the log exists to calibrate (cross-family review 2026-09-14).
	No session_id -> (False, ""): the marker can't be keyed, so the hook keeps its
	original behaviour (skip). Never recorded / unreadable -> stale: the age is
	unknown, and unknown resolves toward reload. Age inside SIBLING_WINDOW
	(including negative) -> stale: a sibling of this start already reloads.
	"""
	if _session_id(payload) is None:
		return False, ""
	age = load_age(payload, hook, now=now, state_dir=state_dir)
	stale = _is_stale(age)
	return stale, (_banner_for(age) if stale else "")


def stale_resume(payload, hook, now=None, state_dir=None):
	"""True when a resume should RELOAD; False to skip. The decision half of
	stale_check, kept for tests and one-shot callers."""
	return stale_check(payload, hook, now=now, state_dir=state_dir)[0]


def stale_banner(payload, hook, now=None, state_dir=None):
	"""The corrective-reload header for the CURRENT marker age ("" without a
	session_id). Read-only; the matching hook-execution.log line is written by
	record_load(banner=...) AFTER the load succeeds, so a load that then fails
	never logs "reloaded". Prefer stale_check in hooks (one read)."""
	if _session_id(payload) is None:
		return ""
	return _banner_for(load_age(payload, hook, now=now, state_dir=state_dir))


def _log_reload(hook, sid, banner):
	"""Append the stale-resume line to hook-execution.log (the file
	session-health-check.py already scans). Never raises."""
	try:
		stamp = _dt.datetime.now(_dt.timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")
		with HOOK_LOG.open("a", encoding="utf-8") as fh:
			fh.write(f"{stamp} | ResumeGap | {hook}: {banner} (session={sid[:8]})\n")
	except OSError as e:
		print(f"resume_gap[{hook}]: could not write hook-execution.log: {e}", file=sys.stderr)


def record_load(payload, hook, now=None, state_dir=None, banner=""):
	"""Record that `hook` fully loaded this session now. Called by the hook AFTER
	its load succeeded (CR-6: a failed load must not mark the session loaded, or
	the next resume within STALE_SECONDS would skip into a session with no
	context). A non-empty `banner` (from stale_banner) is logged to
	hook-execution.log here, on the success path only. Atomic write (temp file +
	os.replace) so a concurrent reader never sees a torn file; prunes old entries
	and caps the file; a failed write removes its temp file. Never raises. No
	session_id -> no file touched, nothing logged."""
	sid = _session_id(payload)
	if sid is None:
		return
	if banner:
		_log_reload(hook, sid, banner)
	now = time.time() if now is None else now
	path = _state_path(hook, state_dir)
	tmp = path.with_name(f"{path.name}.{os.getpid()}.tmp")
	try:
		path.parent.mkdir(parents=True, exist_ok=True)
		# A process killed between opening its temp file and os.replace leaves
		# `<marker>.<pid>.tmp` behind and nothing else would ever remove it (cross-
		# family review 2026-09-14). Sweep strays older than a minute — a live
		# sibling's temp file is milliseconds old. Wall clock on purpose (not `now`,
		# which tests inject): the file mtimes are real.
		for stray in path.parent.glob(f"{path.name}.*.tmp"):
			try:
				if time.time() - stray.stat().st_mtime > 60:
					stray.unlink()
			except OSError:
				pass                                # gone already, or not ours to remove
		try:
			entries = _read_entries(path)
		except (OSError, ValueError) as e:
			print(f"resume_gap[{hook}]: state unreadable, starting fresh: {e}", file=sys.stderr)
			entries = {}
		entries[sid] = now
		# Prune: drop non-numeric values and entries older than KEEP_SECONDS, then
		# keep only the MAX_ENTRIES newest. Both bounds are explicit so the file
		# cannot grow with the number of sessions ever started.
		kept = {k: v for k, v in entries.items()
		        if isinstance(v, (int, float)) and (now - v) < KEEP_SECONDS}
		if len(kept) > MAX_ENTRIES:
			newest = sorted(kept.items(), key=lambda kv: kv[1], reverse=True)[:MAX_ENTRIES]
			kept = dict(newest)
		try:
			with tmp.open("w", encoding="utf-8") as fh:
				json.dump(kept, fh)
			os.replace(tmp, path)
		finally:
			if tmp.exists():                       # only on a failed dump/replace (CR-12)
				tmp.unlink()
	except OSError as e:
		print(f"resume_gap[{hook}]: could not record load: {e}", file=sys.stderr)
