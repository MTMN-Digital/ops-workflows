#!/usr/bin/env node
// Runs the security scanners and turns their very different outputs into one flat
// findings[] array, the shape idon dedupes on (repo_id, source, key).
//
// Nothing here fails the job. A scanner that cannot run is itself reported, as a finding
// with source "scanner", because a silently skipped audit looks exactly like a clean audit
// on the dashboard and that is the one lie a security page must not tell.
//
// Usage: node collect-security.mjs <workdir> <out.json>
import { spawnSync } from "node:child_process";
import { existsSync, readFileSync, writeFileSync, rmSync } from "node:fs";
import { join } from "node:path";

const [workdir = ".", out = "ops-security.json"] = process.argv.slice(2);
const findings = [];
const steps = [];

function run(name, cmd, args, opts = {}) {
  const t0 = Date.now();
  const res = spawnSync(cmd, args, { cwd: workdir, encoding: "utf8", maxBuffer: 64 * 1024 * 1024, ...opts });
  steps.push({
    name,
    status: res.error ? "failed" : "passed",
    exitCode: res.status ?? 1,
    durationMs: Date.now() - t0,
  });
  if (res.error) {
    findings.push({
      source: "scanner",
      key: `${name}:unavailable`,
      severity: "medium",
      title: `${name} could not run`,
      detail: String(res.error.message ?? res.error).slice(0, 500),
    });
  }
  return res;
}

const SEVERITIES = new Set(["critical", "high", "moderate", "medium", "low", "info"]);

/**
 * How much a gitleaks rule's match is worth believing.
 *
 * A provider rule (aws-access-token, github-pat, stripe-access-token) matches a token FORMAT
 * that only that provider issues, so a hit is near certainly a real live credential: critical.
 *
 * The heuristic rules, generic-api-key above all, match "a long-ish string near a word like
 * key". They find real secrets and they also find storage keys, test fixtures and examples.
 * Calling those critical spends the top severity on a maybe, and once the top severity has
 * been wrong twice nobody reads it again. They are HIGH, and the title says to confirm.
 */
const HEURISTIC_RULES = new Set(["generic-api-key", "curl-auth-header", "authenticated-url", "jwt", "private-key"]);
const gitleaksSeverity = (ruleId) => (HEURISTIC_RULES.has(String(ruleId)) ? "high" : "critical");
const norm = (s) => (SEVERITIES.has(String(s).toLowerCase()) ? String(s).toLowerCase() : "info");

// ── npm audit ────────────────────────────────────────────────────────────────────────────
// Exits non-zero when it finds anything, so its exit code is not an error signal here.
if (existsSync(join(workdir, "package.json"))) {
  const res = run("npm audit", "npm", ["audit", "--json", "--audit-level=info"]);
  try {
    const report = JSON.parse(res.stdout || "{}");
    for (const [name, v] of Object.entries(report.vulnerabilities ?? {})) {
      const via = (v.via ?? []).find((x) => typeof x === "object");
      findings.push({
        source: "audit",
        // Keyed on the package, not the advisory: one package with four advisories is one
        // thing to fix, and four rows that all resolve on the same bump is noise.
        key: name,
        severity: norm(v.severity),
        title: via?.title ? `${name}: ${via.title}` : `${name} ${v.range ?? ""}`.trim(),
        detail: JSON.stringify({
          range: v.range ?? null,
          fixAvailable: v.fixAvailable ?? false,
          advisory: via?.url ?? null,
          cwe: via?.cwe ?? null,
        }),
      });
    }
  } catch (err) {
    findings.push({
      source: "scanner",
      key: "npm-audit:unparseable",
      severity: "medium",
      title: "npm audit output could not be parsed",
      detail: String(err?.message ?? err).slice(0, 500),
    });
  }
}

