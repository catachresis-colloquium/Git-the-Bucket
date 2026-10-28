#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Copyright (c) 2026 Jonathan D.A. Jewell (hyperpolymath) <j.d.a.jewell@open.ac.uk>
#
# prune-branches.sh — remove the work branches a repository was never meant to
# carry, and refuse to let a template grow new ones.
#
# ── The problem this solves ─────────────────────────────────────────────────
#
# A repository created from a template with GitHub's "Include all branches"
# box ticked arrives carrying the template's WORK branches. GitHub documents
# that those branches have unrelated histories ("you cannot create pull
# requests or merge between the branches"), so what a new owner sees on the
# fresh repo page is exactly this:
#
#   claude/<session-name>   had recent pushes 4 seconds ago   [Compare & pull request]
#   governance-badges       had recent pushes 3 seconds ago   [Compare & pull request]
#
# Two banners inviting a pull request that cannot be opened, on branches the
# owner never created, in a repository that has no commits of its own yet.
# #203 in the estate was the same fault arriving by a different route: a
# template work branch copied wholesale into knot-knot.
#
# ── The contract ────────────────────────────────────────────────────────────
#
# A minted repo may carry:
#
#   * its default branch (main), and
#   * the branches its deed declares in (provenance … :extra-branches ( … )).
#     `just repo-init` writes that list empty, deliberately.
#
# Everything else is a candidate — except a branch that carries commits the
# default branch does not have, which may be unmerged work; those are reported
# and never deleted.
#
# `governance-badges` is exempt by default: it
# is not a work branch, it is machine-owned output that `dogfood-gate.yml`
# republishes on every push to main (see .github/workflows/README.adoc), and
# deleting it only means the next run recreates it.
#
# ── Usage ───────────────────────────────────────────────────────────────────
#
#   bash scripts/prune-branches.sh [--repo PATH | --github OWNER/REPO]
#                                  [--check | --apply]
#                                  [--remote NAME] [--keep a,b,...]
#                                  [--max-age-days N]
#                                  [--include-bot-branches] [--allow-current]
#
#   (no mode)          report what would go, and why; delete nothing
#   --check            exit 1 if any STALE candidate exists (see below)
#   --apply            delete the candidates (local). With --remote NAME also
#                      delete them on that remote.
#   --repo PATH        repository to inspect (default: this script's repo)
#   --github SLUG      inspect a repository through the GitHub API instead of a
#                      checkout — the CI path, where actions/checkout fetches
#                      one ref and a local `git branch` therefore sees nothing.
#                      Requires gh and a token. Never deletes.
#   --remote NAME      remote to prune as well (only with --apply)
#   --keep a,b         additional branch names to protect
#   --max-age-days N   in --check mode, a candidate whose tip is younger than N
#                      days is reported as a warning rather than a failure
#                      (default 7). This is what keeps a merged pull request's
#                      head branch from failing CI in the minute before it is
#                      deleted, while still failing on the branch that has been
#                      sitting there for a month, waiting to be inherited.
#   --include-bot-branches  also consider governance-badges a candidate
#   --allow-current    permit deleting the branch currently checked out
#                      (refused by default — git cannot delete it anyway)
#
# The removal is `git branch -D`: a candidate is by definition not part of the
# contract, so an unmerged tip is not evidence it should be kept. If a branch
# holds real work, declare it in :extra-branches instead of deleting it.
#
# Exit: 0 clean; 1 stale candidates found in --check; 2 usage or environment
# error.
#
# ── Related ─────────────────────────────────────────────────────────────────
#   scripts/check-template-conformance.sh  T4 — the same rule, for a minted
#                                          repo checking itself
#   docs/governance/BRANCH-HYGIENE.adoc    why the banners appear, and the
#                                          creation checklist that avoids them

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
READ="$SCRIPT_DIR/deed-field.sh"

TARGET="$REPO_DIR"
MODE="report"
REMOTE=""
KEEP=""
GITHUB_SLUG=""
MAX_AGE_DAYS=7
INCLUDE_BOT=0
ALLOW_CURRENT=0

