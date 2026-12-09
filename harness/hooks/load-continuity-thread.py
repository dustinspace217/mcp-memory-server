#!/usr/bin/env python3
"""
SessionStart hook: load the per-project CONTINUITY THREAD into Claude's context.

Phase 7.5 of the experiential-texture-continuity plan (mcp-memory-server). The
sibling of load-l0-context.py: where that hook loads the L0 rules + project L1,
THIS hook loads the single "where we left off" thread that the in-context agent
authored at the end of the prior session (Phase 7.3d). The point is continuity —
a fresh instance starts as a *continuation* of the project's arc, not a cold boot.

# What it loads
The most recent active observation on the project's `continuity-thread` entity
(matched by entity_type='continuity-thread' + project, NOT by a brittle name
guess). One observation, authored in-place (superseded on update), so there is
exactly one current thread per project. It is emitted inside its OWN demarcated
block — separate from the L0 rules stream — and explicitly framed as CONTEXT,
not directive, so it orients without competing with the actual rules.

# What it loads beyond the per-project thread
The global SELF-MODEL DIGEST: the single superseded-in-place observation on the
`claude-self-digest` entity (entity_type='self-model-digest') — a distilled,
isolated-audited model of how the agent tends to work. It loads in EVERY non-resume
session (project OR global), in its own demarcated block, BEFORE the project thread.
The plan (Phase 7.4) gated self-record loading behind the isolated AUDIT; digest v1
was isolated-audited clean at authoring. This hook still does NOT bulk-load the raw
introspective/relational obs on `claude-self` — that is the on-demand depth layer;
only the audited digest loads here.

# Why a direct SQLite read (same rationale as load-l0-context.py)
SessionStart fires before MCP servers finish connecting, so reading via the MCP
server would hit "not connected" on first run. Reading memory.db read-only is
race-proof. This is the same narrowly-scoped exception load-l0-context.py makes.

# Why no --chunk machinery (unlike load-l0-context.py)
load-l0 chunks a large dataset across multiple hook entries to beat the 10K-char
stdout cap. The continuity thread is a SINGLE bounded observation (authored to
fit), so one invocation suffices. If a thread ever exceeds the budget it is
truncated-with-a-flag rather than silently cut — a visible failure beats a quiet
one (the same principle behind load-l0's overflow flag).

# Staleness
A silently-stale thread is worse than a cold boot (DEF-7-02): if you haven't
touched a project in weeks, the "where we left off" may no longer reflect reality.
So the block always shows the thread's AGE, and flags it when the age is at or
past STALENESS_DAYS so Claude treats it with appropriate caution.

# Skip-on-resume
On source=="resume" the prior context (BOTH the self-model digest and the project
thread) is already preserved by Claude Code, so re-injecting would duplicate. The
resume branch returns its marker before any fetch, so nothing reloads. Emit a brief
marker instead. EXCEPT a STALE resume (this hook last loaded this session > 6 h ago,
or never -- see resume_gap.py, 2026-09-14): then it reloads in full and leads with a
"STALE RESUME" banner carrying the age.

Indentation note: this file uses TABS to match its sibling load-l0-context.py
(the established convention in ~/.claude/hooks/). That overrides the workspace
"Python → 4 spaces" default in favor of consistency within the hooks directory —
a mixed-indentation hooks dir would be the worse outcome.

Always exits 0. Any failure degrades to a labeled envelope so the
"always inject a valid envelope or nothing" invariant holds.
"""

# Standard library only — a SessionStart hook must run from any python3 with no
# pip dependencies (it runs before anything sets up a virtualenv).
import argparse
import json
import os
import hashlib
import sqlite3
import sys
import time
import traceback
import unicodedata
from datetime import datetime, timezone
from pathlib import Path

# Sibling module (same directory, first on sys.path for a script): decides whether a
# resume is stale enough to reload. GUARDED because this import sits outside main()'s
# always-exit-0 handlers (QA 2026-09-14, CR-2): if the helper is missing or broken,
# fall back to "every resume reloads" -- the helper's own errors-resolve-toward-RELOAD
# contract -- never to a crash that leaves the session with no envelope at all.
try:
	import resume_gap
