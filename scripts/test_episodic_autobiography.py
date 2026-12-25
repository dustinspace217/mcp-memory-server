#!/usr/bin/env python3
"""
Tests for the episodic decay gradient Phase 1+2 (store/plan/load + the load hook).

Stdlib-only, no test framework (matches the scripts' zero-dependency style; run with
`python3 test_episodic_autobiography.py`).

Part 1 — episodic_autobiography against a synthetic in-memory DB: tier classification,
idempotency (create/skip/recompress/orphan/zombie), malformed-key surfacing, the
stored-stale tier-mismatch, and _format_plan rendering.
Part 2 — episodic_decay date edges: _day_of fallback/sentinel, tier_for future/unparseable.
Part 3 — the load hook (imported by path): plan_chunks packing + oversized-block truncation,
the overflow warning, render_blocks flags, empty-view skip, and the import-unavailable funnel.
Part 4 — a read-only smoke test of the real hook subprocess against the live memory.db
(exit-0 + bounded + distinguishes a healthy load from a degraded envelope).

Pass F (the consolidation prompt) is LLM synthesis, not unit-testable; the deterministic
boundary it relies on (`--plan` / `_format_plan`) IS covered here.
"""
import importlib.util
import io
import json
import os
import sqlite3
import pathlib
import subprocess
import sys
import time
import types
from contextlib import redirect_stdout
from datetime import datetime, timedelta, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import episodic_autobiography as ea
import episodic_decay as ed

# Import the load hook by path (hyphenated filename → not importable normally).
# The repo does not ship it, so on a machine without it `hook` stays None and only the
# tests that need it are skipped (CR-8, XFA-8).
HOOK_PATH = os.path.expanduser("~/.claude/hooks/load-episodic-autobiography.py")
hook = None
if os.path.isfile(HOOK_PATH):
    _spec = importlib.util.spec_from_file_location("load_autobio_hook", HOOK_PATH)
    hook = importlib.util.module_from_spec(_spec)
    _spec.loader.exec_module(hook)
    # The hook's chunk-0 path writes a statusline flag file. Point this in-process copy at a
    # scratch file, so a test run cannot leave a false "overflow" warning on the real
    # statusline (it did until 2026-11-30: "needs 9 chunks, 4 configured").
    hook.OVERFLOW_FLAG_PATH = pathlib.Path("/tmp/claude/test-autobiography-overflow.flag")

NOW = datetime(2026, 6, 18, tzinfo=timezone.utc)
PASS, FAIL = 0, 0

# Two ages that fall inside the GIST tier, derived from the module's own boundaries so
# a retune of FRESH_DAYS / ERA_DAYS (2026-11-30: 14/90 -> 4/30) does not silently move
# the fixture days into another tier. The assert fails loudly if the window ever gets
# too narrow to hold both.
GIST_A = ed.FRESH_DAYS + 6
GIST_B = ed.FRESH_DAYS + 16
assert ed.FRESH_DAYS <= GIST_A < GIST_B < ed.ERA_DAYS, "gist fixture ages fell outside the GIST tier"


def check(label, cond):
    global PASS, FAIL
    if cond:
        PASS += 1
        print(f"  ok   {label}")
    else:
        FAIL += 1
        print(f"  FAIL {label}")


def _day(age):
    return (NOW - timedelta(days=age)).strftime("%Y-%m-%d")


def build_synthetic_db(extra_narr=None, extra_store=None):
    """In-memory DB with just the columns roll_up + read_stored read.
    fresh@2, gist@A (create), gist@B (skip, stored), era@100 (recompress, stored as gist)."""
    conn = sqlite3.connect(":memory:")
    conn.executescript("""
        CREATE TABLE entities (id INTEGER PRIMARY KEY, name TEXT, superseded_at TEXT, tombstoned_at TEXT);
        CREATE TABLE observations (id INTEGER PRIMARY KEY, entity_id INTEGER, content TEXT,
            created_at TEXT, superseded_at TEXT, tombstoned_at TEXT, memory_type TEXT);
        INSERT INTO entities (id, name) VALUES (1, 'session-narratives'), (2, 'episodic-autobiography');
    """)

    def add_narr(day, text, created_at=None):
        conn.execute("INSERT INTO observations (entity_id, content, created_at) VALUES (1, ?, ?)",
                     (f"[{day}] {text}" if day else text, created_at or f"{day}T12:00:00.000Z"))

    def add_store(content, created_at="2026-06-18T00:00:00.000Z"):
        conn.execute("INSERT INTO observations (entity_id, content, created_at) VALUES (2, ?, ?)",
                     (content, created_at))

    add_narr(_day(2), "fresh work day")
    add_narr(_day(GIST_A), "gist day needing first compression")
    add_narr(_day(GIST_B), "gist day already stored")
    add_narr(_day(100), "era day stored only as gist")
    add_store(ea.build_stored_content(_day(GIST_B), "gist", "already-compressed gist text"))
    add_store(ea.build_stored_content(_day(100), "gist", "stale gist that should become era"))
    add_store(ea.build_stored_content("2025-01-01", "era", "orphan with no narrative"))
    for fn, items in ((add_narr, extra_narr), (add_store, extra_store)):
        for args in (items or []):
            fn(*args)
    conn.commit()
    return conn


