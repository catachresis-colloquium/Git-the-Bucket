#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Exercise the artifact producer and missing-badge guard without GitHub writes.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
bun run - "$REPO_DIR" <<'JS'
import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const repo = process.argv[2];
const readYaml = (file) => Bun.YAML.parse(readFileSync(join(repo, ".github/workflows", file), "utf8"));
const workflow = readYaml("dogfood-gate.yml");
const lock = readYaml("actions.lock");
const steps = workflow.jobs["k9-validate"].steps;
const validation = steps.find((s) => s.id === "validate");
const generate = steps.find((s) => s.name === "Generate K9 badge");
const upload = steps.find((s) => s.uses?.startsWith("actions/upload-artifact@"));
assert.ok(validation?.run.includes("validate-k9.sh"));
assert.equal(generate.if, "always()");
assert.equal(generate.env.K9_RESULT, "${{ steps.validate.outcome }}");
assert.equal(upload.if, "always()");
assert.equal(upload.with.name, "k9-grid");
assert.equal(upload.with.path, "${{ runner.temp }}/k9-grid/badge.json");
assert.equal(upload.with["if-no-files-found"], "error");
assert.ok(lock.workflows[".github/workflows/dogfood-gate.yml"].includes(upload.uses));
assert.ok(lock.dependencies[upload.uses]?.commit);
const badges = workflow.jobs.badges;
assert.equal(badges.needs, "k9-validate");
assert.match(badges.if, /github.event_name == 'push'/);
assert.match(badges.if, /github.ref == 'refs\/heads\/main'/);
const download = badges.steps.find((s) => s.uses?.startsWith("actions/download-artifact@"));
assert.notEqual(download["continue-on-error"], true);
assert.equal(download.with.name, upload.with.name);
assert.equal(download.with.path, "${{ runner.temp }}/k9-grid");
const publish = badges.steps.find((s) => s.env?.BADGE);
assert.equal(publish.env.BADGE, "${{ runner.temp }}/k9-grid/badge.json");
// Re-publishing identical bytes would put "$BRANCH had recent pushes" on the
// repository page on every merge to main — a Compare & pull request banner on
// a branch that is never merged. The skip must exist, and must come before the
// write, or it is decoration.
const skipAt = publish.run.indexOf("badge unchanged");
const putAt = publish.run.indexOf("gh api -X PUT");
assert.ok(skipAt > 0, "publish must skip an unchanged badge");
assert.ok(putAt > skipAt, "the unchanged-badge skip must precede the write");
// Opt-in: a minted repository must not have this branch created for it. The
// gate has to come before the very first API write, or a child still gets the
// branch and the banner it can never merge.
assert.equal(publish.env.PUBLISH_BADGES, "${{ vars.PUBLISH_BADGES }}");
const gateAt = publish.run.indexOf("publish=no");
assert.ok(gateAt > 0 && gateAt < putAt, "the opt-in gate must precede any write");
assert.ok(publish.run.includes("contents/archetypes"),
  "template detection must use the archetypes/ marker");
// ...and the README must not depend on the branch a repository may never have.
const readme = readFileSync(join(repo, "README.adoc"), "utf8");
const badgeLine = readme.split("\n").find((l) => l.includes("dogfood-gate.yml/badge.svg"));
assert.ok(badgeLine, "README must carry the branch-free workflow badge");
assert.ok(!/^image:.*governance-badges/m.test(readme),
  "README must not link a governance-badges endpoint as live content");

