#!/usr/bin/env python3
"""
SessionStart hook: load MCP memory L0 (and active-project L1) into Claude's context.

Replaces the previous static "you MUST load memory" reminder with content actually
injected into the conversation, removing the bypass path that produced the
2026-05-20 incident where Claude skipped MCP context loading on a "what do you
know about me" query.

Reads memory.db directly via SQLite (NOT via MCP server, which docs warn may not
be connected yet at SessionStart). Output is a `hookSpecificOutput.additionalContext`
JSON envelope.

# Why this script accepts `--chunk=N` and why settings.json has multiple entries

Claude Code caps each hook invocation's stdout at 10,000 characters (verified at
code.claude.com/docs/en/hooks). The cap is per-stdout, not per-envelope-field —
a single invocation can't loop and emit multiple envelopes to escape it. The only
way to inject more than 10K chars at session start is multiple HOOK INVOCATIONS,
which compose per the docs: "When several hooks return additionalContext for the
same event, Claude receives all of the values."

So settings.json declares N SessionStart hook entries, each invoking this script
with a different `--chunk` index. Each invocation is stateless: it walks
observations in a deterministic order (importance desc, then created_at desc),
groups them into chunks that each fit within ~9500 chars, and emits the chunk
matching its index. Invocations past the end of the data emit nothing.

# Why direct SQLite read instead of MCP

Docs warn: "SessionStart and Setup typically fire before servers finish
connecting, so hooks on these events should expect the 'not connected' error on
first run." Direct read at ~/.claude/memory.db is race-proof. This is a narrowly
scoped exception to MCP-is-canonical — every other code path uses MCP normally.

# Skip-on-resume

When source=="resume", prior session context is preserved by Claude Code itself,
so re-injecting L0 would just duplicate what's already there. Chunk 0 emits a
brief skip marker; subsequent chunks stay silent. EXCEPT a STALE resume (this
hook last loaded this session > 6 h ago, or never -- see resume_gap.py,
2026-09-14): then every chunk reloads and chunk 0 leads with a "STALE RESUME"
banner carrying the age.

Always exits 0. Errors degrade to a labeled envelope so the
"always inject a valid envelope or nothing" invariant is preserved.
"""

# Standard library only — hook must run from any python3, no pip deps.
import argparse
import json
import os
import re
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
	print(f"load-l0-context: resume_gap unavailable ({_e}); resumes will reload", file=sys.stderr)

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

# Path to the SQLite-backed memory database the MCP memory server uses.
# Verified via the windows-claude-install-decisions-2026-05-03 memory:
# MEMORY_FILE_PATH=/home/dustin/.claude/memory.db is the canonical location.
DB_PATH = Path.home() / ".claude" / "memory.db"

# Where exception tracebacks go. Stdout is reserved for the hook envelope; if
# we wrote tracebacks there it'd corrupt the JSON.
ERROR_LOG_PATH = Path("/tmp/claude/load-l0-errors.log")

# Statusline overflow flag. The in-context overflow warning (appended to the last
# chunk) reaches only Claude; this flag file is the user-facing route — statusline.sh
# renders it when present. Written/cleared on chunk 0 by update_overflow_flag().
OVERFLOW_FLAG_PATH = Path("/tmp/claude/l0-overflow.flag")

# Per-invocation payload budget. The Claude Code cap on hook output is 10,000
# chars total (stdout). 9500 leaves ~500 chars for the JSON envelope wrapping
# overhead (keys, quotes, escaping) plus a small safety margin.
PAYLOAD_BUDGET = 9500

# Workspace root for deriving the active project name from cwd. Matches
# check-memory-freshness.py for consistency across hooks.
PROJECT_ROOT_BASE = Path("/home/dustin/Claude")

# The memory DB is shared by several harnesses (Claude Code, Codex, Kimi,
# Antigravity, OpenCode). Each write carries the writer's REGISTRATION LABEL
# in observations.source_instance: the MEMORY_INSTANCE_NAME env of that
# harness's MCP registration (~/.claude.json sets 'fedora' for this instance;
# the server stores the literal 'unknown' when the env is unset, which then
# renders as a tag on purpose — a misconfigured writer should be visible).
# Until 2026-09-09 this loader dropped that column, so a Codex-written L0 row
# read exactly like a Claude one and the "treat external-model work as
# claims" rule had nothing to fire on.
# Rows carrying one of local_sources() stay untagged. The reason is SALIENCE, not
# cost: an unlabeled row meaning "mine" makes the foreign tags stand out.
# (Tagging everything would be cheap — only the ~280 rendered L0 + project-L1
# headers pay, ~2.5K chars, a quarter of one chunk. The 2026-09-09 QA pass
# corrected an earlier "~7000 rows" figure here that counted the whole DB.)
# Since 2026-09-10 the label is written at LAUNCH by ~/.local/wrappers/<harness>
# as "<Harness> <model>" (Codex gpt-6-astra, Claude Code claude-fable-5-1, ...),
# so a Claude Code session on another model is visible as such. Remaining gaps:
# a mid-session model change is not reflected (Dustin accepted the rarity),
# and any launch that bypasses PATH still writes the static 'fedora'.
# Labels that mean "written by this instance" (see local_sources()):
#   fedora       — the legacy static label every Claude Code row carried before
#                  2026-09-10, and STILL what a launch that bypasses the wrapper
#                  writes (~/.claude.json and consolidation-mcp.json keep it)
#   Claude Code  — what the wrapper writes when it cannot determine a model
LOCAL_SOURCES = frozenset({"fedora", "Claude Code"})