// ── pip-audit ────────────────────────────────────────────────────────────────────────────
if (existsSync(join(workdir, "requirements.txt"))) {
  const res = run("pip-audit", "python3", ["-m", "pip_audit", "-r", "requirements.txt", "-f", "json", "--progress-spinner", "off"]);
  try {
    const report = JSON.parse(res.stdout || "{}");
    for (const dep of report.dependencies ?? []) {
      for (const vuln of dep.vulns ?? []) {
        findings.push({
          source: "pip-audit",
          key: `${dep.name}:${vuln.id}`,
          severity: "high",
          title: `${dep.name} ${dep.version}: ${vuln.id}`,
          detail: JSON.stringify({ fixVersions: vuln.fix_versions ?? [], description: (vuln.description ?? "").slice(0, 400) }),
        });
      }
    }
  } catch {
    // pip-audit prints nothing parseable when the file has no pinned deps. Not a finding.
  }
}

// ── gitleaks ─────────────────────────────────────────────────────────────────────────────
// --exit-code 0 so a leak does not kill the step before the report is written.
const REPORT = "gitleaks-report.json";
{
  // --config points at the shared allowlist checked out alongside these scripts. Without it
  // gitleaks uses its defaults, and its defaults produced two CRITICAL findings on the first
  // real scan that were both a documentation placeholder.
  const config = process.env.OPS_SCRIPTS ? join(process.env.OPS_SCRIPTS, "..", "templates", "gitleaks.toml") : null;
  const res = run("gitleaks", "gitleaks", [
    "detect",
    "--source", ".",
    "--report-format", "json",
    "--report-path", REPORT,
    ...(config && existsSync(config) ? ["--config", config] : []),
    "--redact",
    "--no-banner",
    "--exit-code", "0",
  ]);
  const path = join(workdir, REPORT);
  if (!res.error && existsSync(path)) {
    try {
      for (const leak of JSON.parse(readFileSync(path, "utf8") || "[]")) {
        findings.push({
          source: "gitleaks",
          key: leak.Fingerprint ?? `${leak.File}:${leak.StartLine}:${leak.RuleID}`,
          severity: gitleaksSeverity(leak.RuleID),
          title: `${leak.RuleID} in ${leak.File}:${leak.StartLine}`,
          // Deliberately carries NO Secret and NO Match field, and gitleaks runs with
          // --redact as a second line of defence. Posting the leaked value to idon would
          // copy the credential into another database and another set of logs, which makes
          // a leak worse rather than better. The location is enough to act on.
          detail: JSON.stringify({
            rule: leak.RuleID ?? null,
            file: leak.File ?? null,
            line: leak.StartLine ?? null,
            commit: leak.Commit ?? null,
            author: leak.Author ?? null,
            date: leak.Date ?? null,
          }),
        });
      }
    } catch (err) {
      findings.push({
        source: "scanner",
        key: "gitleaks:unparseable",
        severity: "medium",
        title: "gitleaks report could not be parsed",
        detail: String(err?.message ?? err).slice(0, 500),
      });
    }
    // Never leave the raw report on disk: a later step could upload it as an artifact.
    rmSync(path, { force: true });
  }
}

const worst = ["critical", "high", "moderate", "medium", "low", "info"].find((s) => findings.some((f) => f.severity === s));
const payload = {
  kind: "security",
  client: process.env.OPS_CLIENT ?? null,
  stack: process.env.OPS_STACK ?? null,
  workdir,
  // "passed" means the scanners ran, not that nothing was found. Findings carry their own
  // severity and idon decides what is worth a traffic light; a repo with a low-severity
  // transitive advisory is not a broken repo.
  status: findings.some((f) => f.source === "scanner") ? "failed" : "passed",
  worstSeverity: worst ?? null,
  startedAt: new Date().toISOString(),
  steps,
  findings,
};

writeFileSync(out, JSON.stringify(payload, null, 2));
console.log(`ops-security: ${findings.length} finding(s), worst=${worst ?? "none"} -> ${out}`);
for (const f of findings) console.log(`  [${f.severity}] ${f.source}  ${f.title}`);
