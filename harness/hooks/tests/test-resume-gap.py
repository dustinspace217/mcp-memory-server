#!/usr/bin/env python3
"""
Regression tests for resume_gap.py (added 2026-09-14; extended after QA the same day).

Why: the SessionStart loaders skipped their reload on EVERY resume, so a session
resumed six days later still carried its day-one in-flight roster. These cases
pin the contract: a fresh resume skips, a stale or never-recorded resume
reloads, a marker younger than the SIBLING window reloads (the parallel-chunk
race found in QA), a future-dated marker reloads, a payload without session_id
keeps the old skip behaviour, state corruption resolves toward reload, the
marker file stays bounded, and STATE_DIR is resolved at call time.

Same conventions as test-load-l0-context.py: stdlib only, PASS/FAIL per case,
nonzero exit on any failure. Run: python3 test-resume-gap.py
"""

import contextlib
import importlib.util
import io
import json
import os
import sys
import tempfile
import threading
import time
from pathlib import Path

MOD = Path(__file__).resolve().parent.parent / "resume_gap.py"

_spec = importlib.util.spec_from_file_location("resume_gap", MOD)
assert _spec is not None and _spec.loader is not None, f"cannot load {MOD}"
rg = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(rg)

passed = 0
failed = 0


def check(name, cond, detail=""):
	"""Record one PASS/FAIL line; never raises so one regression = one FAIL."""
	global passed, failed
	if cond:
		passed += 1
		print(f"PASS  {name}")
	else:
		failed += 1
		print(f"FAIL  {name}  {detail}")


NOW = 1_800_000_000.0
P = {"session_id": "sess-A", "source": "resume"}