# Memo for local_sources(): computed once per hook process (author_tag runs
# once per rendered row, ~280 times per chunk; the inputs cannot change inside
# one SessionStart process).
_LOCAL_SOURCES_MEMO = None


def note_session_model(model):
	"""
	Records the model Claude Code reported for THIS session (the SessionStart
	payload's optional `model` field, passed in by main) so that
	local_sources() can add "Claude Code <model>" without depending on
	set-memory-instance-label.py having already rewritten the label file —
	SessionStart hooks run in PARALLEL (docs), so that rewrite races us.
	Same payload, same field, same string the setter writes: no race.
	"""
	global _LOCAL_SOURCES_MEMO
	model = re.sub(r"\[[^\]]*\]$", "", " ".join(str(model or "").split()))  # canonical: no "[1m]"
	if model:
		_LOCAL_SOURCES_MEMO = local_sources() | {f"Claude Code {model}"[:120]}


def local_sources():
	"""
	Returns the set of labels to treat as our own for THIS session.

	LOCAL_SOURCES plus this session's launch-time label, read from the file
	named by $MEMORY_INSTANCE_NAME_FILE (written by ~/.local/wrappers/claude,
	refined by set-memory-instance-label.py, and the same file the memory
	server stamps into every write of this session). So a row written by a
	Claude Code session on ANOTHER model — e.g. "Claude Code claude-opus-5"
	while this session runs Fable — is tagged, which is the point.
	Memoized after the first call (see _LOCAL_SOURCES_MEMO). Unset env, missing
	or empty file → just LOCAL_SOURCES, never an error.
	"""
	global _LOCAL_SOURCES_MEMO
	if _LOCAL_SOURCES_MEMO is not None:
		return _LOCAL_SOURCES_MEMO
	own = set(LOCAL_SOURCES)
	label_path = os.environ.get("MEMORY_INSTANCE_NAME_FILE", "").strip()
	if label_path:
		try:
			# Same reduction the server applies on read (one line, one-space, 120
			# chars): the own-set must equal what the server actually stamped.
			label = " ".join(Path(label_path).read_text().split())[:120]
		except OSError:
			label = ""  # deliberate: an unreadable label file is not a load failure
		if label:
			own.add(label)
	_LOCAL_SOURCES_MEMO = own
	return own

# Header reminder appended to chunk 0 only. Items that aren't in the DB but
# Claude should be aware of at session start. Kept short — counts against
# chunk 0's budget.
CHUNK0_HEADER_NOTE = (
	"_Briefly state what's loaded and any warnings before responding. "
	"Anti-sycophancy file at ~/.claude/projects/-home-dustin-Claude/memory/"
	"feedback_anti_sycophancy_system.md — re-read if relational or strategic "
	"work follows. Code changes → run the Post-Coding Process (CLAUDE.md). "
	"A `[L0 · Label]` header = written under another harness's registration "
	"label, not this instance: treat as a claim to verify._"
)


# ─── exception types ──────────────────────────────────────────────────────────

class SchemaDriftError(Exception):
	"""
	Raised when memory.db schema doesn't have a column this script depends on.
	Distinguished from sqlite3.Error so the failure envelope can name the
	specific class of problem (schema migration vs lock contention vs other).
	"""
	pass


# ─── input handling ───────────────────────────────────────────────────────────

def parse_args():
	"""
	Parses CLI args.

	--chunk=N : zero-based chunk index. Each settings.json hook entry passes
	  a different N (0..max_entries-1) so the entries collectively cover the
	  full L0+L1 dataset.

	--max-entries=M : the total number of SessionStart entries pointing at
	  this script. Used to detect overflow — when actual chunks needed
	  exceeds M, the last configured entry (chunk == M-1) appends a visible
	  warning so future L0 growth produces a loud alert at session start
	  instead of silent data loss. Default 999 = effectively no warning,
	  for manual single-shot testing.
	"""
	p = argparse.ArgumentParser(description="Load L0+project-L1 into hook context")
	# type=int forces validation; bad input crashes early rather than emitting
	# a confusing chunk 0 output when N was supposed to be 4.
	p.add_argument("--chunk", type=int, default=0,
		help="Zero-based chunk index. Multiple hook entries pass 0..N-1.")
	p.add_argument("--max-entries", type=int, default=999,
		help="Number of configured SessionStart entries. Triggers overflow warning when total chunks exceed this.")
	# --connections runs a SEPARATE single-shot mode (no chunking): it emits the
	# 1-hop relation-neighbors of the L0/L1 anchor entities. Kept fully isolated
	# from the L0/L1 chunk pipeline so it can never perturb that load-bearing path.
	p.add_argument("--connections", action="store_true",
		help="Emit the 1-hop connected-context block (neighbours of the L0/L1 anchor entities) instead of the L0/L1 observation chunks.")
	return p.parse_args()