while [ $# -gt 0 ]; do
    case "$1" in
        --repo)                 TARGET="${2:-}"; shift 2 ;;
        --github)               GITHUB_SLUG="${2:-}"; shift 2 ;;
        --check)                MODE="check"; shift ;;
        --apply)                MODE="apply"; shift ;;
        --remote)               REMOTE="${2:-}"; shift 2 ;;
        --keep)                 KEEP="${2:-}"; shift 2 ;;
        --max-age-days)         MAX_AGE_DAYS="${2:-}"; shift 2 ;;
        --include-bot-branches) INCLUDE_BOT=1; shift ;;
        --allow-current)        ALLOW_CURRENT=1; shift ;;
        -h|--help)              sed -n '2,85p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "prune-branches: unknown option: $1" >&2; exit 2 ;;
    esac
done

case "$MAX_AGE_DAYS" in
    ''|*[!0-9]*) echo "prune-branches: --max-age-days needs a whole number" >&2; exit 2 ;;
esac

if [ -n "$GITHUB_SLUG" ] && [ "$MODE" = "apply" ]; then
    echo "prune-branches: --apply is local only; --github is read-only by design." >&2
    echo "               Delete from a checkout, where the branches can be seen first." >&2
    exit 2
fi

CURRENT=""
if [ -z "$GITHUB_SLUG" ]; then
    [ -d "$TARGET" ] || { echo "prune-branches: not a directory: $TARGET" >&2; exit 2; }
    TARGET="$(cd "$TARGET" && pwd)"
    git -C "$TARGET" rev-parse --git-dir >/dev/null 2>&1 \
        || { echo "prune-branches: not a git checkout: $TARGET" >&2; exit 2; }
else
    command -v gh >/dev/null 2>&1 \
        || { echo "prune-branches: --github needs gh on PATH" >&2; exit 2; }
    TARGET="$GITHUB_SLUG"
fi

# ── Enumeration ─────────────────────────────────────────────────────────────
# One row per branch: NAME<TAB>COMMIT-DATE (ISO-8601 UTC). The local path can
# also tell whether a branch shares an ancestor with the default branch, which
# is the cheapest proof that it was copied rather than grown; the API path
# cannot, and says so rather than guessing.
ROWS=""
if [ -n "$GITHUB_SLUG" ]; then
    DEFAULT="$(gh api "repos/$GITHUB_SLUG" --jq .default_branch 2>/dev/null || true)"
    [ -n "$DEFAULT" ] || { echo "prune-branches: cannot read $GITHUB_SLUG (token? slug?)" >&2; exit 2; }
    # The branches endpoint returns only a sha and a url, so the commit date —
    # which is what separates "merged a minute ago" from "forgotten" — is read
    # per candidate below, from the commits endpoint.
    ROWS="$(gh api --paginate "repos/$GITHUB_SLUG/branches" \
              --jq '.[] | .name' 2>/dev/null || true)"
else
    # Default branch: the remote's HEAD if it is known, else main/master, else
    # the branch in hand. Guessing wrong must never delete work, so a repo whose
    # default cannot be established is refused rather than pruned.
    DEFAULT="$(git -C "$TARGET" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null | sed 's|^origin/||')"
    if [ -z "$DEFAULT" ]; then
        for cand in main master; do
            git -C "$TARGET" show-ref --verify --quiet "refs/heads/$cand" && { DEFAULT="$cand"; break; }
        done
    fi
    CURRENT="$(git -C "$TARGET" symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
    [ -n "$DEFAULT" ] || DEFAULT="$CURRENT"

    # An unborn repository has nothing to prune; an ambiguous one is refused.
    if [ -z "$(git -C "$TARGET" for-each-ref --format='%(refname:short)' refs/heads/ 2>/dev/null)" ]; then
        echo "branch hygiene: $TARGET"
        echo "  clean: the repository has no branches yet."
        exit 0
    fi
    if [ -z "$DEFAULT" ]; then
        echo "prune-branches: cannot determine the default branch in $TARGET." >&2
        echo "               Refusing to prune — nothing here says what to keep." >&2
        exit 2
    fi
    ROWS="$(git -C "$TARGET" for-each-ref \
              --format='%(refname:short)%09%(committerdate:iso-strict)' refs/heads/ 2>/dev/null)"
fi