# ── Part 1 — module ────────────────────────────────────────────────────────────

def test_format_roundtrip():
    print("format build/parse roundtrip:")
    c = ea.build_stored_content("2026-06-03", "gist", "  hello world  ")
    check("build prepends key + strips text", c == "[2026-06-03 · gist] hello world")
    check("parse recovers day/tier/text",
          ea.parse_stored_content(c) == ("2026-06-03", "gist", "hello world"))
    check("parse tolerates a '|' separator",
          ea.parse_stored_content("[2026-06-03 | era] x") == ("2026-06-03", "era", "x"))
    check("parse keeps a literal ] inside the body",
          ea.parse_stored_content('[2026-06-03 · gist] he said "done]" ok')[2] == 'he said "done]" ok')
    check("parse keeps multi-line body (DOTALL)",
          ea.parse_stored_content("[2026-06-03 · gist] a\nb")[2] == "a\nb")
    check("parse rejects a non-keyed obs", ea.parse_stored_content("no key here") is None)
    check("parse rejects a keyed obs with no tier word", ea.parse_stored_content("[2026-06-03] x") is None)


def test_read_stored_malformed():
    print("read_stored surfaces malformed keys (not silent):")
    conn = build_synthetic_db(extra_store=[("[2026-06-03] missing tier word",),
                                           ("totally unkeyed junk",)])
    out, malformed = ea.read_stored(conn)
    check("good days still parsed", _day(GIST_B) in out and "2025-01-01" in out)
    check("malformed count = 2", malformed == 2)
    check("malformed obs absent from dict", "2026-06-03" not in out)
    conn.close()


def test_plan_work():
    print("plan_work idempotency classification:")
    conn = build_synthetic_db()
    work, orphans, malformed = ea.plan_work(conn, now=NOW)
    by_day = {w["day"]: w for w in work}
    check("gist@A → create", by_day.get(_day(GIST_A), {}).get("action") == "create")
    check("era@100 → recompress", by_day.get(_day(100), {}).get("action") == "recompress")
    check("recompress carries old_content", "old_content" in by_day.get(_day(100), {}))
    check("gist@B (stored at tier) → not in work", _day(GIST_B) not in by_day)
    check("fresh@2 → never in work", _day(2) not in by_day)
    check("orphan (no narrative) detected", "2025-01-01" in orphans)
    check("malformed count returned", malformed == 0)
    check("create carries raw originals", isinstance(by_day[_day(GIST_A)]["raw"], list) and by_day[_day(GIST_A)]["raw"])
    conn.close()


def test_plan_work_era_create():
    print("plan_work true ERA create (age >= ERA_DAYS, no stored obs):")
    conn = build_synthetic_db(extra_narr=[(_day(120), "very old day, never stored")])
    work, orphans, _ = ea.plan_work(conn, now=NOW)
    item = {w["day"]: w for w in work}.get(_day(120))
    check("era day with no stored obs → create@era",
          item is not None and item["action"] == "create" and item["tier"] == "era")
    conn.close()


def test_plan_work_zombie_fresh():
    print("plan_work zombie: a stored day that rolled up FRESH → orphan (QA CASE 4):")
    # A stored gist for a day that is actually only 3 days old (clock skew / re-added narrative).
    conn = build_synthetic_db(extra_narr=[(_day(3), "young day")],
                              extra_store=[(ea.build_stored_content(_day(3), "gist", "zombie gist"),)])
    work, orphans, _ = ea.plan_work(conn, now=NOW)
    check("now-fresh stored day flagged as orphan-to-prune", _day(3) in orphans)
    check("now-fresh stored day not queued as work", _day(3) not in {w["day"] for w in work})
    conn.close()