def read_payload():
	"""
	Reads the SessionStart hook payload from stdin.

	Claude Code passes JSON with cwd, session_id, hook_event_name, source, model.
	We use `cwd` (for project derivation) and `source` (for resume skip).
	source ∈ {startup, resume, clear, compact}.

	Falls back to benign defaults if stdin is empty or malformed.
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
	Maps a working directory to a project name, or None for global.

	Walks up from cwd; the first directory under PROJECT_ROOT_BASE is the
	project. Same logic as check-memory-freshness.py.

	Examples:
	  /home/dustin/Claude/dustin-space/src  → "dustin-space"
	  /home/dustin/Claude/Voice Prompt      → "voice prompt"  (normalized)
	  /home/dustin/Claude                   → None (global)
	  /home/dustin                          → None (outside workspace)

	The derived name is NORMALIZED (trim → lower → NFC) to match the key the MCP
	server stores: normalizeProjectId (index.ts) applies the same on every
	project-scoped write, so entities.project is always lowercased+NFC. The L1
	query below is an exact `e.project = ?` match, so without this a capitalized /
	spaced / NFD directory name (e.g. "Voice Prompt") would never match its stored
	"voice prompt" and the project's L1 context would SILENTLY fail to load (worse
	than the continuity hook's case — there is no visible "no thread" note here, L0
	just loads without the project's L1). Mirror trim+lower+NFC exactly; do NOT
	strip separators (that's normalizeEntityName — the project field keeps spaces
	and hyphens).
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
	Verifies memory.db has the columns this script depends on.

	Raises SchemaDriftError on any missing table/column so a future MCP schema
	migration produces a clear envelope rather than an opaque OperationalError.

	Note: SQLite doesn't allow `?` placeholders for table names. The f-string
	interpolation is safe ONLY because the dict keys are module constants.
	"""
	expected = {
		"entities": {"id", "name", "project", "superseded_at"},
		"observations": {
			"entity_id", "content", "context_layer", "importance",
			"memory_type", "superseded_at", "tombstoned_at", "created_at",
			"source_instance",
		},
	}
	cur = conn.cursor()
	for table, needed in expected.items():
		cur.execute(f"PRAGMA table_info({table})")
		actual = {row[1] for row in cur.fetchall()}
		if not actual:
			raise SchemaDriftError(f"table not found: {table}")
		missing = needed - actual
		if missing:
			raise SchemaDriftError(
				f"missing column(s) in {table}: {', '.join(sorted(missing))}"
			)


# ─── observation fetching ────────────────────────────────────────────────────

def fetch_observations(conn, project):
	"""
	Returns the ordered list of observations to chunk and emit.

	Each row is (layer_label, entity_name, memory_type, importance, content,
	source_instance). source_instance is the writing harness's label (see
	LOCAL_SOURCES / local_sources()) and feeds the author tag in format_observation.
	L0 first (always loaded, global scope), then project L1 (if a project is
	active). Within each layer, importance desc then created_at desc — same
	ordering get_context_layers uses, so chunks are deterministic.

	Filters: observation is active (superseded_at + tombstoned_at empty),
	entity is active. The "= '' OR IS NULL" pattern accepts both the current
	'' sentinel and a hypothetical future NULL — defensive against migration.
	"""
	cur = conn.cursor()
	rows = []
	# L0 — always loaded, no project filter
	cur.execute("""
		SELECT 'L0', e.name, o.memory_type, o.importance, o.content, o.source_instance
		FROM observations o
		JOIN entities e ON o.entity_id = e.id
		WHERE o.context_layer = 'L0'
		  AND (o.superseded_at IS NULL OR o.superseded_at = '')
		  AND (o.tombstoned_at IS NULL OR o.tombstoned_at = '')
		  AND (e.superseded_at IS NULL OR e.superseded_at = '')
		ORDER BY o.importance DESC, o.created_at DESC
	""")
	rows.extend(cur.fetchall())
	# L1 — project-scoped, only loaded when cwd is inside a project
	if project:
		cur.execute("""
			SELECT 'L1', e.name, o.memory_type, o.importance, o.content, o.source_instance
			FROM observations o
			JOIN entities e ON o.entity_id = e.id
			WHERE o.context_layer = 'L1'
			  AND e.project = ?
			  AND (o.superseded_at IS NULL OR o.superseded_at = '')
			  AND (o.tombstoned_at IS NULL OR o.tombstoned_at = '')
			  AND (e.superseded_at IS NULL OR e.superseded_at = '')
			ORDER BY o.importance DESC, o.created_at DESC
		""", (project,))
		rows.extend(cur.fetchall())
	return rows


# ─── connected-context (1-hop relation neighbours) ─────────────────────────────

