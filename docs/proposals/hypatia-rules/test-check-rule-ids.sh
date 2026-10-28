#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# test-check-rule-ids.sh — Silence + Firing tests for check-rule-ids.sh.
#
# Each case builds a throwaway Hypatia-shaped tree (lib/rules/*.ex, an optional
# generator and catalogue) and asserts both the exit status and the rule line
# the gate prints. Silence matters as much as Firing: a gate that fires on a
# clean tree gets switched off within a week, and one that stays quiet while
# printing FAIL — the subshell-counter bug this file was written after — is
# worse than none.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
gate="$here/check-rule-ids.sh"
[ -f "$gate" ] || { echo "missing $gate" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "jq required" >&2; exit 1; }

pass=0
fail=0
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

ok()   { pass=$((pass + 1)); printf '  PASS: %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf '  FAIL: %s\n' "$1"; [ -n "${2:-}" ] && printf '        %s\n' "$2"; }

# new_tree <name> — an empty, well-formed tree with a two-rule registry
new_tree() {
  local d="$work/$1"
  mkdir -p "$d/lib/rules" "$d/docs/rules"
  cat > "$d/lib/rules/alpha.ex" <<'EX'
defmodule Hypatia.Rules.Alpha do
  def findings, do: [%{rule: "alpha_one", rule_id: "AA-001"}]
end
EX
  cat > "$d/lib/rules/beta.ex" <<'EX'
defmodule Hypatia.Rules.Beta do
  def findings, do: [%{rule: "beta_one", id: "AA-002"}]
end
EX
  jq -n '{schema:"test/1",
          grammar:{reserved:{PAT:"patterns"}},
          rules:[{id:"AA-001",spellings:["AA-001"],emitted_by:["lib/rules/alpha.ex"],declared_only:false},
                 {id:"AA-002",spellings:["AA-002"],emitted_by:["lib/rules/beta.ex"],declared_only:false}],
          aliases:{},conflicts:[]}' > "$d/docs/rules/registry.json"
  printf '%s' "$d"
}

run() { # run <dir> [args...] -> sets rc and out
  out="$(bash "$gate" --root "$1" --registry "$1/docs/rules/registry.json" "${@:2}" 2>&1)"
  rc=$?
}

expect_rc() { # expect_rc <label> <want>
  if [ "$rc" -eq "$2" ]; then ok "$1"; else bad "$1" "rc=$rc want $2: $out"; fi
}
expect_says() { # expect_says <label> <pattern>
  if printf '%s' "$out" | grep -Eq "$2"; then ok "$1"; else bad "$1" "no line matching /$2/: $out"; fi
}
expect_silent() { # expect_silent <label> <pattern>
  if printf '%s' "$out" | grep -Eq "$2"; then bad "$1" "unexpected: $out"; else ok "$1"; fi
}

echo "== Silence"
d="$(new_tree clean)"; run "$d"; expect_rc "a clean tree passes" 0
expect_says "the summary counts what it read" 'resolve against'
expect_silent "no FAIL line on a clean tree" '^FAIL'

d="$(new_tree atoms)"
cat > "$d/lib/rules/gamma.ex" <<'EX'
defmodule Hypatia.Rules.Gamma do
  # rule: "crlf_blob_without_gitattributes" is an atom key, not an ID
  def findings, do: [%{rule: "crlf_blob_without_gitattributes"}]
end
EX
run "$d"; expect_rc "atom-keyed rules are not mistaken for IDs" 0

echo "== Firing: identity"
d="$(new_tree dup)"
cat > "$d/lib/rules/beta2.ex" <<'EX'
defmodule Hypatia.Rules.Beta2 do
  def findings, do: [%{rule_id: "AA-001"}]
end
EX
run "$d"; expect_rc "two modules claiming one ID fails" 1
expect_says "the collision names both owners" 'RULE-ID-UNIQUE AA-001 is claimed by .*alpha.ex.*beta2.ex'

d="$(new_tree unnamed)"
cat > "$d/lib/rules/delta.ex" <<'EX'
defmodule Hypatia.Rules.Delta do
  def findings, do: [%{rule_id: "ZZ-001"}]
end
EX
run "$d"; expect_rc "an unregistered, canonically spelled ID fails" 1
expect_says "it says to register it" 'RULE-ID-UNIQUE ZZ-001 .*no registry row'