def test_load_view():
    print("load_view fresh + tail (stored / fallback / stored-stale):")
    conn = build_synthetic_db()
    v = ea.load_view(conn, now=NOW)
    check("one fresh day, verbatim", len(v["fresh"]) == 1 and "fresh work day" in v["fresh"][0][3])
    tail = {t[0]: t for t in v["tail"]}
    check("gist@A falls back (no stored)", tail[_day(GIST_A)][5] == "fallback")
    check("gist@B uses stored text", tail[_day(GIST_B)][5] == "stored" and tail[_day(GIST_B)][4] == "already-compressed gist text")
    check("era@100 stored-as-gist → 'stored-stale'", tail[_day(100)][5] == "stored-stale")
    check("tail newest-first", [t[0] for t in v["tail"]] == sorted([t[0] for t in v["tail"]], reverse=True))
    conn.close()


def test_load_view_to_render_horizon():
    print("load_view -> render_blocks: the horizon reads roll_up's real age:")
    # The hook (not in this repo) hides a day based on the age load_view hands it. This
    # runs the two together so a change to roll_up's age, or to the order of the tail
    # tuple, cannot silently switch the horizon off.
    h = hook.LOAD_HORIZON_DAYS
    conn = build_synthetic_db(extra_narr=[(_day(h), "day at the horizon"),
                                          (_day(h + 1), "day past the horizon")])
    v = ea.load_view(conn, now=NOW)
    conn.close()
    tail = {t[0]: t for t in v["tail"]}
    check("tail carries each day's real age", tail[_day(h)][2] == h and tail[_day(h + 1)][2] == h + 1)
    joined = "\n".join(hook.render_blocks(v))
    check("horizon day loads end to end", "day at the horizon" in joined)
    check("day past the horizon is left out end to end", "day past the horizon" not in joined)


def test_plan_work_late_narrative_on_stored_day():
    print("plan_work: a narrative saved after its day was compressed re-queues the day:")
    # The fixture's stored entries are written at 2026-06-18T00:00; this narrative is
    # stamped with the GIST_B day but saved nine hours AFTER that entry was written.
    conn = build_synthetic_db(extra_narr=[(_day(GIST_B), "late save for a stored day",
                                           "2026-06-18T09:00:00.000Z")])
    work, _orphans, _ = ea.plan_work(conn, now=NOW)
    item = {w["day"]: w for w in work}.get(_day(GIST_B), {})
    check("day with a narrative newer than its stored entry is queued again",
          item.get("action") == "recompress")
    check("the queued day carries both narratives as source", len(item.get("raw", [])) == 2)
    conn.close()
    # QA 2026-12-09 TA-7: a replay written after the switch and naming a stored day takes
    # the same late-narrative path (filed under its named day, so the day re-queues).
    conn = build_synthetic_db(extra_narr=[(None, f"[replay] [{_day(GIST_B)}] replayed save",
                                           ed.REPLAY_BY_WORK_DAY_SINCE)])
    work, _orphans, _ = ea.plan_work(conn, now=NOW)
    item = {w["day"]: w for w in work}.get(_day(GIST_B), {})
    check("a post-switch replay naming a stored day re-queues that day",
          item.get("action") == "recompress" and len(item.get("raw", [])) == 2)
    conn.close()
    # The same narrative saved BEFORE the entry was written changes nothing.
    conn = build_synthetic_db(extra_narr=[(_day(GIST_B), "early save for a stored day",
                                           "2026-06-17T09:00:00.000Z")])
    work, _orphans, _ = ea.plan_work(conn, now=NOW)
    check("day whose narratives all predate its stored entry is left alone",
          _day(GIST_B) not in {w["day"] for w in work})
    conn.close()
    # A write time that is not in the server's format is ignored, not compared: 'unknown'
    # (old migrated rows) sorts above every real time and would queue a day forever.
    conn = build_synthetic_db(extra_narr=[(_day(GIST_B), "migrated row", "unknown")])
    work, _orphans, _ = ea.plan_work(conn, now=NOW)
    check("an unreadable narrative time does not queue the day",
          _day(GIST_B) not in {w["day"] for w in work})
    conn.close()
    # ...and it must not hide a real late narrative on the same day.
    conn = build_synthetic_db(extra_narr=[(_day(GIST_B), "migrated row", "unknown"),
                                          (_day(GIST_B), "real late save", "2026-06-18T09:00:00.000Z")])
    work, _orphans, _ = ea.plan_work(conn, now=NOW)
    check("a real late narrative is still seen beside an unreadable time",
          _day(GIST_B) in {w["day"] for w in work})
    conn.close()
    # A stored entry whose own write time is unreadable gives no evidence either way.
    conn = build_synthetic_db(
        extra_narr=[(_day(GIST_A), "narrative for a day stored with a hand-typed time",)],
        extra_store=[(ea.build_stored_content(_day(GIST_A), "gist", "hand-inserted gist"),
                      "2026-06-01 00:00:00")])
    work, _orphans, _ = ea.plan_work(conn, now=NOW)
    check("a stored entry with an unreadable time is not re-queued on a guess",
          _day(GIST_A) not in {w["day"] for w in work})
    conn.close()
    # Two active entries for one day (the agent added instead of superseding): the NEWER
    # entry's time is the one that counts, so a narrative saved between them is covered.
    conn = build_synthetic_db(
        extra_narr=[(_day(GIST_B), "saved between the two entries", "2026-06-15T09:00:00.000Z")],
        extra_store=[(ea.build_stored_content(_day(GIST_B), "gist", "older duplicate"),
                      "2026-06-10T00:00:00.000Z")])
    work, _orphans, _ = ea.plan_work(conn, now=NOW)
    check("with duplicate entries the newer one decides (no requeue)",
          _day(GIST_B) not in {w["day"] for w in work})
    conn.close()