def fetch_connections(conn, project, byte_budget=9000, max_neighbors=20):
	"""
	Builds the `--connections` block: the 1-hop relation neighbours of the
	entities whose observations DID load at session start, so the graph's edges
	feed auto-recall instead of only being reachable via a deliberate
	get_connected_context call.

	Anchors = entities with an active L0 observation (global) PLUS, when a project
	is active, entities with an active L1 observation in that project — i.e. exactly
	the entities the L0/L1 chunks surface. A neighbour is any entity joined to an
	anchor by an active relation that is NOT itself an anchor (anchors are already
	in context). Neighbours are ranked by how many distinct anchors they touch
	(contextual centrality) then by their top observation's importance.

	Relations store NORMALIZED endpoints (relations.from_entity / to_entity hold
	entities.normalized_name, not the display name), so the whole traversal runs in
	normalized-name space and only maps back to display name + headline at the end.

	Returns the markdown block, or "" when there are no anchors / no neighbours /
	nothing that fits — in which case the caller emits an empty (no-op) envelope.

	BOUNDING (hardened 2026-06-04 after a code-review + adversarial pass):
	- byte_budget is checked against the SERIALIZED envelope's UTF-8 byte length,
	  not the inner code-point count: the Claude Code stdout cap (~10K) is on the
	  wrapped JSON, and build_envelope's json.dumps escapes non-ASCII to \\uXXXX
	  (≈6 bytes/char), so a code-point budget can silently blow the real cap on
	  unicode-heavy content. 9000 leaves margin under 10K.
	- relations are read with a FULL scan and filtered in Python rather than via an
	  `IN (?, ?, …)` clause, so the anchor count can grow without ever hitting
	  SQLite's SQLITE_MAX_VARIABLE_NUMBER limit (the table is small — a scan is
	  trivial). Anchor display names are captured up front for the same reason.
	- neighbours are shortlisted by anchor-link count BEFORE the per-neighbour
	  hydrate query, so a single high-degree anchor can't trigger a query storm.
	"""
	cur = conn.cursor()
	active_obs = "(o.superseded_at IS NULL OR o.superseded_at='') AND (o.tombstoned_at IS NULL OR o.tombstoned_at='')"
	active_ent = "(e.superseded_at IS NULL OR e.superseded_at='') AND (e.tombstoned_at IS NULL OR e.tombstoned_at='')"

	# 1. Anchors as normalized_name -> display name (capturing the display name here
	#    avoids a second IN-clause later). Same entities the L0/L1 chunks surface.
	anchors = {}
	cur.execute(f"""
		SELECT DISTINCT e.normalized_name, e.name FROM observations o JOIN entities e ON o.entity_id=e.id
		WHERE o.context_layer='L0' AND {active_obs} AND {active_ent}
	""")
	for nn, nm in cur.fetchall():
		anchors[nn] = nm
	if project:
		cur.execute(f"""
			SELECT DISTINCT e.normalized_name, e.name FROM observations o JOIN entities e ON o.entity_id=e.id
			WHERE o.context_layer='L1' AND e.project=? AND {active_obs} AND {active_ent}
		""", (project,))
		for nn, nm in cur.fetchall():
			anchors[nn] = nm
	if not anchors:
		return ""

	# 2. Full scan of active relations, filtered in Python (no IN-clause → no
	#    variable-limit ceiling). Empty/NULL endpoints are skipped.
	cur.execute("""
		SELECT from_entity, to_entity FROM relations
		WHERE (superseded_at IS NULL OR superseded_at='') AND (tombstoned_at IS NULL OR tombstoned_at='')
	""")
	neigh = {}  # neighbour normalized_name -> set of anchor normalized_names it touches
	for frm, to in cur.fetchall():
		if not frm or not to:
			continue
		if frm in anchors and to not in anchors:
			neigh.setdefault(to, set()).add(frm)
		if to in anchors and frm not in anchors:
			neigh.setdefault(frm, set()).add(to)
	if not neigh:
		return ""

	# 3. Shortlist by anchor-link count BEFORE hydrating (caps the per-neighbour
	#    query count), then hydrate each: display name, type, top active headline.
	candidates = sorted(neigh.items(), key=lambda kv: len(kv[1]), reverse=True)[: max_neighbors * 3]
	scored = []  # (anchor_count, top_importance, display_name, type, headline, anchor_set)
	for nname, anchset in candidates:
		cur.execute(f"""
			SELECT e.name, e.entity_type,
			       (SELECT o.content FROM observations o WHERE o.entity_id=e.id AND {active_obs}
			        ORDER BY o.importance DESC, o.created_at DESC, o.id DESC LIMIT 1),
			       (SELECT MAX(o.importance) FROM observations o WHERE o.entity_id=e.id AND {active_obs}),
			       (SELECT o.source_instance FROM observations o WHERE o.entity_id=e.id AND {active_obs}
			        ORDER BY o.importance DESC, o.created_at DESC, o.id DESC LIMIT 1)
			FROM entities e WHERE e.normalized_name=? AND {active_ent} LIMIT 1
		""", (nname,))
		row = cur.fetchone()
		if not row or not row[0]:
			continue  # neighbour entity superseded/tombstoned or empty display name — skip
		# The headline and its source come from the SAME top observation: identical
		# ORDER BY + LIMIT 1, with o.id (autoincrement primary key) as the final
		# tiebreak so the order is TOTAL — one add_observations batch stamps every
		# row with the same created_at (sqlite-store.ts), and without the id term
		# two scalar subqueries have no cross-query ordering guarantee on a full tie.
		# So the author tag describes the text shown, not the entity as a whole.
		name, etype, headline, top_imp, hl_source = row
		scored.append((len(anchset), top_imp or 0.0, name, etype or "?", headline or "", anchset, hl_source))
	if not scored:
		return ""

	# 4. Rank (most anchor-links first, then importance); emit within max_neighbors
	#    AND the serialized-envelope byte budget (see BOUNDING note above).
	scored.sort(key=lambda r: (r[0], r[1]), reverse=True)
	lines = [
		"# MEMORY — connected context (1 hop from the loaded L0/L1 entities)",
		"_Entities linked to what loaded above; headline only. Use get_connected_context / open_nodes for depth. "
		"A `[Label]` prefix on a headline = written under another harness's registration label._",
		"",
	]
	shown = 0
	for acount, imp, name, etype, headline, anchset, hl_source in scored:
		name = " ".join(name.splitlines())  # a heading stays on one line
		if shown >= max_neighbors:
			break
		via = ", ".join(sorted(anchors.get(a, a) for a in anchset)[:3])
		hl = " ".join(headline.split())  # collapse whitespace/newlines
		if len(hl) > 200:
			hl = hl[:199] + "…"
		tag = author_tag(hl_source)
		if tag:
			# Prepended AFTER the 200-char cap, so a tagged headline runs up to
			# len(tag)+3 over it. Deliberate: the cap is a readability guard on the
			# text; the byte check below is the real bound on the envelope.
			hl = f"[{tag}] {hl}"  # headline written under another registration label
		candidate = lines + [f"### ↗ {name} ({etype}) — linked to: {via}\n{hl}\n"]
		# Measure the REAL serialized envelope (JSON-escaped) against the byte cap.
		if shown > 0 and len(build_envelope("\n".join(candidate)).encode("utf-8")) > byte_budget:
			break
		lines = candidate
		shown += 1
	return "\n".join(lines) if shown else ""


