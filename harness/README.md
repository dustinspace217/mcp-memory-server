# Memory Server Harness

The MCP server in this repo's root provides the storage layer (knowledge graph, vector search, temporal versioning). The harness in this directory is **everything else** that makes the server actually *useful across sessions and compactions* in a real Claude Code installation:

- **Hooks** that load L0 context on session start, flag stale memory entries, gate noisy writes, save snapshots at compaction boundaries
- **Skills** (`/audit-memory`, `/checkpoint`) that orchestrate maintenance and snapshot workflows
- **CLAUDE.md fragment** that establishes the Session Protocol and Mid-Session Memory Triggers
- **Settings/MCP registration examples** showing how the pieces wire into Claude Code

The server runs without any of this. The harness is what turns a generic MCP memory tool into the kind of system the [project goals](../CLAUDE.md#project-goals) describe — "fast, accurate, drift-resistant, and directly useful in the moment."

## Source of truth

These files are **verbatim copies** of what's running on the original installation (Fedora 43 KDE, `/home/dustin/.claude/hooks/`, `/home/dustin/.claude/skills/`). Hardcoded paths still contain `/home/dustin/Claude` and `/home/dustin/.claude` — the install script substitutes those at install time so the source remains a faithful record of what's deployed.

## Quick install

```bash
cd harness
./install.sh
```

The installer is idempotent. Existing files get timestamped backups before overwrite. It does **not** touch your `settings.json`, `~/.claude.json`, or `CLAUDE.md` — those merges are printed at the end for you to apply manually.

### Configurable destinations

| Variable | Default | Purpose |
|---|---|---|
| `CLAUDE_HOME` | `$HOME/.claude` | Where Claude Code stores user config (hooks, skills, agents) |
| `WORKSPACE_BASE` | `$HOME/Claude` | Where your project directories live (parent of `mcp-memory-server/`) |
| `AUDIT_STATE_DIR` | `$HOME/.local/state/claude-memory-audit` | Watermark file for the `/audit-memory` skill |

Most users will accept the defaults. Override only if your Claude Code install lives somewhere unusual.

## What's inside

```
harness/
├── README.md                  # this file
├── install.sh                 # idempotent installer
├── paths.sh                   # path mapping shared by install.sh and check-sync.sh
├── check-sync.sh              # reports hooks and skills whose deployed copy differs (see Updating)
├── hooks/                     # 19 files — wire the server into Claude Code's lifecycle
│   ├── load-l0-context.py            # SessionStart × 3 chunks
│   ├── load-continuity-thread.py     # SessionStart per-project continuity thread
│   ├── check-memory-freshness.py     # SessionStart freshness scan
│   ├── check-memory-noise.py         # PostToolUse after writes
│   ├── memory-save-gate.sh           # Stop checkpoint
│   ├── periodic-memory-check.sh      # cron-style maintenance
│   ├── session-end-agent.sh          # SessionEnd orchestrator (launches detached save)
│   ├── sessionend-save.sh            # detached SessionEnd save worker
│   ├── sessionend-prompt.md          # prompt body for the SessionEnd agent
│   ├── save-agent-claude.sh          # runs either save agent with only the tools it needs
│   ├── condense-transcript.py        # turns the raw transcript into text the agent can read
│   ├── check-save-run.py             # judges afterwards whether the run did its work
│   ├── pre-compact-agent.sh          # PreCompact orchestrator
│   ├── precompact-prompt.md          # prompt body for the PreCompact agent
│   ├── post-compact-agent.sh         # PostCompact orchestrator
│   ├── memory-queue-lib.sh           # durable retry queue: enqueue helpers
│   ├── memory-retry-worker.sh        # durable retry queue: systemd-timer worker
│   ├── resume_gap.py                 # stale-resume detection used by both loaders
│   ├── test_check_memory_freshness.py
│   └── tests/test-resume-gap.py      # not installed
├── skills/
│   ├── audit-memory/SKILL.md
│   └── checkpoint/SKILL.md
├── scripts/
│   └── run-consolidation.sh           # weekly consolidation runner (systemd timer)
├── tests/
│   ├── test-retry-queue.sh            # sandboxed queue mechanics + producer tests
│   └── test-check-sync.sh             # check-sync.sh, paths.sh and the pre-push hook
├── settings/
│   ├── settings.hooks.example.json    # hooks block to merge into ~/.claude/settings.json
│   ├── mcp-registration.example.json  # entry to merge into ~/.claude.json mcpServers
│   ├── memory-retry.service           # systemd --user unit for the retry worker
│   └── memory-retry.timer             # every-20-min timer (Persistent=true)
└── claude-md/
    └── session-protocol.md            # paste into ~/Claude/CLAUDE.md
```

### What's intentionally not here

General-purpose code-review agents (`silent-failure-hunter`, `adversarial-tester`) and universal subagent-dispatch rules ("implementation = Sonnet min, review = Opus only") are part of the project author's broader Claude Code workflow, not specific to the memory server's runtime. Bundling them here would couple the server's install to one user's workflow defaults. They live in the source machine's `~/.claude/agents/` and top-level `CLAUDE.md` instead.

## How the pieces fit together

```
SessionStart event fires
  └─ load-l0-context.py (×3 chunks)
      └─ calls mcp__memory__get_context_layers → injects L0 rules into context
  └─ check-memory-freshness.py
      └─ scans entities with file paths in observations
      └─ flags any whose file mtime is newer than the most recent observation
      └─ writes flag report to /tmp/claude/memory-stale-flags.json

User makes a tool call (Edit, Write, etc.) — PreToolUse fires
  └─ block-sensitive-files.py  (separate concern, not in harness)

mcp__memory__add_observations or supersede_observations is called
  └─ PostToolUse → check-memory-noise.py
      └─ catches low-value observations (one-liner status, generic phrasing)
      └─ warns in stderr; does not block the write

Stop event (end of assistant turn)
  └─ memory-save-gate.sh
      └─ every ~10 turns, suggests a memory save checkpoint

PreCompact event (context window about to compress)
  └─ pre-compact-agent.sh
      └─ launches a Claude subagent with precompact-prompt.md
      └─ saves unsaved decisions/preferences/status to MCP before context is lost

PostCompact event
  └─ post-compact-agent.sh
      └─ re-loads L0 context and current project state into the compacted window

SessionEnd event
  └─ session-end-agent.sh
      └─ launches a Claude subagent with sessionend-prompt.md
      └─ extracts the session's durable outcomes into MCP entities/observations
```

## What the installer does NOT do

The installer stops short of any change that could conflict with existing config:

1. **Does not edit `~/.claude/settings.json`** — your hooks block likely has entries the harness shouldn't touch. The installer prints the snippet to merge.
2. **Does not edit `~/.claude.json`** — your MCP server registration lives here. The installer prints the `claude mcp add` command.
3. **Does not edit your `CLAUDE.md`** — the Session Protocol fragments are printed; you decide where they go and how they integrate with your existing prose.
4. **Does not build the MCP server** — that's a separate step (`npm install && npm run build` in the repo root). The installer reminds you if `../dist/index.js` is missing.
5. **Does not create the memory database** — it auto-migrates from JSONL on first run, or starts empty (see `../memory-install-instructions.md`).

## Verifying the install

After running `install.sh` and applying the printed integration steps, restart Claude Code and check:

```bash
# Server registered:
grep -A 6 '"memory"' ~/.claude.json | head -10

# Hooks present and executable:
ls -la ~/.claude/hooks/load-l0-context.py ~/.claude/hooks/check-memory-freshness.py

# Skills discoverable:
ls ~/.claude/skills/audit-memory/SKILL.md ~/.claude/skills/checkpoint/SKILL.md

# Database accessible:
sqlite3 ~/.claude/memory.db "SELECT version FROM schema_version;"
```

In a new Claude Code session, the first system reminder should contain `# MEMORY (chunk 0 of N, project=...)` — that's the L0 auto-load firing.

## Updating the harness

If a hook is updated on the source machine, find what changed with:

```bash
cd /path/to/mcp-memory-server
harness/check-sync.sh     # lists every hook or skill file whose deployed copy differs (exit 1), or SYNC (exit 0)
                          # SKIP (exit 0): nothing, or no hooks, deployed here; ERROR (exit 2): the check could not run
```

`check-sync.sh` applies the same path rewrite `install.sh` uses (`harness/paths.sh`), then compares byte for byte, so it works on any machine. `check-sync.sh --ref <commit>` checks a commit instead of the working tree. For each file it lists, compare the two copies before copying either way (`~/.claude/<name>` is the deployed one, with `<name>` as printed), copy the newer over the older, re-run until it prints SYNC, and commit. (After an ERROR, fix what it names first.) Copy a deployed file into the repo only on the source machine: anywhere else the deployed copy carries that machine's paths, which would then be published. A skill that is not deployed at all is a warning, not a difference; so is any difference on a machine where none of this repo's hooks are deployed.

On the source machine, install the push check by copying it into the clone's own hooks folder: `cp --remove-destination .githooks/pre-push .git/hooks/pre-push` (without that option, `cp` writes through an existing symlink and overwrites the file it points to). If `check-sync.sh` names a hook in some other folder, git uses that folder and ignores this copy: either `core.hooksPath` is set, or this is a linked worktree, which shares its main clone's hooks. Copy the file to the path it names, or unset `core.hooksPath` if that is the repo's own `.githooks`. Every `git push` then checks the last commit of each pushed branch (not the working tree, the commits before it, or tags) and refuses while its hooks or skills differ from the deployed copies, and scans all the pushed commits with gitleaks when it is installed (`git push --no-verify` overrides once). Do not use `git config core.hooksPath .githooks` instead: then any branch you check out, such as a contributor's pull request, supplies its own hooks and runs them on your machine. A copied hook does not update itself; copy it again after `.githooks/pre-push` changes. `check-sync.sh` warns when the installed hook is missing, not executable, not a copy, or different from the checked-out branch's; if it is different, compare the two before copying, because on an older branch the installed one may be the newer. **A clone with no hook gets no warning when it pushes:** only this hook runs `check-sync.sh` by itself, so with no hook, or a different one, the warning appears only when you run `check-sync.sh` by hand. Do that once in every new clone. Review other people's branches in a separate clone or worktree, not in the origin clone: the push check runs `harness/check-sync.sh` from the working tree, and the deployed episodic-autobiography hook imports `scripts/` from this clone at every session start, so a checked-out branch's code would run there. Tests: `bash harness/tests/test-check-sync.sh`.

The next person to run `install.sh` (including you on another machine) gets the update.

## Why bundle this with the server

[Project goals](../CLAUDE.md#the-three-durable-goals-abc) — A (reduce drift), B (faithful recall), and C (better conversations / quality code) — are not achieved by the server alone. The server is a knowledge graph store; the harness is what turns it into a memory system. Without the harness:

- L0 rules don't auto-load → drift returns at every session start
- Stale entries don't get flagged → recall produces facts that were true months ago
- Compaction loses unsaved context → conversation continuity breaks
- Noise builds up unchecked → the noise crowds out the useful observations

Each piece in this directory addresses a specific failure mode the bare server doesn't cover. The original Lumidex / Sep 2026 incident referenced in `feedback_smallest_sufficient_fix.md` is exactly the shape of failure the harness exists to prevent.
