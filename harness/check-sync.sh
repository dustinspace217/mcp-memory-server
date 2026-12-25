#!/usr/bin/env bash
# harness/check-sync.sh — report hook and skill files whose deployed copy differs.
#
# What it does: for every file install.sh installs (those directly under
# harness/hooks/ and inside each harness/skills/ folder), rewrite its origin
# paths exactly as install.sh would (substitute_paths from paths.sh) and compare
# the result byte for byte with the deployed copy under $CLAUDE_HOME. Prints
# one line per file that differs or is not deployed, then a summary line. Also
# warns when this clone's pre-push hook is missing, cannot run, is not a copy, or
# differs from this branch's.
# That warning needs this script to run, and only the repo's own pre-push hook
# runs it by itself: a clone with no hook, or with some other hook, pushes
# without any warning until someone runs this script by hand.
#
# Receives: optionally `--ref <commit>`. Without it the files are read from the
# working tree; with it they are read from that commit, unpacked to a temporary
# folder. .githooks/pre-push uses that to check the commit being PUSHED, not
# whatever happens to be in the working tree (QA 2026-12-09 CR-1/XFA-1:
# a synced but uncommitted tree let a drifted commit through). Honors
# CLAUDE_HOME / WORKSPACE_BASE / AUDIT_STATE_DIR like install.sh does.
# Returns (exit code): 0 = every file in sync, or SKIP (nothing deployed on
# this machine to compare); 1 = at least one file differs or is missing (only a
# warning, and 0, when none of the repo's hooks are deployed here); 2 = the check
# could not run (bad argument, unreadable commit, a path paths.sh refuses, a
# symlink with nothing in the repo to compare, a file that cannot be read, or
# zero hook files found, which would otherwise read as a vacuous "all in sync").
#
# Why byte comparison: a line-count comparison missed real drift during the
# 2026-12-08 review (memory-save-gate.sh had equal line counts in both copies
# and still differed on one line). Why the path rewrite first: the repo keeps
# the origin machine's paths, so a plain cmp would flag every file on any
# other machine.
#
# Not covered: harness/hooks/tests/, harness/prompts/, harness/scripts/ and
# harness/audit/ (install.sh installs none of them), and hooks or skills
# deployed on this machine that the repo does not ship (most of those are private
# and unrelated, so they cannot be treated as drift). Direction is reported, not
# decided: when a file differs, look at both copies before copying either way.
#
# Alarm budget (workspace rule): output classes SYNC / DIFFERS / MISSING /
# WARN / SKIP / ERROR. A WARN repeats on every run until resolved and never
# changes the exit code. Run from .githooks/pre-push, a difference blocks the
# push every time until the copies match (re-surfaces until resolved); `git push
# --no-verify` is the deliberate override.

set -euo pipefail

HARNESS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$HARNESS_DIR/.." && pwd)"
# shellcheck source=SCRIPTDIR/paths.sh
source "$HARNESS_DIR/paths.sh"