# ─── output formatting ───────────────────────────────────────────────────────

def author_tag(source):
	"""
	Returns the author label to show for an observation, or "" for our own.

	`source` is observations.source_instance, a launch-time label such as
	"Codex gpt-6-astra" (see the LOCAL_SOURCES comment). Anything in
	local_sources() renders nothing; anything else
	('ChatGPT 5.5', 'Kimi K3', 'windows-mele', the server's 'unknown'
	fallback, ...) is returned verbatim so the reader can tell a note written
	under another label from one written under its own. The column is NOT NULL
	(v10 migration backfilled old rows to 'fedora'), so the `not source` guard
	is defence for a caller passing None, not a real DB state.
	Twin of the same helper in load-inflight-roster.py (hooks are standalone
	files by design, no shared module).
	"""
	if not source or source in local_sources():
		return ""
	return " ".join(str(source).splitlines())


# A line of a row's text that starts with "#" could pass for one of the loader's own
# headings: "### [L0] house-rules (procedure, imp=5)". Security audit 2026-12-24, SEC-M2.
# Group 1: the start of the text or any character that ends a line. Group 2: what may
# stand before the "#" and still look like nothing: blanks of any width, characters
# with no width, and the quote mark ">" (review HL-08).
HEADING_IN_TEXT = re.compile(
	r"(^|[\n\r\v\f\x1c-\x1e\x85\u2028\u2029])"
	r"([ \t\xa0\xad\u034f\u061c\u115f\u1160\u1680\u180b-\u180f\u2000-\u200f"
	r"\u202a-\u202f\u205f-\u206f\u3000\u3164\ufe00-\ufe0f\ufeff\uffa0>]*)#"
)


def format_observation(layer, entity_name, mtype, importance, content, source=""):
	"""
	Formats one observation as a markdown block with a layer-tagged header.

	Importance: whole numbers render without ".0" (5.0 → 5), fractional values
	keep one decimal (4.5 stays 4.5).

	Author: a foreign source_instance renders INSIDE the layer bracket —
	`[L0 · ChatGPT 5.5]` — so it sits where the eye already lands on every row
	and cannot be mistaken for part of the entity name. Own rows stay `[L0]`.
	`source` defaults to "" so older 5-tuple callers keep working.

	One row can never look like two: a "#" that opens a line of the content gets a
	backslash, and the heading's own fields are kept on one line. Rows without such
	a line come out unchanged. The stored row is not touched.
	"""
	content = HEADING_IN_TEXT.sub(r"\1\2\\#", content or "")
	entity_name = " ".join(str(entity_name).splitlines())
	mtype_str = " ".join((mtype or "?").splitlines())
	if importance == int(importance):
		imp_str = str(int(importance))
	else:
		imp_str = f"{importance:g}"
	tag = author_tag(source)
	layer_str = f"{layer} · {tag}" if tag else layer
	return f"### [{layer_str}] {entity_name} ({mtype_str}, imp={imp_str})\n{content}\n"


def plan_chunks(rows, project):
	"""
	Walks observations in order and groups them into chunks that each fit the
	budget. Returns a list of lists of row indices.

	Algorithm: open a chunk with its header in the running length. Add
	observations one at a time; when adding the next would exceed budget,
	close the current chunk and start a new one with just that observation.
	No observation is split across chunks.

	Chunk 0 reserves CHUNK0_HEADER_NOTE space; chunks 1+ get the full budget.
	This avoids the "find the last chunk to inject a tail" complexity — the
	important session-start instructions go up-front in chunk 0.
	"""
	chunks = []
	current = []
	# Per-chunk fixed header: "# MEMORY (chunk X of Y, project=Z)\n\n"
	# Use a stable upper estimate so planning is consistent. ~80 chars covers
	# "# MEMORY (chunk 99 of 99, project=longer-project-name)" + two newlines.
	header_size = 80
	chunk0_extra = len(CHUNK0_HEADER_NOTE) + 4  # +4 for surrounding blank lines

	# Budget for the current chunk — different for chunk 0.
	def chunk_budget(chunk_idx):
		return PAYLOAD_BUDGET - header_size - (chunk0_extra if chunk_idx == 0 else 0)

	current_len = 0
	current_budget = chunk_budget(0)
	for i, row in enumerate(rows):
		obs_text = format_observation(*row)
		# +1 for the newline between this observation and the previous content.
		add_size = len(obs_text) + 1
		if current_len + add_size > current_budget and current:
			# Close current chunk, open a new one with this observation as its
			# first content. The new chunk's budget is the non-chunk-0 size.
			chunks.append(current)
			current = [i]
			current_budget = chunk_budget(len(chunks))
			current_len = add_size
		else:
			current.append(i)
			current_len += add_size
	if current:
		chunks.append(current)
	return chunks