except Exception as _e:  # noqa: BLE001 -- any import failure, by design
	print(f"load-continuity-thread: resume_gap unavailable ({_e}); resumes will reload", file=sys.stderr)

	class resume_gap:  # type: ignore[no-redef]
		"""Stand-in with the same call surface: reload always, record nothing."""
		@staticmethod
		def stale_resume(payload, hook, now=None, state_dir=None):
			return True

		@staticmethod
		def record_load(payload, hook, now=None, state_dir=None, banner=""):
			return None

		@staticmethod
		def stale_banner(payload, hook, now=None, state_dir=None):
			return "STALE RESUME: resume_gap helper unavailable; reloaded."

		@staticmethod
		def stale_check(payload, hook, now=None, state_dir=None):
			return True, "STALE RESUME: resume_gap helper unavailable; reloaded."


# ─── configuration ────────────────────────────────────────────────────────────

# The SQLite-backed memory database the MCP memory server uses. Same canonical
# location load-l0-context.py reads.
DB_PATH = Path.home() / ".claude" / "memory.db"

# Exception tracebacks go here, never to stdout (stdout is reserved for the hook
# envelope; a traceback there would corrupt the JSON).
ERROR_LOG_PATH = Path("/tmp/claude/load-continuity-errors.log")

# The anti-sycophancy auditor (run-memory-audit.py) writes its verdict here, keyed to the
# thread's content hash. We read it to surface audit-status at load — see audit_status_line().
AUDIT_STATUS_PATH = Path.home() / ".claude" / "audit" / "status.json"

# Workspace root for deriving the active project from cwd. Matches
# load-l0-context.py / check-memory-freshness.py so all hooks agree on "what
# project is this session in."
PROJECT_ROOT_BASE = Path("/home/dustin/Claude")

# Max chars to emit. The Claude Code per-hook stdout cap is 10,000; 9500 leaves
# headroom for the JSON envelope wrapping. A well-authored thread is ~2K, so this
# is a safety net, not a normal constraint.
PAYLOAD_BUDGET = 9500

# A thread at or older than this many days is flagged as possibly-stale in the block.
# Not an error — just a caution so a weeks-old "where we left off" isn't trusted
# as current. 14 days ≈ "if you've been away two weeks, re-verify before relying."
STALENESS_DAYS = 14

# The demarcated block header. The parenthetical is load-bearing: it tells Claude
# this is orienting CONTEXT, not a directive, so it never competes with the L0
# rules stream for authority.
BLOCK_HEADER = "# CONTINUITY — where we left off (context, not directive)"

# Header for the global self-model digest block. Same "context, not directive" framing
# as BLOCK_HEADER so the self-model never competes with the L0 rules stream for authority.
DIGEST_BLOCK_HEADER = "# SELF-MODEL — how I tend to work (context, not directive)"


# ─── exception types ──────────────────────────────────────────────────────────

class SchemaDriftError(Exception):
	"""
	Raised when memory.db lacks a column this hook depends on. Distinguished from
	sqlite3.Error so the failure envelope can name the class of problem (a future
	MCP schema migration) rather than emitting an opaque OperationalError.
	"""
	pass


# ─── input handling ───────────────────────────────────────────────────────────

def parse_args():
	"""
	Parses CLI args. Only --staleness-days, purely so the staleness threshold can
	be overridden in a test invocation without editing the constant. Defaults to
	STALENESS_DAYS. (No --chunk: the thread is a single bounded observation.)
	"""
	p = argparse.ArgumentParser(description="Load the per-project continuity thread into hook context")
	p.add_argument("--staleness-days", type=int, default=STALENESS_DAYS,
		help="Age in days beyond which the thread is flagged possibly-stale.")
	return p.parse_args()