with tempfile.TemporaryDirectory() as td:
	sd = Path(td)
	# The hook log line written by stale_banner must not touch the real log in tests.
	rg.HOOK_LOG = sd / "hook-execution.log"

	# 1. Never recorded -> unknown age -> reload.
	check("never-recorded resume reloads", rg.stale_resume(P, "h", now=NOW, state_dir=sd) is True)

	# 2. Recorded, then a resume well inside the fresh window -> skip.
	rg.record_load(P, "h", now=NOW, state_dir=sd)
	check("fresh resume (60 s) skips", rg.stale_resume(P, "h", now=NOW + 60, state_dir=sd) is False)

	# 3. Boundaries: 1 s under the stale threshold skips; at the threshold reloads.
	check("resume 1s under threshold skips",
	      rg.stale_resume(P, "h", now=NOW + rg.STALE_SECONDS - 1, state_dir=sd) is False)
	check("resume at threshold reloads",
	      rg.stale_resume(P, "h", now=NOW + rg.STALE_SECONDS, state_dir=sd) is True)

	# 4. SIBLING WINDOW (QA CR-1/TA-1/SLA-1): a marker written 0.2 s ago means a
	# sibling process of this same start already decided to reload -> reload too.
	# The window's upper edge: at SIBLING_WINDOW seconds it is a real resume -> skip.
	check("marker 0.2 s old -> sibling -> reload", rg.stale_resume(P, "h", now=NOW + 0.2, state_dir=sd) is True)
	check("marker at SIBLING_WINDOW -> skip",
	      rg.stale_resume(P, "h", now=NOW + rg.SIBLING_WINDOW, state_dir=sd) is False)
	check("marker 1 s under SIBLING_WINDOW -> reload",
	      rg.stale_resume(P, "h", now=NOW + rg.SIBLING_WINDOW - 1, state_dir=sd) is True)

	# 5. In-process simulation of the fan-out: N "chunks" each ask then record, in
	# parallel; every one must take the reload path (the pre-fix code let the first
	# recorder flip the rest to skip).
	rg.record_load(P, "h", now=NOW - rg.STALE_SECONDS - 10, state_dir=sd)   # stale marker
	verdicts = []
	lock = threading.Lock()

	def chunk():
		v = rg.stale_resume(P, "h", now=NOW, state_dir=sd)
		rg.record_load(P, "h", now=NOW, state_dir=sd)
		with lock:
			verdicts.append(v)

	threads = [threading.Thread(target=chunk) for _ in range(12)]
	for t in threads:
		t.start()
	for t in threads:
		t.join()
	check("12 parallel chunks all reload on a stale marker", verdicts == [True] * 12, str(verdicts))

	# 6. FUTURE-DATED marker (clock stepped backwards): negative age -> reload, not
	# a silent skip until wall time catches up (TA-10 / SLA).
	rg.record_load(P, "h", now=NOW + 3600, state_dir=sd)
	check("future-dated marker -> reload", rg.stale_resume(P, "h", now=NOW, state_dir=sd) is True)
	rg.record_load(P, "h", now=NOW, state_dir=sd)                # restore a sane marker

	# 7. Per-hook isolation: hook "h" recorded, hook "g" did not -> "g" reloads.
	check("other hook's marker does not count", rg.stale_resume(P, "g", now=NOW + 60, state_dir=sd) is True)

	# 8. Per-session isolation: a different session_id is unknown -> reload.
	check("other session is unknown -> reload",
	      rg.stale_resume({"session_id": "sess-B"}, "h", now=NOW + 60, state_dir=sd) is True)

	# 9. No session_id -> cannot key -> keep the original skip behaviour; and
	# record_load with no session_id must not create a file.
	check("missing session_id keeps skip", rg.stale_resume({"source": "resume"}, "h", now=NOW, state_dir=sd) is False)
	check("non-dict payload keeps skip", rg.stale_resume(None, "h", now=NOW, state_dir=sd) is False)
	rg.record_load({"source": "startup"}, "nosid", now=NOW, state_dir=sd)
	check("record_load without session_id writes nothing", not (sd / "lastload-nosid.json").exists())

	# 10. Corrupt state file -> reload, no raise; record_load then repairs it.
	(sd / "lastload-h.json").write_text("{not json", encoding="utf-8")
	check("corrupt state -> reload", rg.stale_resume(P, "h", now=NOW, state_dir=sd) is True)
	rg.record_load(P, "h", now=NOW, state_dir=sd)
	check("record_load repairs corrupt state",
	      json.loads((sd / "lastload-h.json").read_text()) == {"sess-A": NOW})

	# 11. Wrong-shape state (a list) -> reload, no raise.
	(sd / "lastload-h.json").write_text("[1,2]", encoding="utf-8")
	check("list-shaped state -> reload", rg.stale_resume(P, "h", now=NOW, state_dir=sd) is True)

	# 12. Pruning: an entry older than KEEP_SECONDS disappears on the next write.
	(sd / "lastload-h.json").write_text(json.dumps({"old": NOW - rg.KEEP_SECONDS - 1, "junk": "x"}))
	rg.record_load(P, "h", now=NOW, state_dir=sd)
	check("old + non-numeric entries pruned",
	      json.loads((sd / "lastload-h.json").read_text()) == {"sess-A": NOW})

	# 13. Cap: MAX_ENTRIES + 1 sessions -> the oldest is dropped, the newest kept.
	many = {f"s{i}": NOW - i for i in range(rg.MAX_ENTRIES)}   # s0 newest ... s(N-1) oldest
	(sd / "lastload-h.json").write_text(json.dumps(many))
	rg.record_load({"session_id": "newest"}, "h", now=NOW + 1, state_dir=sd)
	after = json.loads((sd / "lastload-h.json").read_text())
	check("cap holds at MAX_ENTRIES", len(after) == rg.MAX_ENTRIES, f"len={len(after)}")
	check("cap drops the oldest", f"s{rg.MAX_ENTRIES - 1}" not in after and "newest" in after)

	# 14. No temp file left behind after an atomic write; and none after a FAILED
	# dump either (CR-12) -- patch json.dump to raise mid-write.
	check("no temp files left after success", not list(sd.glob("*.tmp")))
	real_dump = rg.json.dump

	def boom(*a, **k):
		raise OSError("disk full (simulated)")

	rg.json.dump = boom
	err = io.StringIO()
	with contextlib.redirect_stderr(err):
		rg.record_load(P, "h", now=NOW, state_dir=sd)
	rg.json.dump = real_dump
	check("failed dump leaves no temp file", not list(sd.glob("*.tmp")))
	check("failed dump is reported on stderr", "could not record load" in err.getvalue(), err.getvalue())

	# 15. Unwritable state dir -> record_load swallows the error and says so (hooks
	# never raise). Skipped as root, where chmod cannot make a dir unwritable.
	if os.geteuid() == 0:
		print("SKIP  unwritable state dir (running as root)")
	else:
		ro = sd / "ro"
		ro.mkdir()
		ro.chmod(0o500)
		err = io.StringIO()
		try:
			with contextlib.redirect_stderr(err):
				rg.record_load(P, "h", now=NOW, state_dir=ro / "sub")
			check("unwritable state dir does not raise", True)
			check("unwritable state dir is reported on stderr", "could not record load" in err.getvalue())
		except Exception as e:  # noqa: BLE001 -- the contract under test is "never raises"
			check("unwritable state dir does not raise", False, repr(e))
		finally:
			ro.chmod(0o700)

	# 16. stale_banner: names the age on a stale resume, the sibling case inside the
	# window, "no record" when unknown, and "" without a session_id; and it appends
	# one line to HOOK_LOG.
	(sd / "lastload-h.json").write_text("{}")                     # clear the 500-entry cap fixture
	rg.record_load(P, "h", now=NOW - 7 * 3600, state_dir=sd)
	b = rg.stale_banner(P, "h", now=NOW, state_dir=sd)
	check("banner names the age in hours", b == "STALE RESUME: last load 7.0 h ago; reloaded.", b)
	rg.record_load(P, "h", now=NOW, state_dir=sd)
	b = rg.stale_banner(P, "h", now=NOW + 0.5, state_dir=sd)
	check("banner names the sibling case", "sibling process" in b, b)
	b = rg.stale_banner({"session_id": "sess-Z"}, "h", now=NOW, state_dir=sd)
	check("banner says no record when unknown", "no record of a prior load" in b, b)
	check("banner is empty without session_id", rg.stale_banner({}, "h", now=NOW, state_dir=sd) == "")
	# XF-4: the banner itself logs nothing; record_load(banner=...) logs on success only.
	check("stale_banner writes no log line", not rg.HOOK_LOG.exists())
	rg.record_load(P, "h", now=NOW, state_dir=sd, banner=b)
	rg.record_load(P, "h", now=NOW, state_dir=sd)                # no banner -> no line
	log_lines = rg.HOOK_LOG.read_text().splitlines()
	check("record_load with a banner appends one hook-log line",
	      len(log_lines) == 1 and "| ResumeGap | h: STALE RESUME" in log_lines[0], str(log_lines))

	# 16b. stale_check: one read gives a consistent (stale, banner) pair; a fresh
	# marker gives (False, ""); no session_id gives (False, "").
	(sd / "lastload-h.json").write_text("{}")
	rg.record_load(P, "h", now=NOW - 7 * 3600, state_dir=sd)
	check("stale_check stale pair", rg.stale_check(P, "h", now=NOW, state_dir=sd) == (True, "STALE RESUME: last load 7.0 h ago; reloaded."))
	rg.record_load(P, "h", now=NOW - 60, state_dir=sd)
	check("stale_check fresh pair", rg.stale_check(P, "h", now=NOW, state_dir=sd) == (False, ""))
	check("stale_check without session_id", rg.stale_check({}, "h", now=NOW, state_dir=sd) == (False, ""))

	# 16c. A stray temp file older than a minute (a killed sibling) is swept on the
	# next record; a fresh one (a live sibling) is left alone.
	old_tmp = sd / "lastload-h.json.999999.tmp"
	old_tmp.write_text("{}")
	os.utime(old_tmp, (NOW - 10_000, time.time() - 120))
	new_tmp = sd / "lastload-h.json.999998.tmp"
	new_tmp.write_text("{}")
	rg.record_load(P, "h", now=NOW, state_dir=sd)
	check("old stray temp file swept", not old_tmp.exists())
	check("fresh sibling temp file kept", new_tmp.exists())
	new_tmp.unlink()

	# 17. STATE_DIR is resolved at CALL time (TA-8): reassigning the module constant
	# redirects calls that pass no state_dir, which is how an in-process test can
	# steer the real hooks.
	alt = sd / "alt"
	rg.STATE_DIR = alt
	rg.record_load(P, "h", now=NOW)
	check("STATE_DIR reassignment redirects default calls", (alt / "lastload-h.json").exists())

print(f"\n{passed} passed, {failed} failed")
sys.exit(1 if failed else 0)