def test_format_plan_render():
    print("_format_plan renders create/recompress/orphan/malformed:")
    conn = build_synthetic_db(extra_store=[("junk no key",)])
    work, orphans, malformed = ea.plan_work(conn, now=NOW)
    txt = ea._format_plan(work, orphans, malformed)
    check("header reports malformed count", "malformed key(s)" in txt and "MALFORMED:" in txt)
    check("renders a CREATE block", "CREATE" in txt)
    check("renders the RECOMPRESS supersede pointer", "supersede this exact stored obs" in txt)
    check("lists orphans", "2025-01-01" in txt)
    check("includes original narratives", "era day stored only as gist" in txt)
    conn.close()


def test_format_plan_cap():
    print("_format_plan caps the days per run and deferred days return:")
    cap, extra = ea.MAX_PLAN_DAYS, 3
    # cap + 3 queued days: build_synthetic_db always queues two (GIST_A, 100), the rest are
    # era days from age 101 up.
    more = [(_day(101 + i), f"backlog day {i}") for i in range(cap + extra - 2)]
    conn = build_synthetic_db(extra_narr=more)
    work, orphans, malformed = ea.plan_work(conn, now=NOW)
    check("control: the queue is 3 days over the cap", len(work) == cap + extra)
    txt = ea._format_plan(work, orphans, malformed)
    listed = [ln.split()[1] for ln in txt.splitlines() if ln.startswith("===== ")]
    check("lists exactly the cap, in plan order", listed == [w["day"] for w in work[:cap]])
    check("header says how many were deferred", f"# {extra} deferred:" in txt)

    # Do what the agent does with that plan: write an entry for every listed day. (The old
    # entry of a recompressed day stays; read_stored takes the newest one per day.)
    tier = {w["day"]: w["tier"] for w in work}
    conn.executemany("INSERT INTO observations (entity_id, content, created_at) VALUES (2, ?, ?)",
                     [(ea.build_stored_content(d, tier[d], "written"), "2026-06-18T01:00:00.000Z")
                      for d in listed])
    again, orphans, malformed = ea.plan_work(conn, now=NOW)
    check("the next plan holds exactly the deferred days",
          [w["day"] for w in again] == [w["day"] for w in work[cap:]])
    check("a plan within the cap mentions no deferral",
          "deferred" not in ea._format_plan(again, orphans, malformed))
    # Both sides of the boundary: one day over the cap is deferred, exactly the cap is not.
    check("one day over the cap is reported as 1 deferred",
          "# 1 deferred:" in ea._format_plan(work[:cap + 1], [], 0))
    check("a queue of exactly the cap defers nothing",
          "deferred" not in ea._format_plan(work[:cap], [], 0))
    conn.close()


# ── Part 2 — episodic_decay date edges ──────────────────────────────────────────

