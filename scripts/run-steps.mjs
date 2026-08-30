#!/usr/bin/env node
// Runs a repo's check commands one after another and writes the run payload that
// report.mjs signs and posts.
//
// Every command runs even after an earlier one fails. A repo whose build is broken is
// exactly the repo whose lint and audit results are most worth having, and stopping at the
// first red step would hide them. The overall status is failed if any step failed; the
// caller workflow decides what to do about that AFTER the report has gone out.
//
// Commands arrive newline-separated in OPS_COMMANDS. Blank lines and # comments are skipped.
// Usage: node run-steps.mjs <workdir> <out.json>
import { spawnSync } from "node:child_process";
import { writeFileSync } from "node:fs";

const [workdir = ".", out = "ops-run.json"] = process.argv.slice(2);
const raw = process.env.OPS_COMMANDS ?? "";
const commands = raw
  .split("\n")
  .map((l) => l.trim())
  .filter((l) => l && !l.startsWith("#"));

const startedAt = new Date();
const steps = [];

for (const command of commands) {
  const t0 = Date.now();
  console.log(`::group::${command}`);
  const res = spawnSync(command, {
    cwd: workdir,
    shell: true,
    stdio: "inherit",
    env: process.env,
  });
  console.log("::endgroup::");
  // A command killed by a signal reports null for status. That is a failure, and calling it
  // exit 0 would report a green run for a job the runner actually killed (OOM, timeout).
  const exitCode = res.status === null ? 1 : res.status;
  steps.push({
    name: command,
    status: exitCode === 0 ? "passed" : "failed",
    exitCode,
    signal: res.signal ?? null,
    durationMs: Date.now() - t0,
  });
  console.log(`${exitCode === 0 ? "PASS" : "FAIL"}  ${command}  (exit ${exitCode})`);
}

const failed = steps.filter((s) => s.status === "failed");
const payload = {
  kind: process.env.OPS_KIND ?? "ci",
  client: process.env.OPS_CLIENT ?? null,
  stack: process.env.OPS_STACK ?? null,
  workdir,
  status: failed.length ? "failed" : "passed",
  startedAt: startedAt.toISOString(),
  durationMs: Date.now() - startedAt.getTime(),
  steps,
  findings: [],
};

writeFileSync(out, JSON.stringify(payload, null, 2));
console.log(`ops: ${steps.length - failed.length}/${steps.length} steps passed -> ${out}`);
// Always exits 0. The workflow fails the job from the payload, after reporting.