# ── What must survive ───────────────────────────────────────────────────────
# Declared extras: the (provenance … :extra-branches ( … )) list, read with the
# same shell reader every other gate uses. Absent clause = absent list = the
# repo declares nothing beyond its default branch, which is the mint default.
DEED=""
if [ -z "$GITHUB_SLUG" ] && [ -f "$READ" ]; then
    DEED="$(bash "$READ" --find "$TARGET" 2>/dev/null || true)"
fi
DECLARED=""
[ -n "$DEED" ] && DECLARED="$(bash "$READ" --list "$DEED" provenance extra-branches 2>/dev/null || true)"

PROTECTED="$DEFAULT $CURRENT"
[ "$INCLUDE_BOT" -eq 1 ] || PROTECTED="$PROTECTED governance-badges"
[ -n "$DECLARED" ] && PROTECTED="$PROTECTED $(printf '%s' "$DECLARED" | tr '\n' ' ')"
[ -n "$KEEP" ] && PROTECTED="$PROTECTED $(printf '%s' "$KEEP" | tr ',' ' ')"

is_protected() {
    local name="$1" p
    for p in $PROTECTED; do
        [ "$name" = "$p" ] && return 0
    done
    return 1
}

# ── Judge ───────────────────────────────────────────────────────────────────
# ISO-8601 UTC → epoch seconds, GNU first, BSD second. A platform where
# neither works yields "", which reads as age 0: the repository is then only
# ever reported, never failed. Wrong in the safe direction.
iso_epoch() {
    local s="$1" e
    e="$(date -u -d "$s" +%s 2>/dev/null || true)"
    [ -n "$e" ] || e="$(date -j -u -f "%Y-%m-%dT%H:%M:%SZ" "$s" +%s 2>/dev/null || true)"
    printf '%s' "$e"
}
NOW="$(date -u +%s)"
count() { local n=0 x; for x in $1; do n=$((n+1)); done; printf '%s' "$n"; }
CANDIDATES=""
STALE=""
UNMERGED=""

# Does deleting this branch risk destroying work? Asked of git, not guessed:
#
#   ahead      DEFAULT is an ancestor of br   → commits only br has  → keep
#   diverged   common ancestor, own commits   → could be real work   → keep
#   merged     br is an ancestor of DEFAULT   → fully merged         → prune
#   unrelated  no common ancestor             → the #203 copy       → prune
#
# Unrelated histories are pruned on purpose: GitHub states that branches copied
# from a template "cannot create pull requests or merge", so a branch with no
# common ancestor is not work in this repository. It is named in the report so
# a human sees it before --apply.
#
# API mode asks the same question with the compare endpoint ("ahead" and
# "diverged" are the keep cases). An unanswerable question keeps the branch.
has_unmerged_work() {
    local br="$1"
    if [ -n "$GITHUB_SLUG" ]; then
        local st
        st="$(gh api "repos/$GITHUB_SLUG/compare/$DEFAULT...$br" --jq .status 2>/dev/null || true)"
        case "$st" in
            behind|identical) return 1 ;;
            *)                return 0 ;;
        esac
    fi
    if git -C "$TARGET" merge-base --is-ancestor "$DEFAULT" "$br" 2>/dev/null; then
        return 0                                    # ahead
    fi
    if git -C "$TARGET" merge-base --is-ancestor "$br" "$DEFAULT" 2>/dev/null; then
        return 1                                    # merged
    fi
    if git -C "$TARGET" merge-base "$br" "$DEFAULT" >/dev/null 2>&1; then
        return 0                                    # diverged
    fi
    return 1                                        # unrelated
}

echo "branch hygiene: $TARGET"
echo "  default=${DEFAULT:-?}  declared extras=${DECLARED:-<none>}  exempt=governance-badges$([ "$INCLUDE_BOT" -eq 1 ] && echo ' (not exempt)')"

