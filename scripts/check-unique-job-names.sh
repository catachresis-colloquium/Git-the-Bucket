#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Copyright (c) 2026 Jonathan D.A. Jewell (hyperpolymath) <j.d.a.jewell@open.ac.uk>
#
# One job, one name — across every workflow in .github/workflows/.
#
# A required status context is a bare string: the ruleset says
# "🔴 GATE: Empty-linter (invisible characters)" and GitHub matches it to a
# check run by display name. Nothing in the name says which workflow produced
# it, so two workflows declaring the same name mean the required check passes
# if EITHER of them reports success. That is not a cosmetic duplicate: a rename
# or a path filter in one producer leaves a pull request waiting on a context
# the other producer has quietly stopped emitting, or worse, satisfied by a
# different lane that happens to share the name.
#
# This repository had three such pairs (dogfood-gate duplicating empty-linter,
# groove-check and eclexiaiser-validate, and guix-policy/security-policy both
# calling their job "check") before the de-duplication in the commit that added
# this gate. cicd-squabbler cannot see this class at runtime — it inspects the
# check runs that arrive, and a duplicate name arrives looking like one lane
# reporting twice — so it is enforced here, statically, on the YAML.
#
# Exit contract (proven-tests-and-benches 3-outcome convention):
#   0 = every job name is unique across the workflow set
#   1 = at least one name is claimed by two jobs
#   2 = setup error (missing directory, bun missing, unparseable workflow)
#
# Usage: check-unique-job-names.sh [REPO_ROOT]
set -euo pipefail

REPO_ROOT="${1:-.}"
if [ ! -d "$REPO_ROOT" ]; then
  echo "check-unique-job-names: repo directory '$REPO_ROOT' does not exist" >&2
  exit 2
fi
WORKFLOWS_DIR="$REPO_ROOT/.github/workflows"
if [ ! -d "$WORKFLOWS_DIR" ]; then
  echo "check-unique-job-names: workflows directory '$WORKFLOWS_DIR' does not exist" >&2
  exit 2
fi
command -v bun >/dev/null 2>&1 || {
  echo "check-unique-job-names: bun is required to parse workflow YAML" >&2
  exit 2
}

bun run - "$REPO_ROOT" <<'JS'
import { readdirSync, readFileSync } from "node:fs";
import { join, resolve } from "node:path";

const root = resolve(process.argv[2]);
const dir = join(root, ".github/workflows");
const files = readdirSync(dir)
  .filter((f) => f.endsWith(".yml") || f.endsWith(".yaml"))
  .sort();

// Which job ids a workflow declares. Indentation-based on purpose: the parser
// here must not need a YAML library, because a gate that cannot run without an
// extra dependency is a gate that gets removed from CI the first time the
// dependency breaks.
function jobsOf(file) {
  const lines = readFileSync(join(dir, file), "utf8").split("\n");
  const start = lines.findIndex((l) => /^jobs:\s*(#.*)?$/.test(l));
  if (start < 0) return null;
  const jobs = [];
  let cur = null;
  for (let i = start + 1; i < lines.length; i++) {
    const line = lines[i];
    if (/^\S/.test(line)) break;            // end of the jobs: block
    const id = /^  ([A-Za-z0-9_-]+):\s*(#.*)?$/.exec(line);
    if (id) {
      if (cur) jobs.push(cur);
      cur = { id: id[1], name: id[1] };
      continue;
    }
    const named = /^    name:\s*(.+?)\s*$/.exec(line);
    if (named && cur) {
      cur.name = named[1].replace(/\s+#.*$/, "").replace(/^["']|["']$/g, "");
    }
  }
  if (cur) jobs.push(cur);
  return jobs;
}

const byName = new Map();
let parsed = 0;
for (const file of files) {
  let jobs;
  try {
    jobs = jobsOf(file);
  } catch (err) {
    console.error(`check-unique-job-names: cannot read ${file}: ${err.message}`);
    process.exit(2);
  }
  if (jobs === null) continue;
  parsed++;
  for (const job of jobs) {
    const key = job.name;
    if (!byName.has(key)) byName.set(key, []);
    byName.get(key).push({ file, id: job.id });
  }
}

if (parsed === 0) {
  console.error("check-unique-job-names: no workflow declares a jobs: block");
  process.exit(2);
}

const clashes = [...byName.entries()].filter(([, owners]) => owners.length > 1);
if (clashes.length === 0) {
  const jobs = [...byName.values()].reduce((n, v) => n + v.length, 0);
  console.log(
    `OK: ${jobs} job name(s) across ${parsed} workflow(s), every one unique`,
  );
  process.exit(0);
}

for (const [name, owners] of clashes.sort((a, b) => a[0].localeCompare(b[0]))) {
  console.error(`::error title=Duplicate job name::${name} is declared by ${owners.length} jobs`);
  for (const o of owners) console.error(`  ${o.file}  (job id: ${o.id})`);
}
console.error(
  `\n${clashes.length} name(s) claimed by more than one job. A required status ` +
  `context is a bare string, so each of these names is satisfied by whichever ` +
  `copy reports first. Give the lanes distinct names.`,
);
process.exit(1);
JS