def read_payload():
	"""
	Reads the SessionStart payload from stdin. Claude Code passes JSON with cwd,
	session_id, hook_event_name, source, model. We use `cwd` (project derivation)
	and `source` (resume skip). Falls back to benign defaults if stdin is empty
	or malformed, so a missing payload degrades gracefully instead of crashing.
	"""
	try:
		p = json.load(sys.stdin)
		if not isinstance(p, dict):
			p = {}
	except (json.JSONDecodeError, ValueError):
		p = {}
	p.setdefault("cwd", os.getcwd())
	p.setdefault("source", "unknown")
	return p


# ─── project derivation ───────────────────────────────────────────────────────

def derive_project(cwd):
	"""
	Maps a working directory to a project name, or None for global. Walks up from
	cwd; the first directory under PROJECT_ROOT_BASE is the project.

	  /home/dustin/Claude/mcp-memory-server/src → "mcp-memory-server"
	  /home/dustin/Claude/Voice Prompt          → "voice prompt"  (normalized)
	  /home/dustin/Claude                       → None (global)

	The derived name is NORMALIZED to the same key the MCP server stores:
	normalizeProjectId (index.ts) does trim → toLowerCase → NFC on every
	project-scoped write, so entities.project is always lowercased+NFC. The thread
	query is an exact, case-sensitive `e.project = ?` match, so the read key MUST
	equal the stored key — otherwise a capitalized / spaced / NFD directory name
	(e.g. "Voice Prompt") would never match its stored "voice prompt" and the hook
	would emit a misleading "no thread" note while a thread exists. We mirror
	trim+lower+NFC EXACTLY and deliberately do NOT strip separators (that is
	normalizeEntityName, a different function; the project field keeps spaces and
	hyphens — "voice prompt", "dustin-space").
	"""
	try:
		rel = Path(cwd).resolve().relative_to(PROJECT_ROOT_BASE)
		if rel.parts:
			return unicodedata.normalize("NFC", rel.parts[0].strip().lower())
	except (ValueError, OSError):
		pass
	return None


# ─── schema verification ─────────────────────────────────────────────────────

def verify_schema(conn):
	"""
	Verifies memory.db has the columns this hook reads. Raises SchemaDriftError on
	any missing table/column so a future schema migration produces a clear labeled
	envelope rather than an opaque OperationalError mid-query.

	The f-string interpolation of table names is safe ONLY because the keys are
	hardcoded module literals (SQLite forbids `?` placeholders for table names).
	"""
	expected = {
		"entities": {"id", "entity_type", "project", "superseded_at"},
		"observations": {"entity_id", "content", "superseded_at", "tombstoned_at", "created_at"},
	}
	cur = conn.cursor()
	for table, needed in expected.items():
		cur.execute(f"PRAGMA table_info({table})")
		actual = {row[1] for row in cur.fetchall()}
		if not actual:
			raise SchemaDriftError(f"table not found: {table}")
		missing = needed - actual
		if missing:
			raise SchemaDriftError(f"missing column(s) in {table}: {', '.join(sorted(missing))}")


# ─── thread fetching ──────────────────────────────────────────────────────────

def fetch_thread(conn, project):
	"""
	Returns (content, created_at) for the project's current continuity thread, or
	None if there isn't one.

	Matched by entity_type='continuity-thread' + project (robust — does not depend
	on the exact entity name). The thread is authored superseded-in-place so only
	one active observation should exist; ORDER BY created_at DESC LIMIT 1 is a
	belt-and-suspenders guard that always picks the newest if more than one slips
	through. The "= '' OR IS NULL" pattern accepts both the current '' sentinel
	and a hypothetical future NULL (defensive against a migration changing it).
	"""
	cur = conn.cursor()
	cur.execute("""
		SELECT o.content, o.created_at
		FROM observations o
		JOIN entities e ON o.entity_id = e.id
		WHERE e.entity_type = 'continuity-thread'
		  AND e.project = ?
		  AND (o.superseded_at IS NULL OR o.superseded_at = '')
		  AND (o.tombstoned_at IS NULL OR o.tombstoned_at = '')
		  AND (e.superseded_at IS NULL OR e.superseded_at = '')
		ORDER BY o.created_at DESC
		LIMIT 1
	""", (project,))
	row = cur.fetchone()
	return (row[0], row[1]) if row else None


