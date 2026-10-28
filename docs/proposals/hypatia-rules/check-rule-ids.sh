#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# check-rule-ids.sh — one gate for rule identity in a Hypatia checkout.
#
# A rule ID is a published interface: it appears in PR comments, verdict-grid
# rows, fix-recipe names, suppression files and the whole doc set. Nothing
# enforced it, so the tree grew four inventories at once:
#
#   * lib/rules/cicd_rules.ex declares 21 IDs with severity/detection metadata
#     (ERR-AREA-NNN); 17 are emitted by nothing;
#   * 5 modules emit `rule_id:` literals, two of which (DBA002, WF-025) are
#     declared nowhere;
#   * ~147 further IDs are emitted as `rule:`/`id:` literals in one of four
#     shapes — BH001, ERR-GIT-001, WF-025, SC-001;
#   * the only thing that ever read them all, scripts/gen-rule-catalogue.sh,
#     is run by no workflow, so the published catalogue drifts silently.
#
# docs/rules/registry.json is the authority and the tree is answerable to it:
#
#   RULE-ID-ALIAS        a spelling in `aliases` is emitted directly
#                        (warn: it resolves, the count may only shrink)
#   RULE-ID-GRAMMAR      an unregistered ID that is not canonically spelled
#   RULE-ID-UNIQUE       an ID claimed by two modules, or missing from the
#                        registry altogether
#   RULE-CATALOGUE-FRESH a registry row whose module no longer emits it, a
#                        waiver that outlived its cause, or (--catalogue) a
#                        catalogue that is not what the generator emits
#
# Nothing here renames a rule. It reports, and stops the inventories drifting
# further apart, which is what lets the renames land one reviewable step at a
# time.
#
# Usage:
#   check-rule-ids.sh [--root DIR] [--registry FILE] [--catalogue] [--strict] [--json]
#
#   --strict     treat waivers and legacy spellings as failures (flip this in
#                CI once the conflict in the registry is closed)
#   --catalogue  also regenerate docs/rules/catalogue.adoc in a throwaway tree
#                and diff it
#
# Exit: 0 clean, 1 violations, 2 setup failure (missing tool, root or registry).
set -uo pipefail

root="."
registry=""
registry_given=0
do_catalogue=0
strict=0
json=0

while [ $# -gt 0 ]; do
  case "$1" in
    --root)      root="${2:?--root needs a directory}"; shift 2 ;;
    --registry)  registry="${2:?--registry needs a file}"; registry_given=1; shift 2 ;;
    --catalogue) do_catalogue=1; shift ;;
    --strict)    strict=1; shift ;;
    --json)      json=1; shift ;;
    -h|--help)   sed -n '2,/^set -uo/p' "$0" | sed 's/^# \{0,1\}//;$d'; exit 0 ;;
    *)           printf 'check-rule-ids: unknown argument %s\n' "$1" >&2; exit 2 ;;
  esac
done