def test_decay_date_edges():
    print("episodic_decay date edges:")
    check("_day_of uses content stamp", ed._day_of("[2026-05-01] x", "2026-06-01T00:00:00Z") == "2026-05-01")
    check("_day_of falls back to created_at", ed._day_of("no stamp", "2026-06-01T09:00:00Z") == "2026-06-01")
    check("_day_of sentinel on null created_at (no empty key)", ed._day_of("no stamp", None) == "0000-00-00")
    check("_day_of sentinel on non-date created_at", ed._day_of("x", "not-a-date") == "0000-00-00")
    check("tier_for future date clamps to fresh (not negative)", ed.tier_for("2026-12-25", NOW) == "fresh")
    check("tier_for unparseable → fresh", ed.tier_for("2026-13-99", NOW) == "fresh")
    check("tier_for a mid-window age is gist", ed.tier_for(_day(GIST_A), NOW) == "gist")
    check("tier_for an old age is era", ed.tier_for(_day(100), NOW) == "era")
    # The exact edges: the last fresh day, the first gist day, the last gist day, the
    # first era day. An off-by-one in either comparison flips one of these four.
    check("last fresh day", ed.tier_for(_day(ed.FRESH_DAYS - 1), NOW) == "fresh")
    check("first gist day", ed.tier_for(_day(ed.FRESH_DAYS), NOW) == "gist")
    check("last gist day", ed.tier_for(_day(ed.ERA_DAYS - 1), NOW) == "gist")
    check("first era day", ed.tier_for(_day(ed.ERA_DAYS), NOW) == "era")
    # Replays (issue #110): a replay written BEFORE the switch keeps its write date, so
    # the old replays stay put (filing them all by named date was withdrawn on
    # 2026-11-30); one written at or after the switch is filed under the day it names.
    since = ed.REPLAY_BY_WORK_DAY_SINCE
    check("_day_of keeps an old [replay] under its write date",
          ed._day_of("[replay] [2026-05-01] x", "2026-06-10T00:00:00.000Z") == "2026-06-10")
    check("_day_of files a [replay] written AT the switch under its named date",
          ed._day_of("[replay] [2026-12-05] x", since) == "2026-12-05")
    check("_day_of files a [replay] written after the switch under its named date",
          ed._day_of("[replay] [2026-12-05] x", "2026-12-20T03:00:00.000Z") == "2026-12-05")
    check("_day_of keeps a [replay] written 1 ms before the switch under its write date",
          ed._day_of("[replay] [2026-12-05] x", "2026-12-09T13:59:59.999Z") == "2026-12-09")
    # A created_at outside the server's fixed format cannot be compared as text
    # ('unknown' would sort above every real time), so it never unlocks the named date.
    check("_day_of ignores the named date when created_at is not server-format",
          ed._day_of("[replay] [2026-12-05] x", "unknown") == "0000-00-00")
    check("_day_of: the replay rule needs the exact '[replay] [' prefix",
          ed._day_of("[replay][2026-12-05] x", "2026-12-20T03:00:00.000Z") == "2026-12-20")
    # QA 2026-12-09 TA-7: cases the first round left open.
    check("_day_of: a replay with no created_at returns the sentinel (no TypeError)",
          ed._day_of("[replay] [2026-12-05] x", None) == "0000-00-00")
    check("_day_of: leading whitespace before a post-switch replay is ignored",
          ed._day_of("  [replay] [2026-12-05] x", "2026-12-20T03:00:00.000Z") == "2026-12-05")
    check("_day_of: '[replay] [date]' later in the text does not count (start only)",
          ed._day_of("note [replay] [2026-12-05] x", "2026-12-20T03:00:00.000Z") == "2026-12-20")
    check("_day_of: a created_at without milliseconds is not server-format",
          ed._day_of("[replay] [2026-12-05] x", "2026-12-20T03:00:00Z") == "2026-12-20")
    check("_day_of: a date-range replay files under the range's first day",
          ed._day_of("[replay] [2026-12-05/12-06] x", "2026-12-20T03:00:00.000Z") == "2026-12-05")