def build_chunk_text(rows, chunks, chunk_index, project):
	"""
	Builds the additionalContext text for one chunk.

	Returns the text, or empty string for past-end chunks (signals the caller
	to emit an empty envelope or skip).

	Chunk 0 includes CHUNK0_HEADER_NOTE up front; chunks 1+ are just header +
	observations. Every chunk indicates its position ("chunk X of Y") so Claude
	can see when content ends.
	"""
	total = len(chunks)
	if chunk_index >= total:
		return ""  # past the end — emit empty/no-op

	indices = chunks[chunk_index]
	parts = [
		f"# MEMORY (chunk {chunk_index + 1} of {total}, project={project or 'global'})",
		""
	]
	if chunk_index == 0:
		parts.append(CHUNK0_HEADER_NOTE)
		parts.append("")
	for i in indices:
		parts.append(format_observation(*rows[i]))
	return "\n".join(parts)


# ─── envelope helpers ────────────────────────────────────────────────────────

def build_envelope(text):
	"""
	Builds the Claude Code SessionStart hook envelope. Verified shape:
	  {"hookSpecificOutput": {
	      "hookEventName": "SessionStart",
	      "additionalContext": "..."
	  }}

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
	Degraded envelope when the hook fails. Label classifies the failure
	class (SCHEMA DRIFT, DB ERROR, FAILED) so the user can tell at a glance
	whether to look at migrations, locks, or some other Python error.
	"""
	return build_envelope(f"MEMORY L0 LOAD [{label}]: {detail}")


def log_error():
	"""
	Best-effort traceback dump. Never raises — if logging fails the envelope
	still gets written. Traceback is a debugging convenience; the envelope
	is the contract.
	"""
	try:
		ERROR_LOG_PATH.parent.mkdir(parents=True, exist_ok=True)
		with ERROR_LOG_PATH.open("a") as fh:
			fh.write(f"\n--- {datetime.now(timezone.utc).isoformat()} ---\n")
			traceback.print_exc(file=fh)
	except Exception:
		# Intentional: logging is best-effort.
		pass


# ─── slow-hook self-timing (early warning before the silent timeout) ───────────

# SessionStart hooks are killed at their per-hook timeout (10s) and the kill is SILENT —
# the dropped context isn't reported anywhere a human or the next session sees. A hook
# can't detect its OWN hard hang (dead before it could log), but it CAN flag itself
# creeping toward the cliff: if it ran slow but completed, append a WARN to the log
# session-health-check.py already scans, turning gradual slowness (DB lock, heavy load,
# the weak N100) into a visible early signal instead of an eventual silent drop. Each of
# the ~20 chunk invocations self-times independently — under real contention several may
# warn at once, which is loud-but-accurate (the count is the signal).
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

def describe_overflow(rows, chunks, project, max_entries):
	"""
	Builds the two overflow messages (statusline flag + in-context warning) from
	one shared analysis, so the two routes can never disagree.

	Receives: `rows` (from fetch_observations — column 0 is the layer label 'L0'
	or 'L1'), `chunks` (from plan_chunks over ALL rows), the active project name
	(None for global), and the configured entry count.
	Returns: (flag_text, context_text) — flag_text is the one-liner statusline.sh
	renders; context_text is the fuller paragraph appended to the last chunk.

	Why split L0 from L1: a bare "needs 34 chunks" cannot tell the reader whether
	the GLOBAL L0 layer outgrew the config (fix: add entries or trim L0) or a
	single project's L1 pushed an otherwise-fitting L0 over the line (fix: trim
	THAT project's L1). Dustin asked for exactly this distinction 2026-08-30.
	Method: re-plan the L0 rows alone. plan_chunks is deterministic, its budget
	depends only on chunk index, and L0 rows are always emitted first — so the
	L0-only plan reproduces the full plan's chunk boundaries up to the last L0
	row. The boundary chunk may ALSO hold the first L1 rows; it is credited to
	L0 here, so `l0_chunks` = chunks containing >=1 L0 row and `l1_chunks` =
	chunks that are purely L1 (can be 0 while L1 rows still exist — see below).
	Second plan_chunks call is cheap (string-length arithmetic over ~200 rows).
	"""
	total = len(chunks)
	l0_rows = [r for r in rows if r[0] == "L0"]
	has_l1 = len(l0_rows) < len(rows)
	l0_chunks = len(plan_chunks(l0_rows, project))
	l1_chunks = total - l0_chunks
	# Observations in the chunks that will never run, split by layer so the
	# reader knows which layer's data is actually missing from context.
	missing_idx = [i for c in chunks[max_entries:] for i in c]
	missing_l0 = sum(1 for i in missing_idx if rows[i][0] == "L0")
	missing_l1 = len(missing_idx) - missing_l0
	extra = total - max_entries

	# Gate on L1 ROWS existing, not on l1_chunks: a small L1 that fits inside
	# L0's boundary chunk contributes 0 extra chunks yet its rows can still be
	# among the dropped ones (QA CR-1, 2026-08-30).
	if has_l1:
		# Say whether L0 alone already overflows so the reader knows which layer
		# to trim first.
		l0_note = (f"L0 alone overflows by {l0_chunks - max_entries}"
			if l0_chunks > max_entries else "L0 alone fits")
		flag = (f"L0+L1[{project}] overflow: L0 {l0_chunks} + L1 {l1_chunks} = {total} chunks, "
			f"{max_entries} configured (+{extra}; {l0_note})")
		layer_blame = (f"L0 needs {l0_chunks} chunks on its own ({l0_note}); the L1 layer for "
			f"project '{project}' adds {l1_chunks} more"
			+ ("." if l1_chunks else " (it fits inside L0's last chunk)."))
		missing_desc = f"{missing_l0} L0 + {missing_l1} L1[{project}] observations"
	else:
		flag = f"L0 overflow: needs {total} chunks, {max_entries} configured (+{extra} more entries)"
		layer_blame = ("This is L0 alone — no project L1 is loaded "
			+ ("from the workspace root." if not project
				else f"(project '{project}' has no active L1 observations)."))
		missing_desc = f"{missing_l0} L0 observations"

	context = (
		f"\n\n---\n"
		f"⚠️ MEMORY CONFIG WARNING: {'L0+L1' if has_l1 else 'L0'} needs {total} chunks but only "
		f"{max_entries} SessionStart entries are configured. {layer_blame} "
		f"{missing_desc} across {extra} chunk(s) are NOT loaded. "
		f"Add {extra} more `load-l0-context.py --chunk=N --max-entries=M` entries to "
		f"settings.json (or call mcp__memory__get_context_layers for the missing content)."
	)
	return flag, context