d="$(new_tree ungrammatical)"
cat > "$d/lib/rules/epsilon.ex" <<'EX'
defmodule Hypatia.Rules.Epsilon do
  def findings, do: [%{rule_id: "EPS9"}]
end
EX
run "$d"; expect_rc "an unregistered, off-grammar ID fails" 1
expect_says "it teaches the grammar" 'RULE-ID-GRAMMAR EPS9'

d="$(new_tree reserved)"
cat > "$d/lib/rules/zeta.ex" <<'EX'
defmodule Hypatia.Rules.Zeta do
  def findings, do: [%{rule_id: "PAT001"}]
end
EX
jq '.rules += [{id:"PAT-001",spellings:["PAT001"],emitted_by:["lib/rules/zeta.ex"],declared_only:false}]' \
  "$d/docs/rules/registry.json" > "$d/docs/rules/registry.json.new" && mv "$d/docs/rules/registry.json.new" "$d/docs/rules/registry.json"
run "$d"; expect_rc "a rule in the reserved pattern namespace fails" 1
expect_says "it names the namespace owner" 'reserved PAT namespace'

echo "== Firing: the ratchet"
d="$(new_tree legacy)"
cat > "$d/lib/rules/eta.ex" <<'EX'
defmodule Hypatia.Rules.Eta do
  def findings, do: [%{id: "AA003"}]
end
EX
jq '.rules += [{id:"AA-003",spellings:["AA033"],emitted_by:["lib/rules/eta.ex"],declared_only:false}]
    | .aliases["AA003"] = "AA-003"' "$d/docs/rules/registry.json" > "$d/r" && mv "$d/r" "$d/docs/rules/registry.json"
run "$d"; expect_rc "a legacy spelling still passes" 0
expect_says "but is reported every run" 'RULE-ID-ALIAS lib/rules/eta.ex emits AA003 \(canonical: AA-003\)'
out="$(bash "$gate" --root "$d" --registry "$d/docs/rules/registry.json" --strict 2>&1)"; rc=$?
expect_rc "--strict refuses the legacy spelling" 1
expect_says "--strict still names the canonical form" 'canonical spelling is AA-003'

d="$(new_tree stale)"
rm "$d/lib/rules/beta.ex"
run "$d"; expect_rc "a registry row the tree no longer backs fails" 1
expect_says "the stale row is named with its module" 'RULE-CATALOGUE-FRESH AA-002 is registered to lib/rules/beta.ex'

d="$(new_tree waivers)"
jq '.conflicts = [{ids:["AA-001"],waiver:true,why:"test"}]' "$d/docs/rules/registry.json" > "$d/r" && mv "$d/r" "$d/docs/rules/registry.json"
run "$d"; expect_rc "a waiver that outlived its cause fails" 1
expect_says "it asks for the waiver to be removed" 'waiver for AA-001 is stale'

echo "== Firing: catalogue freshness"
d="$(new_tree catalogue)"
mkdir -p "$d/scripts"
cat > "$d/scripts/gen-rule-catalogue.sh" <<'GEN'
#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p docs/rules
{ echo "= catalogue"; echo "Generated from lib/rules on $(date -u +%F)"; ls lib/rules; } > docs/rules/catalogue.adoc
GEN
chmod +x "$d/scripts/gen-rule-catalogue.sh"
cp "$d/docs/rules/registry.json" "$work/reg.bak"
(bash "$d/scripts/gen-rule-catalogue.sh" >/dev/null)
run "$d" --catalogue; expect_rc "a catalogue that matches the generator passes" 0
echo "drifted by hand" >> "$d/docs/rules/catalogue.adoc"
run "$d" --catalogue; expect_rc "a hand-edited catalogue fails" 1
expect_says "it says to regenerate" 'catalogue.adoc is not what scripts/gen-rule-catalogue.sh emits'

echo "== Setup failures"
d="$(new_tree setup)"
rm "$d/docs/rules/registry.json"
out="$(bash "$gate" --root "$d" 2>&1)"; rc=$?
expect_rc "a missing registry is a setup failure, not a pass" 2
out="$(bash "$gate" --root "$work/does-not-exist" 2>&1)"; rc=$?
expect_rc "a missing root is a setup failure" 2
d="$(new_tree empty)"
rm -rf "$d/lib"
out="$(bash "$gate" --root "$d" 2>&1)"; rc=$?
expect_rc "a tree with no lib/ is a setup failure" 2

echo
printf 'test-check-rule-ids: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
