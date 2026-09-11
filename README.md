# ops-workflows

Reusable GitHub Actions workflows for MTMN Digital builds: one CI workflow, one security
workflow, and the script that enrols a repository into both.

This repository is public because a private reusable workflow can only be called from
inside its own organisation, and some of the repositories that call these live in
organisations MTMN does not own. It holds YAML and check scripts only. No secrets, no
endpoint URLs, no customer names.

## What a repository gets

Three small files, written by `scripts/enroll.sh`:

| File | Does |
|---|---|
| `.github/workflows/ci.yml` | Calls `_ci.yml` on every push and pull request |
| `.github/workflows/security.yml` | Calls `_security.yml` weekly, on a slot derived from the client slug |
| `.github/dependabot.yml` | Native Dependabot, which runs on GitHub's own infrastructure and costs no Actions minutes |

Each caller is about a dozen lines and names only the repository's stack, its slug and its
working directory. Everything else lives here, so a change ships to every enrolled
repository by retagging rather than by editing ten files.

## Design

**Repositories report in; nothing here polls out.** Uptime, performance, cost and
dependency alerts are all collected once, on a schedule, by the dashboard that consumes
these reports. A scheduled job in each repository would multiply that by the number of
repositories and exhaust a free-tier Actions budget in about a week.

**CI is advisory.** Required status checks are not available on free private repositories,
so a red run cannot block a merge and does not try to. Each step's result is reported, and
a failing step becomes a finding on the dashboard.

**Every step runs, even after one fails.** A repository whose build is broken is exactly
the one whose lint and audit results are most worth having. The job is failed at the end,
from the recorded results, after the report has been sent.

**Telemetry never fails a build.** `report.mjs` skips and exits 0 when its URL or secret is
missing, and swallows transport errors. Setting a repository secret needs admin, which is
not available on every target repository, and a repository that cannot report should still
be able to run its own checks.

**Secrets are passed explicitly, never inherited.** Callers name the two secrets these
workflows use. `secrets: inherit` was tried first and is wrong twice over: it does not carry
across an organisation boundary, so callers outside this organisation reported nothing while
appearing to succeed, and where it does work it hands a public reusable workflow every secret
the calling repository holds.

**The repository under test sees only itself.** The helper scripts are cloned into the
runner's temp directory. A second `actions/checkout` can only land inside the workspace, and
there the scripts were linted, scanned and class-scanned as if they were the repository's own
code.

**Dependabot proposes only what can pass.** Minor and patch bumps arrive grouped in one weekly
PR. Major bumps are ignored because each one is a migration: TypeScript 7 and ESLint 10 each
broke lint or build in every repository they reached, and a PR that can only fail teaches
everyone to ignore red. Take majors by hand. Dependabot branches run CI once, on `pull_request`; a push
run as well duplicated every one of them, and neither can read repository secrets.

**Secret scan results are redacted.** `gitleaks` runs with `--redact`, the report is deleted
from the runner after parsing, and the finding carries the rule, file, line and commit but
never the matched value. Copying a leaked credential into another database and another set
of logs makes the leak worse, not better.

## Inputs

Both workflows take `stack` (`node` or `static-python`), `client`, and optionally `workdir`,
`node-version`, `python-version` and `ops-ref`. `_ci.yml` additionally takes `install` and
`commands`, both newline-separated overrides.

`node-version` defaults to the current LTS (24) and callers leave it unset, so moving to the
next LTS is one retag. It used to be pinned to 20 in every caller, which kept CI on a runtime
that went end-of-life in April 2026 and whose test runner cannot expand a glob: a suite that
passed locally failed in CI on every push. Pin it only for a repository that genuinely needs
an older runtime.

The override exists because the default of lint, typecheck, build, test is wrong for at
least two real repositories: one has none of those four scripts and a set of self-checks
instead, and one is a static site with a Python serverless function and no `package.json`
at all. A workflow that assumed the common shape would need a second workflow for each
exception.

## Scripts

| Script | Does |
|---|---|
| `scripts/enroll.sh` | Writes the three caller files into a repository. Idempotent. Never commits, never pushes. |
| `scripts/run-steps.mjs` | Runs the check commands, records per-step status and timing, writes the run payload. |
| `scripts/collect-security.mjs` | Runs `npm audit`, `pip-audit` and `gitleaks`, flattens them into one findings array. |
| `scripts/report.mjs` | Signs the payload and posts it. HMAC-SHA256 over `<timestamp>.<body>`, hex, in `x-ops-signature` with `x-ops-timestamp`. |
| `scripts/guard-esc.mjs` | Asserts an HTML-escaping helper covers the full attribute-safe set, not just `& < >`. |

## Enrolling a repository

```bash
scripts/enroll.sh --repo /path/to/repo --client <slug> --stack node
scripts/enroll.sh --repo /path/to/repo --client <slug> --stack node --workdir crm
scripts/enroll.sh --repo /path/to/repo --client <slug> --stack node \
  --commands "$(printf 'npm run check\nnpm run web:build')"
```

`--client` is required, so a run can never arrive unattributed. The script refuses a
repository with no remote, because enrolling one writes three files that can never execute
while making the repository look enrolled.

Add `--set-secrets` to also set the two repository secrets from the environment. It is
best-effort and warns rather than fails when the account lacks admin on the repository.

## Versioning

Callers pin `@v1`, and the workflows fetch their own scripts at the same tag. Move the tag
deliberately: it changes every enrolled repository at once.