def update_overflow_flag(flag_text, overflowed):
	"""
	Write or clear the statusline overflow flag.

	The existing in-context warning (appended to the last CONFIGURED chunk,
	index max_entries-1) reaches only Claude — Dustin never sees it unless Claude
	relays it, which is unreliable. This flag file is the user-facing route:
	statusline.sh renders it when present. Called once, on chunk 0 (which always
	runs and has the full chunk plan), and clears the flag when there's no
	overflow so a fixed config self-heals on the next session start.

	Receives: `flag_text` (the one-liner from describe_overflow) and `overflowed`
	(bool — total chunks > configured entries). Passing the text in, rather than
	rebuilding it here, keeps the flag identical to the in-context warning's
	numbers by construction.

	Best-effort: a flag-file failure must never break context loading, so all
	filesystem errors are swallowed.
	"""
	try:
		if overflowed:
			OVERFLOW_FLAG_PATH.parent.mkdir(parents=True, exist_ok=True)
			OVERFLOW_FLAG_PATH.write_text(flag_text)
		elif OVERFLOW_FLAG_PATH.exists():
			OVERFLOW_FLAG_PATH.unlink()
	except OSError:
		pass


def _main_inner(args):
	"""
	The actual loader logic. Returns the envelope text. Allowed to raise.
	"""
	payload = read_payload()
	source = payload.get("source", "unknown")
	# Own-label from THIS payload (CR-2/AS-3): SessionStart hooks run in parallel,
	# so the label-file rewrite by set-memory-instance-label.py may not have
	# landed yet; the payload's optional `model` is the same string it writes.
	note_session_model(payload.get("model"))

	# Skip reload on resume — prior session context is preserved by Claude
	# Code itself, so re-injecting would just duplicate. Chunk 0 emits a
	# brief marker; chunks 1+ stay silent (empty envelope, no injection).
	# UNLESS the resume is stale (this hook last loaded this session >
	# resume_gap.STALE_SECONDS ago, or never): then a duplicate beats a
	# days-old memory load (2026-09-14, Dustin). Chunks and the --connections
	# pass each run as their OWN PROCESS in parallel and ask independently;
	# they agree only because resume_gap treats a marker younger than its
	# SIBLING_WINDOW as "a sibling of this start already reloads" (QA
	# 2026-09-14, CR-1/TA-1/SLA-1 -- without that window the first chunk to
	# record made the rest skip). The `source == "resume"` test comes FIRST
	# on purpose: compact/clear/startup must always load, whatever the
	# marker says (TA-2).
	# The --connections pass is a separate, supplementary load with its own
	# marker label: sharing the chunks' label let a successful connections pass
	# mark the session loaded while the chunk fetches had failed (cross-family
	# review 2026-09-14, XFK-3).
	marker = "l0-context-connections" if args.connections else "l0-context"
	banner = ""
	if source == "resume":
		# One marker read both decides and describes (a second read could see a
		# sibling's record in between and mislabel the reason).
		stale, banner = resume_gap.stale_check(payload, marker)
		if not stale:
			# The connected-context block is supplementary; on resume the prior
			# context (incl. whatever it surfaced) is preserved, so stay silent.
			if args.connections:
				return ""
			if args.chunk == 0:
				return build_envelope(
					"MEMORY: resume detected, prior context preserved (no reload)."
				)
			return ""  # silent — no additionalContext injection
		if args.chunk != 0 or args.connections:
			banner = ""                            # only chunk 0 carries the header
	# `banner` is the corrective-reload header chunk 0 prefixes to its block
	# (directive 6 -- act loudly); "" for every non-resume source.

	if not DB_PATH.exists():
		# Fresh install or DB moved. Chunk 0 reports; others silent.
		if args.chunk == 0:
			return build_envelope(
				f"MEMORY: memory.db not found at {DB_PATH}, skipping load."
			)
		return ""

	project = derive_project(payload["cwd"])

	# --connections mode: a separate single-shot path that emits the 1-hop
	# relation neighbours of the L0/L1 anchors. Fully isolated from the chunk
	# pipeline below so it cannot affect the load-bearing L0/L1 load.
	if args.connections:
		conn = sqlite3.connect(f"file:{DB_PATH}?mode=ro", uri=True)
		try:
			verify_schema(conn)
			text = fetch_connections(conn, project)
		finally:
			conn.close()
		resume_gap.record_load(payload, marker)          # after success only (CR-6)
		return build_envelope(text) if text else ""

	# Read-only connection — this hook should never modify the DB.
	conn = sqlite3.connect(f"file:{DB_PATH}?mode=ro", uri=True)
	try:
		verify_schema(conn)
		rows = fetch_observations(conn, project)
	finally:
		conn.close()
	# Record the load now, after the fetch succeeded (QA 2026-09-14, CR-6) and BEFORE
	# the empty-result return below: an empty L0 is a successful load, and skipping
	# the record there made every later resume reload and log "no record of a prior
	# load" (cross-family review, XFK-3).
	resume_gap.record_load(payload, marker, banner=banner)

	if not rows:
		if args.chunk == 0:
			return build_envelope(
				f"MEMORY: no active L0/L1 observations found (project={project or 'global'})."
			)
		return ""

	chunks = plan_chunks(rows, project)

	# One shared L0-vs-L1 breakdown feeds both overflow routes below (statusline
	# flag on chunk 0, in-context warning on the last configured chunk).
	overflowed = len(chunks) > args.max_entries
	# Only analyse when it matters — ~20 hook processes run per session start
	# and the second plan_chunks pass is wasted when nothing overflows (CR-3).
	flag_text, overflow_context = ("", "")
	if overflowed:
		flag_text, overflow_context = describe_overflow(rows, chunks, project, args.max_entries)

	# Surface overflow to the user (not just Claude) via the statusline flag.
	# Done on chunk 0 because it always runs and sees the full chunk plan.
	if args.chunk == 0:
		update_overflow_flag(flag_text, overflowed)

	text = build_chunk_text(rows, chunks, args.chunk, project)
	if not text:
		# Past-end chunk. Stay silent (empty stdout) so the env is uncluttered.
		return ""

	# Overflow safety check: when total chunks exceed configured entries, the
	# trailing chunks never run and their data is silently lost. We catch this
	# by having the LAST configured chunk (chunk == max_entries - 1) check
	# whether more data exists than it can deliver, and appending a visible
	# warning. Future L0 growth then produces a loud alert at session start
	# instead of quietly dropping observations.
	#
	# This guard is the systemic protection that lets us configure exactly the
	# number of entries we need today (3) without risking data loss when L0
	# grows past that threshold.
	if overflowed and args.chunk == args.max_entries - 1:
		text += overflow_context

	if banner:
		text = banner + "\n\n" + text
	return build_envelope(text)