def fetch_digest(conn):
	"""
	Returns (content, created_at) for the current GLOBAL self-model digest, or None.

	Matched by entity_type='self-model-digest' on a global (project-less) entity — the
	same entity_type-not-name discipline as fetch_thread. Authored superseded-in-place,
	so one active observation should exist; ORDER BY created_at DESC LIMIT 1 is the
	belt-and-suspenders newest-wins guard. All columns read are already covered by
	verify_schema, so no schema bump is needed.
	"""
	cur = conn.cursor()
	cur.execute("""
		SELECT o.content, o.created_at
		FROM observations o
		JOIN entities e ON o.entity_id = e.id
		WHERE e.entity_type = 'self-model-digest'
		  AND (e.project IS NULL OR e.project = '')
		  AND o.content IS NOT NULL AND trim(o.content, char(9)||char(10)||char(13)||' ') != ''
		  AND (o.superseded_at IS NULL OR o.superseded_at = '')
		  AND (o.tombstoned_at IS NULL OR o.tombstoned_at = '')
		  AND (e.superseded_at IS NULL OR e.superseded_at = '')
		ORDER BY o.created_at DESC
		LIMIT 1
	""")
	row = cur.fetchone()
	return (row[0], row[1]) if row else None


# ─── age / staleness ──────────────────────────────────────────────────────────

def thread_age_days(created_at):
	"""
	Returns the thread's age in whole days, or None if created_at can't be parsed.

	created_at is an ISO 8601 UTC string (e.g. '2026-06-03T09:46:54.657Z'). The
	'Z' suffix isn't accepted by datetime.fromisoformat on older Pythons, so we
	normalize it to '+00:00' first. Returns None (rather than raising) on any
	parse failure — a missing age is a cosmetic loss, not a reason to drop the
	whole thread.
	"""
	try:
		iso = created_at.strip().replace("Z", "+00:00")
		dt = datetime.fromisoformat(iso)
		if dt.tzinfo is None:
			dt = dt.replace(tzinfo=timezone.utc)
		delta = datetime.now(timezone.utc) - dt
		return max(0, delta.days)
	except (ValueError, AttributeError):
		return None


# ─── output formatting ────────────────────────────────────────────────────────

def audit_status_line(thread_content):
	"""
	Returns an audit-status line for the loaded thread, read from the anti-sycophancy auditor's
	status.json (written by run-memory-audit.py, keyed to the thread's content hash).

	This is the belt-and-suspenders for the start-before-wrap workflow: a thread written just
	before a new session starts may not have been audited yet, so the LOAD itself must carry the
	verdict — an unaudited OR flagged self-record must never prime a session silently.

	  hash matches + clean      -> "_audit: clean (<date>)_"
	  hash matches + flagged    -> "_⚠️ audit FLAGGED ...; treat self-claims with skepticism_"
	  no status / hash mismatch -> "_audit: UNAUDITED — treat self-claims with extra skepticism_"

	The hash is sha256 of the thread content, identical to run-memory-audit.py's sha(), so the two
	agree on whether THIS exact thread version is the one that was audited.
	"""
	unaudited = "_audit: UNAUDITED — not yet checked by the anti-sycophancy auditor; treat first-person / self-evaluative claims with extra skepticism_"
	try:
		if not AUDIT_STATUS_PATH.exists():
			return unaudited
		st = json.loads(AUDIT_STATUS_PATH.read_text())
		if st.get("threadHash") != hashlib.sha256(thread_content.encode("utf-8")).hexdigest():
			return unaudited  # thread changed since the last audit → not yet re-audited
		date = (st.get("timestamp") or "")[:10]
		if st.get("flagged"):
			summ = (st.get("summary") or "").strip()[:160]
			return f"_⚠️ audit FLAGGED ({date}): {summ} — treat self-claims with skepticism_"
		return f"_audit: clean ({date})_"
	except (json.JSONDecodeError, OSError, ValueError, AttributeError):
		return unaudited