ref=""
if [[ $# -gt 0 ]]; then
	if [[ $# -eq 2 && "$1" == "--ref" && -n "$2" ]]; then
		ref="$2"
	else
		echo "ERROR: usage: check-sync.sh [--ref <commit>]" >&2
		exit 2
	fi
fi

# Warn when the pre-push hook installed in this clone is absent, not executable
# (git then ignores it), not a copy but the .githooks file itself (a checked-out
# branch would supply the hook that runs, SA-1), or different from .githooks/pre-push
# in the working tree. It is a hand-made copy, so nothing else notices (FX-1). Which
# of two different ones is newer is not known here: on an older branch it can be the
# installed one, so the message must not say to replace it (AT-5). A warning only,
# since the hook says nothing about the files compared below. First of all the
# checks, so a machine with nothing deployed gets it too (XFK-3). git names the
# hooks folder (a linked worktree shares its main clone's) relative to the repo root
# unless it lies elsewhere. Outside a git clone there is no hook to check.
if hook="$(git -C "$REPO_ROOT" rev-parse --git-path hooks/pre-push 2>/dev/null)"; then
	[[ "$hook" == /* ]] || hook="$REPO_ROOT/$hook"
	see="(harness/README.md, Updating the harness)"
	# Name a symlink's target: a plain cp would overwrite that file instead.
	link=""
	[[ -L "$hook" ]] && link=" (a symlink to $(readlink "$hook"))"
	if [[ ! -f "$hook" ]]; then
		echo "WARN: no pre-push hook at $hook, so pushes from this clone are not checked $see."
	elif [[ "$hook" -ef "$REPO_ROOT/.githooks/pre-push" ]]; then
		echo "WARN: $hook$link is not a copy but the .githooks file itself, so any branch you check out supplies the hook that runs. Install a copy $see."
	elif [[ ! -x "$hook" ]]; then
		echo "WARN: $hook$link is not executable, so git ignores it and pushes from this clone are not checked (chmod +x it)."
	elif ! cmp -s "$REPO_ROOT/.githooks/pre-push" "$hook"; then
		echo "WARN: $hook$link differs from .githooks/pre-push in this working tree. Compare the two before copying: on an older branch the installed one may be the newer $see."
	fi
fi

# Hooks and skills can be deployed one without the other. Without the hooks folder
# the skills are still compared (XFA-4).
if [[ ! -d "$CLAUDE_HOME/hooks" ]]; then
	echo "SKIP: no deployed hooks at $CLAUDE_HOME/hooks, so no hook files are compared."
	[[ -d "$CLAUDE_HOME/skills" ]] || exit 0
fi

# The harness/ folder to compare: this clone's working tree, or with --ref the
# commit unpacked into a temporary folder. Unpacking (rather than listing the
# commit with git ls-tree) lets both modes walk the files with the same globs
# install.sh uses, so they agree on dotfiles (never installed) and on symlinks
# (the content they point to is installed); ls-tree got both wrong (WC-5).
root="$REPO_ROOT"
if [[ -n "$ref" ]]; then
	if ! git -C "$REPO_ROOT" rev-parse --verify --quiet "$ref^{commit}" >/dev/null; then
		echo "ERROR: cannot read commit '$ref' in $REPO_ROOT" >&2
		exit 2
	fi
	unpacked="$(mktemp -d)" || exit 2
	trap 'rm -rf "$unpacked"' EXIT
	root="$unpacked/tree"
	# Read the commit into a throwaway index and check that out, leaving the
	# clone's own index alone. Not `git archive`: it leaves out files marked
	# export-ignore in .gitattributes, and a file left out is a file not compared
	# (CR-2/TA-2/AT-2).
	{ GIT_INDEX_FILE="$unpacked/index" git -C "$REPO_ROOT" read-tree "$ref" &&
		GIT_INDEX_FILE="$unpacked/index" git -C "$REPO_ROOT" checkout-index --all --prefix="$root/"; } ||
		{ echo "ERROR: could not unpack commit '$ref'" >&2; exit 2; }
fi
src_dir="$root/harness"

# Stop on a broken symlink: the loop below would skip it without a word (TA-2).
# With --ref that includes a relative link out of the repo, which install.sh can
# follow from this clone but which leads nowhere once the commit is unpacked
# (XFK-2). $here is where it leads from this clone (-m, since the link's own folder
# may not exist in the branch that is checked out). Two such links are never
# compared, so they do not stop the check (FX-3): one to a folder where install.sh
# takes only files, and one in a skill that is not deployed. Bounded like that loop.
for src in "$src_dir"/skills "$src_dir"/skills/* "$src_dir"/hooks/* "$src_dir"/skills/*/*; do
	[[ -L "$src" && ! -e "$src" ]] || continue
	name="${src#"$src_dir/"}"
	here="$(realpath -m "$HARNESS_DIR/$(dirname "$name")/$(readlink "$src")")"
	[[ -d "$here" && ( "$name" == hooks/* || "$name" == skills/*/* ) ]] && continue
	skill="${name#skills/}"
	if [[ -e "$here" && "$name" == skills/* && ! -d "$CLAUDE_HOME/skills/${skill%%/*}" ]]; then
		echo "WARN: $name is in the repo, but that skill is not deployed on this machine."
		continue
	fi
	echo "ERROR: harness/$name${ref:+ at $ref} is a symlink to $(readlink "$src"), which is not in the repo, so it cannot be compared." >&2
	exit 2
done
# Refuse up front if paths.sh rejects a configured path, so that failure is an
# ERROR (exit 2), not a DIFFERS line for every file.
substitute_paths - </dev/null >/dev/null || exit 2

# realpath, since the temporary folder may itself sit behind a symlink.
real_root="$(realpath "$root")" || exit 2
checked=0
hooks_found=0
hooks_deployed=0
drifted=0
# Bounded by the number of files in the two folders (small, fixed directories).
# The globs are install.sh's: files directly under hooks/, and files directly
# inside each skill folder.
for src in "$src_dir"/hooks/* "$src_dir"/skills/*/*; do
	[[ -f "$src" ]] || continue
	name="${src#"$src_dir/"}"
	target="$CLAUDE_HOME/$name"
	# A skill whose whole folder is absent was left out or removed on this
	# machine, which breaks nothing (skills load one by one, unlike the hooks
	# settings.json names), so it is reported but does not count as drift.
	if [[ "$name" == skills/* && ! -d "${target%/*}" ]]; then
		echo "WARN: $name is in the repo, but that skill is not deployed on this machine."
		continue
	fi
	if [[ "$name" == hooks/* ]]; then
		hooks_found=$((hooks_found + 1))
		[[ -d "${target%/*}" ]] || continue   # no deployed hooks folder: the SKIP line above says so
	fi
	# A file reached through a link out of the repo can be the deployed copy, which
	# would then be compared with itself (AT-3).
	if [[ "$(realpath "$src")" != "$real_root"/* ]]; then
		echo "ERROR: harness/$name${ref:+ at $ref} leads through a symlink to $(realpath "$src"), which is not in the repo, so it cannot be compared." >&2
		exit 2
	fi
	checked=$((checked + 1))
	[[ "$name" == hooks/* && -f "$target" ]] && hooks_deployed=$((hooks_deployed + 1))
	if [[ ! -f "$target" ]]; then
		echo "MISSING  $name (in the repo, not deployed at $target)"
		drifted=$((drifted + 1))
	elif [[ ! -r "$src" || ! -r "$target" ]]; then
		# Not drift, so not DIFFERS: copying one over the other is no remedy (XFK-4).
		echo "ERROR: cannot read $src or $target" >&2
		exit 2
	elif ! substitute_paths "$src" | cmp -s - "$target"; then
		echo "DIFFERS  $name (repo copy${ref:+ at $ref} vs $target)"
		drifted=$((drifted + 1))
	fi
done

# Hooks are counted on their own: with one shared count, a commit that renamed
# harness/hooks/ but kept a skill passed as SYNC (AT-1/TA-3).
if [[ $hooks_found -eq 0 ]]; then
	echo "ERROR: found no hook files under harness/hooks${ref:+ at $ref}" >&2
	exit 2
fi
if [[ $checked -eq 0 ]]; then
	echo "SKIP: none of this repo's hooks or skills are deployed on this machine."
	exit 0
fi
# With none of this repo's hooks deployed, this machine may not use the harness at
# all: its hooks folder may hold other hooks (HT-4), and a skill with the same name
# may be somebody else's (FX-8). So do not block a push over it. A deployment whose
# hooks were all deleted looks the same, hence a WARN and not a SKIP.
if [[ $drifted -gt 0 && $hooks_deployed -eq 0 ]]; then
	echo "WARN: $drifted of $checked hook and skill files differ or are missing${ref:+ (at $ref)}. None of this repo's hooks are deployed here, so this machine may not use them; not counted as a difference. If it should, run harness/install.sh."
	exit 0
fi
if [[ $drifted -gt 0 ]]; then
	echo "check-sync: $drifted of $checked hook and skill files differ from the deployed copies${ref:+ (at $ref)}."
	exit 1
fi
echo "SYNC: all $checked hook and skill files match the deployed copies${ref:+ (at $ref)}."
exit 0