def test_load_skips_non_narrative_types():
    """Issue #110: rows typed as something other than 'narrative' (save agents have
    filed system facts here) are not read as narratives; untyped rows still are,
    because real narratives have been written without a type."""
    conn = build_synthetic_db()
    rows = [("[2026-12-03] SYSTEM FACT: swap is a btrfs subvolume", "fact"),
            ("[2026-12-04] experiential note", "emotional"),
            ("[2026-12-06] empty-typed narrative", ""),
            ("[2026-12-07] untyped real narrative", None),
            ("[2026-12-08] typed narrative", "narrative")]
    for content, mtype in rows:
        conn.execute("INSERT INTO observations (entity_id, content, created_at, memory_type)"
                     " VALUES (1, ?, '2026-12-09T04:00:00.000Z', ?)", (content, mtype))
    got = [c for _, c, _ in ed.load_session_narratives(conn)]
    check("loader skips a 'fact'-typed row on session-narratives",
          not any("SYSTEM FACT" in c for c in got))
    check("loader skips an 'emotional'-typed row", "[2026-12-04] experiential note" not in got)
    check("loader keeps an empty-typed ('') narrative", "[2026-12-06] empty-typed narrative" in got)
    check("loader keeps an untyped (NULL) narrative", "[2026-12-07] untyped real narrative" in got)
    check("loader keeps a 'narrative'-typed row", "[2026-12-08] typed narrative" in got)
    # Control: the fixture's own untyped rows (4 of them) must all still load, or the
    # filter dropped more than the two non-narrative rows.
    check("loader keeps every fixture row (4 untyped + 3 kept above)", len(got) == 7)
    # QA 2026-12-09 XFK-4: a soft-deleted entity supplies nothing.
    conn.execute("UPDATE entities SET superseded_at = '2026-12-09T05:00:00.000Z' WHERE id = 1")
    check("loader reads nothing from a soft-deleted session-narratives entity",
          ed.load_session_narratives(conn) == [])


# ── Part 3 — the load hook (pure functions) ─────────────────────────────────────

def test_plan_chunks_basic():
    print("hook plan_chunks packing:")
    blocks = [f"### day{i}\n" + "x" * 2000 for i in range(8)]
    chunks = hook.plan_chunks(blocks)
    check("packs into multiple chunks", len(chunks) >= 2)
    for i in range(len(chunks)):
        check(f"chunk {i} within budget", len(hook.build_chunk_text(chunks, i)) <= hook.PAYLOAD_BUDGET)
    check("past-end chunk is empty", hook.build_chunk_text(chunks, len(chunks)) == "")


def test_plan_chunks_oversized_truncation():
    print("hook plan_chunks single oversized block (QA CASE 3):")
    huge = "### giant day\n" + ("y" * 20000)
    chunks = hook.plan_chunks([huge])
    check("oversized block → exactly one chunk", len(chunks) == 1)
    txt = hook.build_chunk_text(chunks, 0)
    check("truncation flag appended", "[truncated" in txt)
    check("chunk stays within stdout budget", len(txt) <= hook.PAYLOAD_BUDGET)


def test_render_blocks_flags():
    print("hook render_blocks flags fallback / stored-stale:")
    view = {"fresh": [("2026-06-17", 1, 2, "verbatim text")],
            "tail": [("2026-06-08", "gist", 10, 1, "g", "stored"),
                     ("2026-05-29", "gist", 20, 1, "f", "fallback"),
                     ("2026-04-20", "era", 59, 1, "s", "stored-stale")]}
    blocks = hook.render_blocks(view)
    joined = "\n".join(blocks)
    check("fresh rendered verbatim", "verbatim text" in joined and "FRESH" in joined)
    check("fallback flagged uncompressed", "uncompressed — pending weekly compression" in joined)
    check("stored-stale flagged pending recompression", "pending recompression" in joined)
    # An uncompressed aged day is cut to FALLBACK_CAP with a flag; stored and fresh text
    # of the same length is left whole (the cap is for the fallback state only).
    # "q" fills exactly the part that must be kept and "z" the part that must go, so a
    # cut that kept the END of the day instead of its start would fail. Neither letter
    # appears in any header or in the cut flag.
    long_text = "q" * hook.FALLBACK_CAP + "z" * 500
    capped = hook.render_blocks({"fresh": [("2026-06-17", 1, 1, long_text)],
                                 "tail": [("2026-06-01", "gist", 17, 1, long_text, "fallback"),
                                          ("2026-05-29", "gist", 20, 1, long_text, "stored")]})
    check("fallback day keeps its first FALLBACK_CAP characters and drops the rest",
          capped[1].count("q") == hook.FALLBACK_CAP and "z" not in capped[1])
    check("fallback cut is flagged with both sizes",
          f"cut at {hook.FALLBACK_CAP} of {len(long_text)}" in capped[1])
    check("stored day not cut", capped[2].count("z") == 500)
    check("fresh day not cut", capped[0].count("z") == 500)
    at_cap = hook.render_blocks({"fresh": [], "tail": [
        ("2026-06-01", "gist", 17, 1, "z" * hook.FALLBACK_CAP, "fallback")]})
    check("fallback day exactly at the cap is left whole", "cut at" not in at_cap[0])
    # Days past the load horizon are left out and counted in one closing line; the day
    # exactly at the horizon still loads.
    edge = hook.LOAD_HORIZON_DAYS
    far = hook.render_blocks({"fresh": [], "tail": [
        ("2026-03-20", "era", edge, 1, "at the horizon", "stored"),
        ("2026-03-19", "era", edge + 1, 1, "just past it", "stored"),
        ("2026-01-01", "era", edge + 80, 1, "long past it", "stored")]})
    far_joined = "\n".join(far)
    check("day at the horizon loads", "at the horizon" in far_joined)
    check("days past the horizon are not loaded",
          "just past it" not in far_joined and "long past it" not in far_joined)
    check("closing line counts the days left out", far[-1].startswith("_2 older day(s)"))
    # A hidden day may never have been compressed, so the line must name both stores.
    check("closing line names both places a hidden day can live",
          "episodic-autobiography" in far[-1] and "session-narratives" in far[-1])
    check("no closing line when nothing is left out", len(at_cap) == 1)