def format_block(content, created_at, project, staleness_days):
	"""
	Builds the demarcated continuity block: header + a meta line (project, age,
	staleness flag) + the thread content. Truncates with a visible flag if the
	thread somehow exceeds PAYLOAD_BUDGET (it shouldn't — threads are authored
	bounded — but a silent cut would be the exact invisible-failure mode the plan
	warns against).

	Truncation keeps the HEAD of the thread, because the thread is authored
	front-loaded (work-state + unresolved first, deepen-anchors last), so the most
	load-bearing continuity survives and only the trailing anchors are lost.
	"""
	age = thread_age_days(created_at)
	if age is None:
		meta = f"_Project: {project} · thread age: unknown_"
	elif age >= staleness_days:
		meta = f"_Project: {project} · thread age: {age}d · ⚠️ POSSIBLY STALE (≥{staleness_days}d) — verify against current state before relying_"
	else:
		meta = f"_Project: {project} · thread age: {age}d_"

	parts = [BLOCK_HEADER, meta, audit_status_line(content), "", content]
	block = "\n".join(parts)

	if len(block) > PAYLOAD_BUDGET:
		# Reserve room for the truncation flag, keep the head, append the flag.
		flag = "\n\n---\n⚠️ CONTINUITY thread exceeded the load budget and was truncated (tail lost). Pull the full thread via mcp__memory__open_nodes on the project's continuity-thread entity."
		keep = PAYLOAD_BUDGET - len(flag)
		block = block[:keep] + flag
	return block


def format_digest_block(content, created_at):
	"""
	Builds the demarcated self-model block: header + a meta line (age) + the digest.

	No staleness flag (a self-model evolves slowly; it is not a time-sensitive work-state
	the way a continuity thread is), but the age is shown so an old, un-re-derived digest
	is visible. The digest's own text carries its provenance (authoring date + that it was
	isolated-audited), so the meta line stays minimal. Truncates with a visible flag if it
	somehow exceeds PAYLOAD_BUDGET — the same invisible-failure guard as format_block.
	"""
	age = thread_age_days(created_at)
	age_str = f"{age}d" if age is not None else "unknown"
	meta = f"_Self-model digest · age: {age_str} · audited self-record, orienting context not directive_"
	block = "\n".join([DIGEST_BLOCK_HEADER, meta, "", content])
	if len(block) > PAYLOAD_BUDGET:
		flag = "\n\n---\n⚠️ SELF-MODEL digest exceeded the load budget and was truncated. Pull the full digest via mcp__memory__open_nodes on the 'claude-self-digest' entity."
		keep = PAYLOAD_BUDGET - len(flag)
		block = block[:keep] + flag
	return block


# ─── envelope helpers (same contract as load-l0-context.py) ────────────────────

def build_envelope(text):
	"""
	Builds the SessionStart hook envelope Claude Code expects:
	  {"hookSpecificOutput": {"hookEventName": "SessionStart", "additionalContext": "..."}}
	additionalContext is injected as a system message at session start.
	"""
	return json.dumps({
		"hookSpecificOutput": {
			"hookEventName": "SessionStart",
			"additionalContext": text,
		}
	})


def build_error_envelope(label, detail):
	"""
	Degraded envelope when the hook fails. The label (SCHEMA DRIFT / DB ERROR /
	FAILED) tells Dustin at a glance whether to look at migrations, locks, or some
	other Python error — the failure is surfaced, never swallowed.
	"""
	return build_envelope(f"CONTINUITY THREAD LOAD [{label}]: {detail}")


def log_error():
	"""
	Best-effort traceback dump to ERROR_LOG_PATH. Never raises — if logging fails
	the envelope still gets written. The traceback is a debugging convenience; the
	envelope is the contract.
	"""
	try:
		ERROR_LOG_PATH.parent.mkdir(parents=True, exist_ok=True)
		with ERROR_LOG_PATH.open("a") as fh:
			fh.write(f"\n--- {datetime.now(timezone.utc).isoformat()} ---\n")
			traceback.print_exc(file=fh)
	except Exception:
		# Intentional: logging is best-effort and must never break context loading.
		pass


# ─── slow-hook self-timing (early warning before the silent timeout) ───────────