const scratch = mkdtempSync(join(tmpdir(), "dogfood-badge-"));
try {
  for (const result of ["success", "failure", "skipped", "cancelled"]) {
    const run = Bun.spawnSync(["bash", "-c", generate.run], {
      env: { ...process.env, RUNNER_TEMP: scratch, K9_RESULT: result },
    });
    assert.equal(run.exitCode, 0, run.stderr.toString());
    const badge = JSON.parse(readFileSync(join(scratch, "k9-grid/badge.json"), "utf8"));
    assert.equal(badge.schemaVersion, 1);
    assert.equal(badge.label, "K9");
    assert.equal(badge.message, result);
    assert.equal(badge.color, result === "success" ? "brightgreen" : "red");
  }
  const run = Bun.spawnSync(["bash", "-c", publish.run], {
    env: { ...process.env, BADGE: join(scratch, "missing.json") },
  });
  assert.equal(run.exitCode, 1);
  assert.ok(run.stdout.toString().includes("::error::"));

  // ── opt-in gate: Silence and Firing, against a stub `gh` ─────────────────
  // Silence: a minted repo that has not opted in must create NOTHING. Firing:
  // the same repo with PUBLISH_BADGES=true must still publish, and a template
  // (archetypes/ present) must publish without being asked. A gate that can
  // only stay shut is as broken as one that can only stay open.
  const bin = join(scratch, "bin");
  mkdirSync(bin, { recursive: true });
  const calls = join(scratch, "gh-calls");
  writeFileSync(join(bin, "gh"), `#!/usr/bin/env bash
printf '%s\\n' "$*" >> "$GH_CALLS"
case "$*" in
  *contents/archetypes*) exit "\${ARCHETYPES_STATUS:-1}" ;;
  *git/ref/heads/*)      exit 1 ;;
  *git/blobs*)           echo blobsha; exit 0 ;;
  *git/trees*)           echo treesha; exit 0 ;;
  *git/commits*)         echo commitsha; exit 0 ;;
  *git/refs*)            exit 0 ;;
  *"-X PUT"*)            exit 0 ;;
  *)                     exit 0 ;;
esac
`, { mode: 0o755 });

  const goodBadge = join(scratch, "badge.json");
  writeFileSync(goodBadge, JSON.stringify({ schemaVersion: 1, label: "K9", message: "success", color: "brightgreen" }));
  const publishWith = (extra) => {
    writeFileSync(calls, "");
    const r = Bun.spawnSync(["bash", "-c", publish.run], {
      env: {
        ...process.env,
        PATH: `${bin}:${process.env.PATH}`,
        GH_CALLS: calls,
        GH_REPOSITORY: "o/r",
        GITHUB_REPOSITORY: "o/r",
        GITHUB_SHA: "0123456789abcdef",
        RUNNER_TEMP: scratch,
        BADGE: goodBadge,
        BRANCH: "governance-badges",
        DEST: "badges/k9.json",
        ...extra,
      },
    });
    return { r, out: r.stdout.toString() + r.stderr.toString(), calls: readFileSync(calls, "utf8") };
  };

  const silent = publishWith({ PUBLISH_BADGES: "" });
  assert.equal(silent.r.exitCode, 0);
  assert.match(silent.out, /::notice title=No badge branch::/);
  assert.ok(!/-X (PUT|POST)/.test(silent.calls), `un-opted-in repo wrote to the API:\n${silent.calls}`);

  // An explicit `false` beats the template exemption: that is the switch an
  // owner uses to stop the branch coming back instead of deleting it again.
  const switchedOff = publishWith({ PUBLISH_BADGES: "false", ARCHETYPES_STATUS: "0" });
  assert.equal(switchedOff.r.exitCode, 0);
  assert.ok(!/-X (PUT|POST)/.test(switchedOff.calls),
    `PUBLISH_BADGES=false still wrote to the API:\n${switchedOff.calls}`);

  const optedIn = publishWith({ PUBLISH_BADGES: "true" });
  assert.match(optedIn.out, /published badges\/k9.json on governance-badges/);
  assert.ok(/-X POST/.test(optedIn.calls), "opted-in repo did not create the branch");

  const asTemplate = publishWith({ PUBLISH_BADGES: "", ARCHETYPES_STATUS: "0" });
  assert.match(asTemplate.out, /published badges\/k9.json on governance-badges/);
  assert.ok(/-X POST/.test(asTemplate.calls), "the template must publish without opting in");
} finally {
  rmSync(scratch, { recursive: true, force: true });
}
const security = readYaml("security-policy.yml");
const checkout = security.jobs["security-policy"].steps.find((s) => s.uses?.startsWith("actions/checkout@"));
assert.equal(checkout.with["persist-credentials"], false);
console.log("PASS: badge generation, artifact wiring, missing-badge failure, and checkout credential policy");
JS