while IFS=$'\t' read -r br when; do
    [ -z "$br" ] && continue
    is_protected "$br" && continue

    # Commits the default branch does not carry may be somebody's unmerged
    # work — an open pull request, a long-lived release branch, the branch a
    # platform clone is checked out on. Not a candidate, never deleted, named
    # so a human decides. A merged PR's head branch is an ancestor of the
    # default branch, so a genuinely forgotten merge still reaches the list.
    if has_unmerged_work "$br"; then
        UNMERGED="$UNMERGED $br"
        echo "  unmerged: $br  (has commits $DEFAULT does not — left alone, review by hand)"
        continue
    fi
    CANDIDATES="$CANDIDATES $br"

    age_days=0
    if [ -n "$GITHUB_SLUG" ] && [ -z "$when" ]; then
        when="$(gh api "repos/$GITHUB_SLUG/commits/$br" --jq .commit.committer.date 2>/dev/null || true)"
    fi
    if [ -n "$when" ]; then
        ep="$(iso_epoch "$when")"
        [ -n "$ep" ] && age_days=$(( (NOW - ep) / 86400 ))
    fi
    [ "$age_days" -ge "$MAX_AGE_DAYS" ] && STALE="$STALE $br"

    note=""
    if [ -z "$GITHUB_SLUG" ] && ! git -C "$TARGET" merge-base "$br" "$DEFAULT" >/dev/null 2>&1; then
        # The #203 signature: no common ancestor with the default branch means
        # the branch did not grow here, it was copied in. GitHub says so
        # itself: template branches "have unrelated histories".
        note="  (unrelated history — copied in, not grown here)"
    fi
    echo "  candidate: $br  (${age_days}d old)$note"
done <<< "$ROWS"

if [ -z "${CANDIDATES// /}" ]; then
    if [ -n "${UNMERGED// /}" ]; then
        echo "  clean: nothing to prune. $(count "$UNMERGED") unmerged branch(es) above are"
        echo "  deliberately left alone — delete them by hand if they are abandoned."
    else
        echo "  clean: no branch outside the mint contract."
    fi
    exit 0
fi

N_CAND="$(count "$CANDIDATES")"

if [ "$MODE" = "check" ]; then
    if [ -n "${STALE// /}" ]; then
        echo
        echo "ERROR: ${N_CAND} branch(es) outside the mint contract, $(count "$STALE") of them"
        echo "       at least ${MAX_AGE_DAYS} days old:${STALE}"
        echo "       This is the 'Include all branches' / #203 signature — every one of"
        echo "       them is copied into the next repository created from this one, with"
        echo "       a 'Compare & pull request' banner that cannot lead anywhere."
        echo "       Delete them, or declare them in the deed's (provenance"
        echo "       :extra-branches) if they are meant to be inherited."
        echo "       Run: bash scripts/prune-branches.sh --apply --remote origin"
        exit 1
    fi
    echo
    echo "  ${N_CAND} recent candidate(s), none older than ${MAX_AGE_DAYS} days — a merged"
    echo "  pull request's head branch looks like this. Not failing; the age"
    echo "  threshold is what separates 'just merged' from 'forgotten'."
    exit 0
fi

if [ "$MODE" = "report" ]; then
    echo
    echo "Report only. Nothing deleted. To remove them:"
    echo "  bash scripts/prune-branches.sh --apply                 # local"
    echo "  bash scripts/prune-branches.sh --apply --remote origin # and on GitHub"
    exit 0
fi

# ── Apply ───────────────────────────────────────────────────────────────────
RC=0
for br in $CANDIDATES; do
    if [ "$br" = "$CURRENT" ] && [ "$ALLOW_CURRENT" -eq 0 ]; then
        echo "  SKIP  $br (checked out; git refuses to delete it here)"
        continue
    fi
    if git -C "$TARGET" branch -D "$br" >/dev/null 2>&1; then
        echo "  DELETED (local)  $br"
    else
        echo "  FAILED  (local)  $br" >&2
        RC=1
    fi
    if [ -n "$REMOTE" ]; then
        if git -C "$TARGET" ls-remote --exit-code --heads "$REMOTE" "refs/heads/$br" >/dev/null 2>&1; then
            if git -C "$TARGET" push --quiet --delete "$REMOTE" "$br" >/dev/null 2>&1; then
                echo "  DELETED ($REMOTE)   $br"
            else
                echo "  FAILED  ($REMOTE)   $br" >&2
                RC=1
            fi
        fi
    fi
done

# Deliberately narrow: only branches already judged candidates locally are
# deleted on the remote. A remote-only branch is not touched, because from here
# it cannot be told apart from a colleague's open pull-request branch.
if [ -n "$REMOTE" ]; then
    echo "  (remote-only branches are never deleted — they may be open PRs)"
fi

exit "$RC"
