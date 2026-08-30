#!/usr/bin/env node
// Reports one CI or security run to idon's ops ingest door.
//
// Signature convention is copied from idon's src/app/api/linkedin/ingest/route.ts:
// HMAC-SHA256 over `${timestamp}.${rawBody}`, hex, sent as x-ops-signature plus
// x-ops-timestamp, verified inside a five-minute window with a constant-time compare.
// Keep the two in step: changing the string that gets signed here silently 401s every
// run until the route is changed to match.
//
// DELIBERATE difference from idon's own server-to-server senders (send-dispose.ts and
// friends), which throw when their secret is missing: this one SKIPS and exits 0. It runs
// last in a CI job, and a repo whose telemetry is unconfigured must still be able to run
// its own lint and build. Two of the ten target repos sit under an account where David has
// push but not admin, so he cannot set their secrets at all; failing closed there would
// paint those repos permanently red for a reason that has nothing to do with their code.
//
// Usage: node report.mjs <payload.json>
import crypto from "node:crypto";
import { readFileSync } from "node:fs";

const TIMEOUT_MS = 10_000;

function main() {
  const url = process.env.OPS_INGEST_URL;
  const secret = process.env.OPS_INGEST_HMAC_SECRET;
  if (!url || !secret) {
    console.log("ops-report: OPS_INGEST_URL or OPS_INGEST_HMAC_SECRET unset, skipping report");
    return Promise.resolve();
  }

  const path = process.argv[2];
  if (!path) throw new Error("usage: report.mjs <payload.json>");
  const payload = JSON.parse(readFileSync(path, "utf8"));

  // The envelope comes from the runner, never from the caller workflow: a repo cannot
  // report a run under another repo's name without also holding that repo's secret.
  const body = {
    ...payload,
    repo: process.env.GITHUB_REPOSITORY,
    commit: process.env.GITHUB_SHA,
    ref: process.env.GITHUB_REF,
    branch: process.env.GITHUB_REF_NAME,
    actor: process.env.GITHUB_ACTOR,
    runId: process.env.GITHUB_RUN_ID,
    runAttempt: process.env.GITHUB_RUN_ATTEMPT,
    runUrl: `${process.env.GITHUB_SERVER_URL}/${process.env.GITHUB_REPOSITORY}/actions/runs/${process.env.GITHUB_RUN_ID}`,
    reportedAt: new Date().toISOString(),
  };

  const rawBody = JSON.stringify(body);
  const timestamp = String(Date.now());
  const signature = crypto.createHmac("sha256", secret).update(`${timestamp}.${rawBody}`, "utf8").digest("hex");

  return fetch(url, {
    method: "POST",
    headers: {
      "content-type": "application/json",
      "x-ops-signature": signature,
      "x-ops-timestamp": timestamp,
    },
    body: rawBody,
    signal: AbortSignal.timeout(TIMEOUT_MS),
  }).then(async (res) => {
    const text = await res.text().catch(() => "");
    console.log(`ops-report: ${res.status} ${text.slice(0, 400)}`);
  });
}

// Reporting is telemetry. It never decides whether the run passed, so every failure
// here is logged and swallowed: idon being down must not turn ten repos red.
Promise.resolve()
  .then(main)
  .catch((err) => {
    console.log(`ops-report: failed to report (${err?.message ?? err}), continuing`);
  });