def test_hook_overflow_warning():
    print("hook overflow warning fires on last configured chunk (QA gap):")
    big_view = {"fresh": [], "tail": [(f"2026-{m:02d}-01", "gist", 60, 1, "z" * 4000, "stored")
                                      for m in range(1, 13)]}
    fake_ea = types.SimpleNamespace(load_view=lambda conn: big_view)
    orig_helpers, orig_payload = hook.load_helpers, hook.read_payload
    hook.load_helpers = lambda: fake_ea
    hook.read_payload = lambda: {"source": "startup"}
    try:
        # Many 4000-char blocks → far more than 4 chunks. Warning only on chunk == max-1.
        last = hook._main_inner(types.SimpleNamespace(chunk=3, max_entries=4))
        mid = hook._main_inner(types.SimpleNamespace(chunk=0, max_entries=4))
        check("overflow warning present on last configured chunk", "AUTOBIOGRAPHY CONFIG" in last)
        check("no overflow warning on chunk 0", "AUTOBIOGRAPHY CONFIG" not in mid)
    finally:
        hook.load_helpers, hook.read_payload = orig_helpers, orig_payload


def test_hook_empty_view():
    print("hook empty view → benign skip, not an error:")
    fake_ea = types.SimpleNamespace(load_view=lambda conn: {"fresh": [], "tail": []})
    orig_helpers, orig_payload = hook.load_helpers, hook.read_payload
    hook.load_helpers = lambda: fake_ea
    hook.read_payload = lambda: {"source": "startup"}
    try:
        c0 = hook._main_inner(types.SimpleNamespace(chunk=0, max_entries=4))
        c1 = hook._main_inner(types.SimpleNamespace(chunk=1, max_entries=4))
        check("chunk 0 says 'no day-entries'", "no day-entries" in c0)
        check("chunk 1 silent", c1 == "")
    finally:
        hook.load_helpers, hook.read_payload = orig_helpers, orig_payload


def test_hook_import_unavailable():
    print("hook import-unavailable → exit 0 + [UNAVAILABLE] (always-exit-0 contract):")
    orig_helpers, orig_payload = hook.load_helpers, hook.read_payload

    def boom():
        raise hook.AutobiographyUnavailable("ModuleNotFoundError: simulated repo-moved")
    hook.load_helpers = boom
    hook.read_payload = lambda: {"source": "startup"}
    try:
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = hook.main()
        out = buf.getvalue()
        check("main() returns 0", rc == 0)
        check("envelope labeled [UNAVAILABLE]", "[UNAVAILABLE]" in out)
    finally:
        hook.load_helpers, hook.read_payload = orig_helpers, orig_payload