die() { printf 'check-rule-ids: %s\n' "$1" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || die "jq is required"
[ -d "$root" ] || die "no such root: $root"
root="${root%/}"

if [ "$registry_given" -eq 0 ]; then
  registry="$root/docs/rules/registry.json"
  # The proposal ships a registry next to this script, and a caller running the
  # gate from that directory with no --registry means "use the one beside me".
  # Only in that case: falling back for a caller who named a root would audit
  # one tree against another tree's registry and report the mismatch as drift
  # in the tree.
  if [ ! -f "$registry" ]; then
    here_reg="$(cd "$(dirname "$0")" && pwd)/registry.json"
    case "$(cd "$root" && pwd)/" in
      "$(dirname "$here_reg")"/*) registry="$here_reg" ;;
    esac
  fi
fi
[ -f "$registry" ] || die "no registry at ${registry:-docs/rules/registry.json}"

violations=0
warnings=0
emit_violation() { printf 'FAIL  %s\n' "$1" >&2; violations=$((violations + 1)); }
emit_warning()   { printf 'WARN  %s\n' "$1" >&2; warnings=$((warnings + 1)); }

tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

# ── 1. What the tree actually emits ────────────────────────────────────────
# Two forms, because the tree has two: `rule_id:` (the declared key) and a bare
# `rule:`/`id:` carrying a prefixed token (the historical form). A lowercase
# value such as rule: "crlf_blob_without_gitattributes" is an atom-keyed
# finding and carries no ID — it is not collected.
#
# The extraction is deliberately the same regex class the catalogue generator
# uses, so the gate and the catalogue cannot disagree about what an ID is.
: > "$tmpdir/emitted"
while IFS= read -r f; do
  awk -v mod="${f#"$root"/}" '
    match($0, /(rule_id|rule|id):[ \t]*"?[A-Z][A-Z0-9]*(-[A-Z0-9]+)*[0-9]/) {
      s = substr($0, RSTART, RLENGTH)
      sub(/^[^:]*:[ \t]*"?/, "", s)
      print mod "\t" s
    }
  ' "$f" >> "$tmpdir/emitted"
done < <(find "$root/lib" -name '*.ex' -type f 2>/dev/null | sort)

# One row per (module, ID): a module naming an ID in three clauses is one owner.
sort -u -o "$tmpdir/emitted" "$tmpdir/emitted"
[ -s "$tmpdir/emitted" ] || die "$root/lib yields no rule IDs — wrong root, or the extractor rotted"

# ── 2. Registry lookups ────────────────────────────────────────────────────
jq -r '.rules[] | [.id, (.spellings // [.id] | join("\u001f")), (.emitted_by // [] | join(","))] | @tsv' \
  "$registry" > "$tmpdir/rules.tsv"
jq -r '.aliases // {} | to_entries[] | [.key, .value] | @tsv' "$registry" > "$tmpdir/aliases.tsv"
jq -r '.conflicts // [] | .[] | select(.waiver == true) | .ids[]?' "$registry" | sort -u > "$tmpdir/waived.txt"
jq -r '.grammar.reserved // {} | keys[]' "$registry" > "$tmpdir/reserved.txt" 2>/dev/null || true

resolve() { # resolve <spelling> -> canonical id, or empty
  awk -F'\t' -v s="$1" '{ n=split($2, a, "\037"); for (i=1;i<=n;i++) if (a[i]==s) { print $1; exit } }' "$tmpdir/rules.tsv" \
    || true
}

canonical_of() { # spelling -> canonical, consulting the alias table second
  local c; c="$(resolve "$1")"
  if [ -z "$c" ]; then
    c="$(awk -F'\t' -v s="$1" '$1==s {print $2; exit}' "$tmpdir/aliases.tsv")"
  fi
  printf '%s' "$c"
}

# ── 3. Every emitted ID resolves, is canonically spelled, has one owner ─────
while IFS=$'\t' read -r mod spelling; do
  canon="$(canonical_of "$spelling")"

  if [ -z "$canon" ]; then
    if printf '%s' "$spelling" | grep -Eq '^([A-Z]{2,4}|ERR-[A-Z]{2,4})-[0-9]{3}$'; then
      emit_violation "RULE-ID-UNIQUE $spelling ($mod) has a legal shape but no registry row — add it to docs/rules/registry.json in this change"
    else
      emit_violation "RULE-ID-GRAMMAR $spelling ($mod) is neither registered nor canonically spelled — new IDs are <PREFIX>[-<AREA>]-<NNN>, zero-padded, and registered in the same change"
    fi
    continue
  fi

  if [ "$spelling" != "$canon" ]; then
    if [ "$strict" -eq 1 ]; then
      emit_violation "RULE-ID-ALIAS $mod emits $spelling; the canonical spelling is $canon"
    else
      emit_warning "RULE-ID-ALIAS $mod emits $spelling (canonical: $canon)"
    fi
  fi

  while IFS= read -r p; do
    [ -n "$p" ] || continue
    case "$canon" in
      "$p"*)
        emit_violation "RULE-ID-GRAMMAR $canon ($mod) sits in the reserved $p namespace, which belongs to $(jq -r --arg k "$p" '.grammar.reserved[$k] // "another namespace"' "$registry")"
        ;;
    esac
  done < "$tmpdir/reserved.txt"
done < "$tmpdir/emitted"

# Ownership: two modules emitting one ID makes a citation ambiguous — the
# reader cannot tell which rule fired. A waived conflict is reported, and the
# waiver is only allowed to cover IDs it already covered.
#
# Process substitution, not a pipe: a `| while` loop runs in a subshell and
# its counter increments would be discarded, so the gate would print FAIL and
# still exit 0 — the failure mode this whole check exists to prevent.
: > "$tmpdir/resolved.tsv"
while IFS=$'\t' read -r mod spelling; do
  canon="$(canonical_of "$spelling")"
  [ -n "$canon" ] && printf '%s\t%s\n' "$canon" "$mod"
done < "$tmpdir/emitted" | sort -u > "$tmpdir/resolved.tsv"

while IFS=$'\t' read -r canon owners; do
  [ -n "$canon" ] || continue
  read -r -a list <<< "$owners"
  [ "${#list[@]}" -gt 1 ] || continue
  owners_csv="$(IFS=,; printf '%s' "${list[*]}")"
  if grep -Fxq -- "$canon" "$tmpdir/waived.txt"; then
    if [ "$strict" -eq 1 ]; then
      emit_violation "RULE-ID-UNIQUE $canon is claimed by $owners_csv — a waived conflict, and --strict does not accept waivers"
    else
      emit_warning "RULE-ID-UNIQUE $canon is claimed by $owners_csv — waived in the registry, to be split by the rename recorded there"
    fi
  else
    emit_violation "RULE-ID-UNIQUE $canon is claimed by $owners_csv — one ID, one rule; a new collision is never waived"
  fi
done < <(cut -f1 "$tmpdir/resolved.tsv" | sort -u | while IFS= read -r c; do
           printf '%s\t%s\n' "$c" "$(awk -F'\t' -v k="$c" '$1==k {print $2}' "$tmpdir/resolved.tsv" | sort -u | paste -sd' ' -)"
         done)

# ── 4. Registry rows the tree no longer backs ──────────────────────────────
# A stale row is how a registry stops being evidence: a renamed or deleted rule
# leaves a row that still reads as coverage. The ratchet may tighten.
emitted_modules="$(cut -f1 "$tmpdir/emitted" | sort -u)"
while IFS=$'\t' read -r canon spellings owners; do
  [ -n "$owners" ] || continue
  missing=""
  for m in ${owners//,/ }; do
    printf '%s\n' "$emitted_modules" | grep -Fxq -- "$m" || missing="$missing $m"
  done
  [ -n "$missing" ] || continue
  emit_violation "RULE-CATALOGUE-FRESH $canon is registered to$missing, which emits no rule ID any more — update the row, or restore the emitter"
done < "$tmpdir/rules.tsv"

declared_only="$(jq -r '[.rules[] | select(.declared_only == true)] | length' "$registry")"
if [ "$declared_only" -gt 0 ]; then
  emit_warning "RULE-CATALOGUE-FRESH $declared_only registry row(s) carry severity metadata and are emitted by nothing — the rule table promises coverage the code does not provide"
fi

# A waiver that outlives its cause hides the next one.
while IFS= read -r canon; do
  [ -n "$canon" ] || continue
  count="$(awk -F'\t' -v c="$canon" '$1==c {print $2}' "$tmpdir/resolved.tsv" | sort -u | grep -c . || true)"
  [ "$count" -le 1 ] || continue
  emit_violation "RULE-CATALOGUE-FRESH the waiver for $canon is stale — it is no longer claimed by two modules, so remove it from the registry's conflicts"
done < "$tmpdir/waived.txt"

# ── 5. Catalogue freshness (--catalogue) ───────────────────────────────────
if [ "$do_catalogue" -eq 1 ]; then
  gen="$root/scripts/gen-rule-catalogue.sh"
  cat_file="$root/docs/rules/catalogue.adoc"
  if [ ! -f "$gen" ]; then
    emit_violation "RULE-CATALOGUE-FRESH --catalogue asked for, but scripts/gen-rule-catalogue.sh is missing"
  elif [ ! -f "$cat_file" ]; then
    emit_violation "RULE-CATALOGUE-FRESH --catalogue asked for, but docs/rules/catalogue.adoc is missing"
  else
    # The generator writes to a path relative to its own root, so give it one:
    # the check must never touch the checkout it is auditing.
    mkdir -p "$tmpdir/gen/scripts" "$tmpdir/gen/lib" "$tmpdir/gen/docs/rules"
    cp "$gen" "$tmpdir/gen/scripts/gen-rule-catalogue.sh"
    cp -R "$root/lib/rules" "$tmpdir/gen/lib/rules"
    cp "$cat_file" "$tmpdir/gen/committed.adoc"
    if bash "$tmpdir/gen/scripts/gen-rule-catalogue.sh" >/dev/null 2>&1; then
      # The generator stamps the run date into the header; that line is not
      # content and must not be able to fail the gate at midnight UTC.
      strip() { grep -v '^Generated from' "$1"; }
      if ! diff -u <(strip "$tmpdir/gen/committed.adoc") <(strip "$tmpdir/gen/docs/rules/catalogue.adoc") > "$tmpdir/cat.diff"; then
        emit_violation "RULE-CATALOGUE-FRESH docs/rules/catalogue.adoc is not what scripts/gen-rule-catalogue.sh emits — regenerate and commit it"
        sed -n '1,12p' "$tmpdir/cat.diff" >&2
      fi
    else
      emit_violation "RULE-CATALOGUE-FRESH scripts/gen-rule-catalogue.sh failed to run — the generator is broken, not the catalogue"
    fi
  fi
fi

# ── Report ─────────────────────────────────────────────────────────────────
if [ "$json" -eq 1 ]; then
  jq -n --argjson v "$violations" --argjson w "$warnings" '{violations:$v,warnings:$w}' >&2
elif [ "$violations" -eq 0 ]; then
  printf 'check-rule-ids: %s distinct ID(s) across %s module(s) resolve against %s (%s warning(s))\n' \
    "$(cut -f2 "$tmpdir/emitted" | sort -u | wc -l | tr -d ' ')" \
    "$(wc -l < "$tmpdir/emitted" | tr -d ' ')" \
    "${registry#"$root"/}" "$warnings" >&2
fi

[ "$violations" -eq 0 ]
