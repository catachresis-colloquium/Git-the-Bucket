#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# unique_job_names_test.sh — Silence + Firing controls for
# scripts/check-unique-job-names.sh.
#
# The Firing cases are the two shapes this repository actually shipped:
# the same display name in two workflows (dogfood-gate duplicating
# empty-linter/groove-check/eclexiaiser-validate) and two policy workflows both
# naming their job "check". The Silence cases are the ones that would otherwise
# make the gate noise: two workflows with different names, an unnamed job
# falling back to its id, and a job whose name contains a "#" that is data, not
# the start of a comment.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
gate="$repo/scripts/check-unique-job-names.sh"
[ -f "$gate" ] || { echo "missing $gate" >&2; exit 1; }
command -v bun >/dev/null 2>&1 || { echo "bun required" >&2; exit 1; }

pass=0
fail=0
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

ok()  { pass=$((pass + 1)); printf '  PASS: %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  FAIL: %s\n' "$1"; [ -n "${2:-}" ] && printf '        %s\n' "$2"; }

run() { # run <dir>
  out="$(bash "$gate" "$1" 2>&1)"; rc=$?
}
expect_rc()   { if [ "$rc" -eq "$2" ]; then ok "$1"; else bad "$1" "rc=$rc want $2: $out"; fi; }
expect_says() { if printf '%s' "$out" | grep -Eq "$2"; then ok "$1"; else bad "$1" "no /$2/: $out"; fi; }

tree() { local d="$work/$1"; mkdir -p "$d/.github/workflows"; printf '%s' "$d"; }

echo "== Silence"
d="$(tree distinct)"
printf 'name: A\non: pull_request\njobs:\n  a:\n    name: "Lane A"\n    runs-on: ubuntu-24.04\n' > "$d/.github/workflows/a.yml"
printf 'name: B\non: pull_request\njobs:\n  b:\n    runs-on: ubuntu-24.04\n'     > "$d/.github/workflows/b.yml"
run "$d"; expect_rc "distinct names pass" 0
if printf '%s' "$out" | grep -q 'across 2 workflow'; then ok "the gate counts what it read"; else bad "the gate counts what it read" "$out"; fi

d="$(tree fallback)"
printf 'jobs:\n  deed:\n    runs-on: ubuntu-24.04\n  k9:\n    runs-on: ubuntu-24.04\n' > "$d/.github/workflows/one.yml"
printf 'jobs:\n  badge:\n    runs-on: ubuntu-24.04\n' > "$d/.github/workflows/two.yml"
run "$d"; expect_rc "unnamed jobs fall back to their ids" 0

d="$(tree hash)"
printf 'jobs:\n  a:\n    name: "GATE: empty # characters"\n    runs-on: ubuntu-24.04\n' > "$d/.github/workflows/a.yml"
printf 'jobs:\n  a:\n    name: GATE-empty-characters\n    runs-on: ubuntu-24.04\n' > "$d/.github/workflows/b.yml"
run "$d"; expect_rc "a # inside a name is not read as a comment" 0

d="$(tree unrelated)"
printf 'name: C\non: push\n' > "$d/.github/workflows/c.yml"
printf 'jobs:\n  x:\n    runs-on: ubuntu-24.04\n' > "$d/.github/workflows/d.yml"
run "$d"; expect_rc "a workflow with no jobs: block is skipped, not fatal" 0

echo "== Firing"
d="$(tree same-name)"
printf 'jobs:\n  lint:\n    name: "🔴 GATE: Empty-linter"\n    runs-on: ubuntu-24.04\n' > "$d/.github/workflows/empty-linter.yml"
printf 'jobs:\n  empty-lint:\n    name: "🔴 GATE: Empty-linter"\n    runs-on: ubuntu-24.04\n' > "$d/.github/workflows/dogfood.yml"
run "$d"; expect_rc "the same name in two workflows fails" 1
expect_says "it names both producers" 'dogfood.yml  \(job id: empty-lint\)'
expect_says "it names the other producer" 'empty-linter.yml  \(job id: lint\)'
expect_says "it explains why it matters" 'required status context is a bare'

d="$(tree check-check)"
printf 'jobs:\n  check:\n    runs-on: ubuntu-24.04\n' > "$d/.github/workflows/guix-policy.yml"
printf 'jobs:\n  check:\n    runs-on: ubuntu-24.04\n' > "$d/.github/workflows/security-policy.yml"
run "$d"; expect_rc "two jobs both called check fail" 1
expect_says "the default id is a name too" 'guix-policy.yml  \(job id: check\)'

echo "== Setup failures"
out="$(bash "$gate" "$work/nope" 2>&1)"; rc=$?
expect_rc "a missing root is a setup failure" 2
d="$(tree empty)"; rm -rf "$d/.github/workflows"
out="$(bash "$gate" "$d" 2>&1)"; rc=$?
expect_rc "a missing workflows directory is a setup failure" 2
d="$(tree noblock)"; printf 'name: X\non: push\n' > "$d/.github/workflows/x.yml"
out="$(bash "$gate" "$d" 2>&1)"; rc=$?
expect_rc "no parsable job anywhere is a setup failure, not a pass" 2

echo
printf 'unique_job_names_test: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