# SessionStart hooks are killed at their per-hook timeout (10s) and the kill is SILENT —
# the dropped context isn't reported anywhere a human or the next session sees. A hook
# can't detect its OWN hard hang (dead before it could log), but it CAN flag itself
# creeping toward the cliff: if it ran slow but completed, append a WARN to the log
# session-health-check.py already scans, turning gradual slowness (DB lock, heavy load,
# the weak N100) into a visible early signal instead of an eventual silent drop.
SLOW_HOOK_SECONDS = 4.0
HOOK_EXEC_LOG = Path.home() / ".claude" / "hooks" / "hook-execution.log"


def warn_if_slow(start, hook_name):
	"""Append a WARN to hook-execution.log iff this hook took longer than the 4s soft
	threshold (≈130× its steady-state, so silent in the normal case). Best-effort — a
	logging failure must never affect the hook. LIMIT: only catches slow-but-completing,
	not a hard hang past the 10s kill (that needs external accounting — deferred)."""
	try:
		elapsed = time.monotonic() - start
		if elapsed > SLOW_HOOK_SECONDS:
			ts = datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")
			with HOOK_EXEC_LOG.open("a") as fh:
				fh.write(f"{ts} | {hook_name} | WARN: slow SessionStart hook "
					f"({elapsed:.1f}s > {SLOW_HOOK_SECONDS:.0f}s soft threshold; 10s timeout)\n")
	except Exception:
		pass                                       # surfacing is best-effort, never load-bearing


# ─── entry point ─────────────────────────────────────────────────────────────

def _main_inner(args):
	"""
	The actual loader. Returns the envelope text (or "" to inject nothing).
	Allowed to raise — main() wraps it in typed handlers to preserve exit-0.
	"""
	payload = read_payload()
	source = payload.get("source", "unknown")

	# Resume: prior context is preserved by Claude Code, so re-injecting the
	# thread would duplicate. Emit a brief marker instead of the full block —
	# UNLESS the resume is stale (last loaded > resume_gap.STALE_SECONDS ago, or
	# never): then a duplicate beats a six-day-old thread (2026-09-14, Dustin).
	# The `source == "resume"` test comes FIRST on purpose: compact/clear/startup
	# must always load, whatever the marker says (QA 2026-09-14, TA-2).
	banner = ""
	if source == "resume":
		# One marker read both decides and describes (a second read could see a
		# sibling's record in between and mislabel the reason).
		stale, banner = resume_gap.stale_check(payload, "continuity-thread")
		if not stale:
			return build_envelope("CONTINUITY: resume detected, prior thread + self-model preserved (no reload).")
	# `banner` is the corrective-reload header a stale resume prefixes to its block
	# (directive 6 -- act loudly); "" for every non-resume source.

	if not DB_PATH.exists():
		# Fresh install or DB moved — report it rather than failing silently.
		return build_envelope(f"CONTINUITY: memory.db not found at {DB_PATH}, skipping load.")

	project = derive_project(payload["cwd"])

	# Read-only connection — this hook must never modify the DB. One connection serves
	# both the global self-model digest and the per-project thread.
	conn = sqlite3.connect(f"file:{DB_PATH}?mode=ro", uri=True)
	try:
		verify_schema(conn)
		digest = fetch_digest(conn)
		thread = fetch_thread(conn, project) if project else None
	finally:
		conn.close()

	# Compose the emitted blocks: the GLOBAL self-model digest first (loads in every
	# non-resume session, project or not), then the per-project continuity thread.
	blocks = []
	if digest is not None:
		blocks.append(format_digest_block(digest[0], digest[1]))
	if project:
		if thread is not None:
			blocks.append(format_block(thread[0], thread[1], project, args.staleness_days))
		else:
			# In a project but no thread yet: emit an explicit note so a SHOULD-exist
			# thread that is missing is visible rather than silently absent.
			blocks.append(f"CONTINUITY: no thread authored yet for project '{project}'.")

	# Nothing to emit (global session AND no digest authored yet) -> stay silent rather
	# than add noise to the many sessions Dustin starts from the workspace root.
	# Record the load only now, after every fetch succeeded (QA 2026-09-14, CR-6): a
	# failed load must not mark the session loaded, or the next resume within
	# STALE_SECONDS would skip into a session that never got its thread.
	resume_gap.record_load(payload, "continuity-thread", banner=banner)
	if not blocks:
		return ""
	if banner:
		blocks.insert(0, banner)
	text = "\n\n".join(blocks)
	# Combined-budget guard: this hook is a SINGLE invocation (no --chunk machinery),
	# so the TOTAL additionalContext must fit PAYLOAD_BUDGET. Each block self-truncates,
	# but two near-max blocks could still sum past the 10K stdout cap — keep the head
	# (digest is first, so the self-model survives) and flag the cut so it is never silent.
	if len(text) > PAYLOAD_BUDGET:
		flag = "\n\n---\n⚠️ CONTINUITY+SELF-MODEL load exceeded the budget and was truncated (tail lost)."
		text = text[:PAYLOAD_BUDGET - len(flag)] + flag
	return build_envelope(text)


