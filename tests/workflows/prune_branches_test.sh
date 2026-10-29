#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Copyright (c) 2026 Jonathan D.A. Jewell (hyperpolymath) <j.d.a.jewell@open.ac.uk>
#
# prune_branches_test.sh — prove scripts/prune-branches.sh can fail, and can
# delete, and — just as important — prove it refuses to delete the wrong thing.
#
# The estate has form here (#203: a template work branch copied into a child
# with no common ancestor). A pruner that only ever reports "clean" looks
# exactly like a pruner that works, so every case below has a negative control
# and the surviving branches are asserted by name, not by count.
#
# Usage: bash tests/workflows/prune_branches_test.sh [--keep]

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PRUNE="$REPO_DIR/scripts/prune-branches.sh"
KEEP_ARG="${1:-}"

PASS=0; FAIL=0
ok()  { echo "  PASS: $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }

command -v git >/dev/null 2>&1 || { echo "SKIP: no git"; exit 0; }
[ -f "$PRUNE" ] || { echo "FAIL: pruner not found at $PRUNE"; exit 1; }

SCRATCH="$(mktemp -d /tmp/prune-branches.XXXXXX)"
[ "$KEEP_ARG" = "--keep" ] || trap 'rm -rf "$SCRATCH"' EXIT

# ── fixture: a freshly minted repo that inherited a template work branch ─────
# Exactly what "Include all branches" produces: the default branch plus a
# branch whose single commit is an orphan, so it shares no ancestor with main
# and cannot be opened as a pull request.
make_fixture() {
    local d="$1"
    mkdir -p "$d"
    git -C "$d" init -q -b main
    git -C "$d" config user.name  "RSR fixture"
    git -C "$d" config user.email "fixture@example.invalid"
    printf 'body\n' > "$d/README.adoc"
    git -C "$d" add README.adoc
    git -C "$d" commit -qm "Initial commit"

    # (a) an INHERITED branch: unrelated history, "Initialize <branch>" sole
    #     commit — the exact shape GitHub's template copy leaves behind.
    git -C "$d" checkout -q --orphan claude/kind-clarke-aqpe7a-root-allow
    git -C "$d" rm -rqf . >/dev/null 2>&1 || true
    printf 'copied\n' > "$d/inherited.txt"
    git -C "$d" add inherited.txt
    git -C "$d" commit -qm "Initialize claude/kind-clarke-aqpe7a-root-allow"
    git -C "$d" checkout -q main

    # (b) the machine-owned badge branch: present, and must be left alone.
    git -C "$d" checkout -q -b governance-badges
    printf '{}\n' > "$d/badge.json"
    git -C "$d" add badge.json
    git -C "$d" commit -qm "badges: K9 grid"
    git -C "$d" checkout -q main

    # (c) a declared extra: the deed says this one is meant to be here.
    git -C "$d" checkout -q -b declared-extra
    printf 'kept\n' > "$d/kept.txt"
    git -C "$d" add kept.txt
    git -C "$d" commit -qm "work that the contract keeps"
    git -C "$d" checkout -q main

    cat > "$d/demo_chora.deed" <<'DEED'
(deed
  (repo-deed
    (provenance
      :template-repo "hyperpolymath/rsr-template-repo"
      :template-branch "main"
      :extra-branches ("declared-extra"))))
DEED
    git -C "$d" add demo_chora.deed
    git -C "$d" commit -qm "deed"
}

has_branch() { git -C "$1" show-ref --verify --quiet "refs/heads/$2"; }

# ── case 1: report mode names the inherited branch and deletes nothing ──────
d="$SCRATCH/fixture"
make_fixture "$d"
out="$(bash "$PRUNE" --repo "$d" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] || bad "report mode exited $rc, expected 0"
grep -q 'candidate: claude/kind-clarke-aqpe7a-root-allow' <<<"$out" \
    || bad "report mode did not name the inherited branch"
grep -q 'unrelated history' <<<"$out" \
    || bad "report mode did not flag the unrelated history (#203 signature)"
grep -q 'candidate: governance-badges' <<<"$out" \
    && bad "report mode treated the badge branch as a candidate"
grep -q 'candidate: declared-extra' <<<"$out" \
    && bad "report mode treated a deed-declared extra as a candidate"
has_branch "$d" claude/kind-clarke-aqpe7a-root-allow \
    || bad "report mode DELETED the branch it was only meant to report"
[ "$FAIL" -eq 0 ] && ok "report mode: names candidates, deletes nothing"

# ── case 2: a FRESH stray is a warning, a STALE one is a failure ───────────
# The distinction is the point: a branch merged a minute ago must not fail CI,
# and a branch forgotten a month ago must. Case 2a pins the warning, 2b the
# failure (--max-age-days 0 makes the fixture's brand-new branch stale).
before=$FAIL
out="$(bash "$PRUNE" --repo "$d" --check 2>&1)"; rc=$?
[ "$rc" -eq 0 ] || bad "--check failed a candidate younger than the age threshold"
grep -qi 'recent candidate' <<<"$out" || bad "--check did not call a fresh candidate recent"
out="$(bash "$PRUNE" --repo "$d" --check --max-age-days 0 2>&1)"; rc=$?
[ "$rc" -eq 1 ] || bad "--check exited $rc with a stale candidate, expected 1"
grep -qi 'include all branches' <<<"$out" || bad "--check did not name the cause"
grep -q 'claude/kind-clarke-aqpe7a-root-allow' <<<"$out" || bad "--check did not name the branch"
has_branch "$d" claude/kind-clarke-aqpe7a-root-allow || bad "--check deleted a branch"
[ "$FAIL" -eq "$before" ] && ok "--check: fails on a stale stray, warns on a fresh one, deletes nothing"

# ── case 3: --apply removes the candidate and only the candidate ───────────
before=$FAIL
bash "$PRUNE" --repo "$d" --apply >/dev/null 2>&1
[ "$?" -eq 0 ] || bad "--apply exited non-zero"
has_branch "$d" claude/kind-clarke-aqpe7a-root-allow \
    && bad "--apply left the inherited branch in place"
has_branch "$d" main            || bad "--apply deleted the default branch"
has_branch "$d" governance-badges || bad "--apply deleted the badge branch"
has_branch "$d" declared-extra  || bad "--apply deleted a deed-declared extra"
[ "$FAIL" -eq "$before" ] && ok "--apply: deletes the stray, protects the rest"

# ── case 4: a clean repo passes --check ────────────────────────────────────
before=$FAIL
out="$(bash "$PRUNE" --repo "$d" --check --max-age-days 0 2>&1)"; rc=$?
[ "$rc" -eq 0 ] || bad "--check exited $rc on a clean repo"
grep -q 'clean' <<<"$out" || bad "--check did not report clean"
[ "$FAIL" -eq "$before" ] && ok "--check: passes on a clean repo"

# ── case 5: --keep protects a named branch; unmerged work is never deleted ──
before=$FAIL
git -C "$d" checkout -q --orphan wip
git -C "$d" rm -rqf . >/dev/null 2>&1 || true
printf 'wip\n' > "$d/wip.txt"; git -C "$d" add wip.txt
git -C "$d" commit -qm "an orphan branch someone may still want"
git -C "$d" checkout -q main
out="$(bash "$PRUNE" --repo "$d" 2>&1)"
grep -q 'candidate: wip' <<<"$out" || bad "an unprotected orphan branch was not a candidate"
out="$(bash "$PRUNE" --repo "$d" --keep wip 2>&1)"
grep -q 'candidate: wip' <<<"$out" && bad "--keep did not protect a named branch"
bash "$PRUNE" --repo "$d" --apply --keep wip >/dev/null 2>&1
has_branch "$d" wip || bad "--apply deleted a branch protected by --keep"
[ "$FAIL" -eq "$before" ] && ok "--keep protects a named branch from report and apply"

# ── case 5b: a branch with commits the default branch lacks is left alone ───
before=$FAIL
git -C "$d" checkout -q -b unmerged-work main
printf 'real\n' > "$d/real.txt"; git -C "$d" add real.txt
git -C "$d" commit -qm "unmerged work on top of main"
git -C "$d" checkout -q main
out="$(bash "$PRUNE" --repo "$d" 2>&1)"
grep -q 'unmerged: unmerged-work' <<<"$out" || bad "an ahead branch was not reported as unmerged"
grep -q 'candidate: unmerged-work' <<<"$out" && bad "an ahead branch was treated as a candidate"
out="$(bash "$PRUNE" --repo "$d" --check --max-age-days 0 --keep wip 2>&1)"; rc=$?
[ "$rc" -eq 0 ] || bad "--check failed on an unmerged branch"
[ "$FAIL" -eq "$before" ] && ok "unmerged work is reported, never a candidate, never failing"

# ── case 5c: --include-bot-branches is the only way to risk the badge branch ─
before=$FAIL
b="$SCRATCH/badge"
mkdir -p "$b"; git -C "$b" init -q -b main
git -C "$b" config user.name "RSR fixture"; git -C "$b" config user.email "fixture@example.invalid"
printf 'x\n' > "$b/a"; git -C "$b" add a; git -C "$b" commit -qm one
git -C "$b" checkout -q --orphan governance-badges
git -C "$b" rm -rqf . >/dev/null 2>&1 || true
printf '{}\n' > "$b/k9.json"; git -C "$b" add k9.json; git -C "$b" commit -qm "badges: K9"
git -C "$b" checkout -q main
out="$(bash "$PRUNE" --repo "$b" 2>&1)"
grep -q 'candidate: governance-badges' <<<"$out" && bad "the badge branch was a candidate without the opt-in"
out="$(bash "$PRUNE" --repo "$b" --include-bot-branches 2>&1)"
grep -q 'candidate: governance-badges' <<<"$out" || bad "--include-bot-branches did not expose the badge branch"
[ "$FAIL" -eq "$before" ] && ok "--include-bot-branches is the only way to risk the badge branch"

# ── case 6: a repo with no determinable default branch is refused ──────────
before=$FAIL
e="$SCRATCH/ambiguous"
mkdir -p "$e"
git -C "$e" init -q -b main
git -C "$e" config user.name  "RSR fixture"
git -C "$e" config user.email "fixture@example.invalid"
printf 'x\n' > "$e/a"; git -C "$e" add a; git -C "$e" commit -qm one
git -C "$e" checkout -q -b develop
git -C "$e" checkout -q --detach
git -C "$e" branch -qD main        # no main, no origin/HEAD, detached HEAD
out="$(bash "$PRUNE" --repo "$e" 2>&1)"; rc=$?
[ "$rc" -eq 2 ] || bad "undefined default branch exited $rc, expected 2 (refuse)"
grep -qi 'refusing' <<<"$out" || bad "refusal was not explained"
has_branch "$e" develop || bad "refusal path deleted a branch anyway"
# ...and an unborn repo is not ambiguous: there is nothing to prune.
u="$SCRATCH/unborn"
mkdir -p "$u"; git -C "$u" init -q
out="$(bash "$PRUNE" --repo "$u" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] || bad "unborn repo exited $rc, expected 0 (nothing to prune)"
[ "$FAIL" -eq "$before" ] && ok "refuses when the default branch is ambiguous; unborn is clean"


# ── case 7: --github reads a remote repository, and never deletes ──────────
# CI has no local branches to look at (actions/checkout fetches one ref), so the
# API path is the one the gate actually uses. A stub `gh` keeps this
# deterministic and offline.
before=$FAIL
stub="$SCRATCH/bin"; mkdir -p "$stub"
cat > "$stub/gh" <<'FAKE_GH'
#!/usr/bin/env bash
# Minimal gh: enough of `gh api` for prune-branches.sh --github.
args="$*"
case "$args" in
    *"/branches"*)                     printf 'main\ngovernance-badges\nclaude/kind-clarke-aqpe7a-root-allow\n' ;;
    *repos/*/*" --jq .default_branch"*)  printf 'main\n' ;;
    *"/commits/"*)                     printf '2020-01-01T00:00:00Z\n' ;;
    *"/compare/"*)                     printf 'behind\n' ;;
    *repos/*" --jq .default_branch"*)  printf 'main\n' ;;
    *) exit 1 ;;
esac
FAKE_GH
chmod +x "$stub/gh"
out="$(PATH="$stub:$PATH" bash "$PRUNE" --github hyperpolymath/rsr-template-repo 2>&1)"; rc=$?
[ "$rc" -eq 0 ] || bad "--github report exited $rc"
grep -q 'candidate: claude/kind-clarke-aqpe7a-root-allow' <<<"$out" \
    || bad "--github did not list the remote candidate"
grep -q 'candidate: governance-badges' <<<"$out" \
    && bad "--github treated the badge branch as a candidate"
grep -q 'candidate: main' <<<"$out" && bad "--github treated the default branch as a candidate"
PATH="$stub:$PATH" bash "$PRUNE" --github hyperpolymath/rsr-template-repo --check >/dev/null 2>&1
[ "$?" -eq 1 ] || bad "--github --check did not fail on a stale remote candidate"
PATH="$stub:$PATH" bash "$PRUNE" --github hyperpolymath/rsr-template-repo --apply >/dev/null 2>&1
[ "$?" -eq 2 ] || bad "--github --apply was not refused (API mode must never delete)"
[ "$FAIL" -eq "$before" ] && ok "--github: reads branches, fails on stale, never deletes"

echo
if [ "$FAIL" -gt 0 ]; then
    echo "prune-branches: $FAIL failed, $PASS passed"
    exit 1
fi
echo "prune-branches: $PASS passed"