def test_warn_if_slow():
    print("hook warn_if_slow fires above the threshold, silent below:")
    orig = hook.HOOK_EXEC_LOG
    tmp = pathlib.Path("/tmp/claude/test_slowwarn.log")
    tmp.parent.mkdir(parents=True, exist_ok=True)
    tmp.write_text("")
    hook.HOOK_EXEC_LOG = tmp
    try:
        hook.warn_if_slow(time.monotonic() - 5.0, "TestSlow")   # 5s elapsed → over 4s threshold
        hook.warn_if_slow(time.monotonic(), "TestFast")          # ~0s → silent
        lines = tmp.read_text().splitlines()
        check("slow run wrote exactly one WARN", len([l for l in lines if "slow SessionStart hook" in l]) == 1)
        check("the WARN names the slow hook + is health-check-parseable",
              any("TestSlow" in l and " | WARN:" in l for l in lines))
        check("fast run wrote nothing", not any("TestFast" in l for l in lines))
    finally:
        hook.HOOK_EXEC_LOG = orig
        tmp.unlink(missing_ok=True)


# ── Part 4 — live hook subprocess smoke (read-only) ─────────────────────────────

def _run_hook(chunk, source="startup"):
    payload = json.dumps({"source": source, "cwd": "/home/dustin/Claude"})
    # --max-entries=24, the count configured in settings.json (2026-11-30): this runs the
    # REAL hook, whose chunk 0 writes OR clears the real statusline flag from the number
    # passed here. 4 wrote a false warning; 999 would erase a true one. With the real
    # count the flag ends in the state a real session start would leave it.
    return subprocess.run([sys.executable, HOOK_PATH, f"--chunk={chunk}", "--max-entries=24"],
                          input=payload, capture_output=True, text=True, timeout=30)


def test_live_hook_smoke():
    print("live hook smoke (read-only, real memory.db):")
    r = _run_hook(0)
    check("hook exits 0", r.returncode == 0)
    out = r.stdout.strip()
    check("chunk 0 within stdout cap", len(out) <= 10000)
    try:
        env = json.loads(out.splitlines()[0]) if out else {}
        ctx = env.get("hookSpecificOutput", {}).get("additionalContext", "")
        check("chunk 0 is a valid SessionStart envelope",
              env.get("hookSpecificOutput", {}).get("hookEventName") == "SessionStart")
        # Distinguish a HEALTHY load (chunk framing) from a degraded/error envelope —
        # the previous "EPISODIC AUTOBIOGRAPHY in ctx" assertion was vacuous (every error
        # envelope contains that string too).
        check("chunk 0 is a real load, not an error envelope",
              ("(chunk 1 of" in ctx) or ("no day-entries" in ctx) or ("memory.db not found" in ctx))
        check("no error label in a healthy load",
              not any(lbl in ctx for lbl in ("[FAILED]", "[DB ERROR]", "[UNAVAILABLE]", "[BAD ARGS]")))
    except (json.JSONDecodeError, IndexError):
        check("chunk 0 parses as JSON", False)
    rr = _run_hook(0, source="resume")
    check("resume exits 0 and says 'resume detected'", rr.returncode == 0 and "resume detected" in rr.stdout)
    # Index 99, not 9: the live autobiography has needed more than nine chunks since
    # September (13 on 2026-11-30), so "9" was a real chunk and this check was failing.
    far = _run_hook(99)
    check("far past-end chunk silent, and exits 0", far.returncode == 0 and far.stdout.strip() == "")


if __name__ == "__main__":
    needs_hook = {test_load_view_to_render_horizon, test_plan_chunks_basic,
                  test_plan_chunks_oversized_truncation, test_render_blocks_flags,
                  test_hook_overflow_warning, test_hook_empty_view, test_hook_import_unavailable,
                  test_warn_if_slow, test_live_hook_smoke}
    skipped = 0
    for t in (test_format_roundtrip, test_read_stored_malformed, test_plan_work,
              test_plan_work_era_create, test_plan_work_zombie_fresh, test_load_view,
              test_load_view_to_render_horizon, test_plan_work_late_narrative_on_stored_day,
              test_format_plan_render, test_format_plan_cap, test_decay_date_edges,
              test_load_skips_non_narrative_types, test_plan_chunks_basic,
              test_plan_chunks_oversized_truncation, test_render_blocks_flags,
              test_hook_overflow_warning, test_hook_empty_view, test_hook_import_unavailable,
              test_warn_if_slow, test_live_hook_smoke):
        if hook is None and t in needs_hook:
            print(f"SKIP {t.__name__}: {HOOK_PATH} is not on this machine")
            skipped += 1
            continue
        t()
    print(f"\n{PASS} passed, {FAIL} failed" + (f", {skipped} tests skipped" if skipped else ""))
    sys.exit(1 if FAIL else 0)