def main():
	"""
	Hook entry point. Wraps _main_inner in typed exception handlers so the
	"always exit 0" invariant survives every failure mode — a crashing
	SessionStart hook must never block the session from starting.
	"""
	start = time.monotonic()
	envelope_text = None
	try:
		# parse_args() is INSIDE the guard on purpose: argparse calls sys.exit(2)
		# (raising SystemExit) on an unrecognized flag or a non-integer
		# --staleness-days — i.e. a settings.json command-line typo. SystemExit
		# derives from BaseException, NOT Exception, so the broad `except Exception`
		# below does not catch it; without the explicit `except SystemExit` clause a
		# typo'd flag would crash every SessionStart with a nonzero exit and no
		# envelope, breaking the "always exit 0 / failures must be visible" invariant.
		args = parse_args()
		envelope_text = _main_inner(args)
	except SystemExit:
		envelope_text = build_error_envelope(
			"BAD ARGS", "invalid hook argument — check the settings.json command line"
		)
		log_error()
	except SchemaDriftError as exc:
		envelope_text = build_error_envelope("SCHEMA DRIFT", f"memory.db schema mismatch: {exc}")
		log_error()
	except sqlite3.Error as exc:
		envelope_text = build_error_envelope("DB ERROR", f"{type(exc).__name__}: {exc}")
		log_error()
	except Exception as exc:
		envelope_text = build_error_envelope("FAILED", f"{type(exc).__name__}: {exc}")
		log_error()
	finally:
		# "" means inject nothing (e.g. a global session). Content or an error
		# both produce an envelope. None would be a bug — guard it.
		if envelope_text is None:
			envelope_text = build_error_envelope("FAILED", "hook exited without producing an envelope (bug)")
		if envelope_text:
			sys.stdout.write(envelope_text + "\n")
			sys.stdout.flush()
		warn_if_slow(start, "LoadContinuity")
	return 0


# --- review-seat switch (added 2026-11-30, Dustin: "B sounds better") ---------
# The FSO review job starts each seat as its own `claude -p` session. Since its
# v2 design (2026-11-13) a seat is a normal session, so it ran every SessionStart
# hook and carried memory it never uses. Measured 2026-11-30: a seat-like session
# starts at about 101k tokens with this switch, against 220-265k without it.
# The job's seats.py now sets CLAUDE_SKIP_MEMORY_LOAD=1 in each seat's
# environment, and this loader then prints nothing. CLAUDE.md still loads: a
# seat needs the rules, not the memory.
# Why its own variable and not CLAUDE_LIFECYCLE_AGENT (which seats also carry):
# that one is shared with the session-end and pre-compact save agents, and
# changing what THEY load was not part of this decision.
# Alarm budget: a skip is the designed outcome, so it is not logged (a seat
# fires these hooks about 78 times at start; a log line each would be noise).
if __name__ == "__main__":
	import os as _seat_switch_os
	if _seat_switch_os.environ.get("CLAUDE_SKIP_MEMORY_LOAD"):
		sys.exit(0)

if __name__ == "__main__":
	sys.exit(main())