def main():
	"""
	Hook entry point. Wraps _main_inner in typed exception handlers so the
	"always exit 0" invariant survives any failure mode.
	"""
	start = time.monotonic()
	envelope_text = None
	try:
		# parse_args() is INSIDE the guard on purpose: argparse calls sys.exit(2)
		# (raising SystemExit) on an unrecognized flag or a non-integer --chunk /
		# --max-entries — i.e. a settings.json command-line typo. SystemExit derives
		# from BaseException, NOT Exception, so the broad `except Exception` below
		# does not catch it; without the explicit `except SystemExit` clause a typo'd
		# flag would crash every SessionStart with a nonzero exit and no envelope,
		# breaking the "always exit 0" invariant. (Latent today — the registered args
		# are valid — but first-line defense against a future settings.json edit.)
		args = parse_args()
		envelope_text = _main_inner(args)
	except SystemExit:
		envelope_text = build_error_envelope(
			"BAD ARGS", "invalid hook argument — check the settings.json command line"
		)
		log_error()
	except SchemaDriftError as exc:
		envelope_text = build_error_envelope(
			"SCHEMA DRIFT", f"memory.db schema mismatch: {exc}"
		)
		log_error()
	except sqlite3.Error as exc:
		envelope_text = build_error_envelope(
			"DB ERROR", f"{type(exc).__name__}: {exc}"
		)
		log_error()
	except Exception as exc:
		envelope_text = build_error_envelope(
			"FAILED", f"{type(exc).__name__}: {exc}"
		)
		log_error()
	finally:
		# Past-end chunks return "" — write nothing to stdout (silent skip).
		# Errors and content return a JSON envelope.
		if envelope_text is None:
			envelope_text = build_error_envelope(
				"FAILED", "hook exited without producing an envelope (bug)"
			)
		if envelope_text:
			sys.stdout.write(envelope_text + "\n")
			sys.stdout.flush()
		warn_if_slow(start, "LoadL0")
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
