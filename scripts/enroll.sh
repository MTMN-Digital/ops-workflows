#!/usr/bin/env bash
# Writes the three caller files that enrol one repo into MTMN ops.
#
# Run from a local clone of this repo. There is deliberately no curl-pipe-to-shell form:
# this writes into client repositories, so the thing being executed should be a file
# somebody can read first.
#
# The same script serves both paths the plan describes, which is the point of it existing
# at all rather than two code paths: mtmn-scaffold calls it when a new client build is
# scaffolded with a slug, and it is run by hand when a demo is promoted to a client.
#
#   enroll.sh --repo <path> --client <slug> --stack node|static-python \
#             [--workdir .] [--commands "<newline separated>"] [--install "<cmd>"] \
#             [--node-version <major>] [--security-cron "<5-field cron>"] [--set-secrets] \
#             [--suffix -crm] [--extra-dir crm]... [--no-dependabot]
#
# A repo holding two apps (a marketing site plus an admin app, say) is enrolled by running
# this twice: once for each workdir, the second with --suffix so the callers get distinct
# filenames and --no-dependabot so it does not clobber the first run's config. The first
# run names every directory with --extra-dir, since one dependabot.yml has to cover both.
#
# Idempotent: re-running overwrites the files it writes and nothing else. It never commits
# and never pushes; that stays a deliberate human step.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATES="$(dirname "$HERE")/templates"

REPO=""; CLIENT=""; STACK=""; WORKDIR="."; COMMANDS=""; INSTALL=""
# Empty means the caller does not pin Node and takes the reusable workflow's default, so a
# move to the next LTS ships by retag instead of by editing every caller. Pin only for a repo
# that genuinely needs an older runtime.
NODE_VERSION=""; SECURITY_CRON=""; SET_SECRETS=0
SUFFIX=""; NO_DEPENDABOT=0; EXTRA_DIRS=()

die() { echo "enroll: $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --repo)           REPO="$2"; shift 2 ;;
    --client)         CLIENT="$2"; shift 2 ;;
    --stack)          STACK="$2"; shift 2 ;;
    --workdir)        WORKDIR="$2"; shift 2 ;;
    --commands)       COMMANDS="$2"; shift 2 ;;
    --install)        INSTALL="$2"; shift 2 ;;
    --node-version)   NODE_VERSION="$2"; shift 2 ;;
    --security-cron)  SECURITY_CRON="$2"; shift 2 ;;
    --set-secrets)    SET_SECRETS=1; shift ;;
    --suffix)         SUFFIX="$2"; shift 2 ;;
    --extra-dir)      EXTRA_DIRS+=("$2"); shift 2 ;;
    --no-dependabot)  NO_DEPENDABOT=1; shift ;;
    -h|--help)        sed -n '2,20p' "$0"; exit 0 ;;
    *)                die "unknown argument: $1" ;;
  esac
done

[ -n "$REPO" ]   || die "--repo is required"
[ -n "$CLIENT" ] || die "--client is required (a run must never land unattributed)"
[ -n "$STACK" ]  || die "--stack is required (node | static-python)"
[ -d "$REPO/.git" ] || die "$REPO is not a git repository"
case "$STACK" in node|static-python) ;; *) die "--stack must be node or static-python" ;; esac

# A repo with no remote cannot run Actions at all, so enrolling it writes three files that
# will never execute and quietly reads as enrolled on the dashboard. Refuse instead.
git -C "$REPO" remote get-url origin >/dev/null 2>&1 || die "$REPO has no origin remote; create one before enrolling"

# Spread the weekly scans across the week rather than firing ten at midnight Monday. Derived
# from the client slug so it is stable across re-runs instead of moving on every enrol.
if [ -z "$SECURITY_CRON" ]; then
  H=$(printf '%s' "$CLIENT" | cksum | cut -d' ' -f1)
  SECURITY_CRON="$(( H % 60 )) $(( 2 + H / 60 % 4 )) * * $(( 1 + H / 240 % 5 ))"
fi

mkdir -p "$REPO/.github/workflows"

emit_caller() {
  local file="$1" wf="$2" trigger="$3"
  local label="${wf}${SUFFIX}"
  {
    echo "# Enrolled in MTMN ops. The whole implementation lives in"
    echo "# MTMN-Digital/ops-workflows; this file only says which repo this is and how to"
    echo "# check it. Regenerate with tools/ops-workflows/scripts/enroll.sh, do not hand-edit."
    echo "name: ${label}"
    echo "$trigger"
    echo "jobs:"
    echo "  ${label//-/_}:"
    echo "    uses: MTMN-Digital/ops-workflows/.github/workflows/_${wf}.yml@v1"
    echo "    with:"
    echo "      stack: ${STACK}"
    echo "      client: ${CLIENT}"
    echo "      workdir: ${WORKDIR}"
    if [ -n "$NODE_VERSION" ]; then echo "      node-version: '${NODE_VERSION}'"; fi
    if [ "$wf" = "ci" ]; then
      [ -n "$INSTALL" ] && echo "      install: ${INSTALL}"
      if [ -n "$COMMANDS" ]; then
        echo "      commands: |"
        printf '%s\n' "$COMMANDS" | sed 's/^/        /'
      fi
    fi
    # Explicit, not `secrets: inherit`. Inherit does not cross an organisation boundary,
    # so callers outside this org reported nothing at all and said so only in a log nobody
    # reads; and it would hand a public reusable workflow every secret this repo holds.
    echo "    secrets:"
    echo "      OPS_INGEST_URL: \${{ secrets.OPS_INGEST_URL }}"
    echo "      OPS_INGEST_HMAC_SECRET: \${{ secrets.OPS_INGEST_HMAC_SECRET }}"
  } > "$REPO/.github/workflows/${file}"
  echo "  wrote .github/workflows/${file}"
}

# workflow_dispatch on CI too, not just on the weekly scan: without it a run that fails
# before any job starts cannot be re-run at all, and the only way to retry is an empty
# commit in the client's repo.
# Dependabot branches are left to pull_request. With push as well, every Dependabot PR ran
# twice, and neither run can read repo secrets, so the second one reported nothing.
emit_caller "ci${SUFFIX}.yml" "ci" "$(printf 'on:\n  push:\n    branches-ignore: ["dependabot/**"]\n  pull_request:\n  workflow_dispatch:')"
emit_caller "security${SUFFIX}.yml" "security" "$(printf 'on:\n  schedule:\n    - cron: '\''%s'\''\n  workflow_dispatch:' "$SECURITY_CRON")"

# Dependabot's directory is repo-root-relative and must start with a slash. "/." is not the
# repo root to Dependabot, it is a directory literally named ".", so the bare dot has to go.
to_dep_dir() {
  local d="${1#./}"
  [ "$d" = "." ] && d=""
  d="/${d}"; d="${d%/}"
  [ -z "$d" ] && d="/"
  printf '%s' "$d"
}

if [ "$NO_DEPENDABOT" = "0" ]; then
  case "$STACK" in
    node)          ECOSYSTEM="npm" ;;
    static-python) ECOSYSTEM="pip" ;;
  esac
  # The template carries one update block; a repo with two apps needs one per lockfile, so
  # the block is duplicated per directory rather than the template growing a loop it cannot
  # express. The trailing github-actions block is shared and emitted once. The block ends at
  # the GROUP's update-types line, matched exactly: the ignore rule above it has one too.
  BLOCK=$(sed -n '/^  - package-ecosystem: "__ECOSYSTEM__"/,/^        update-types: \["minor", "patch"\]/p' "$TEMPLATES/dependabot.yml")
  {
    sed -n '1,/^updates:$/p' "$TEMPLATES/dependabot.yml"
    for d in "$WORKDIR" ${EXTRA_DIRS[@]+"${EXTRA_DIRS[@]}"}; do
      printf '%s\n' "$BLOCK" \
        | sed -e "s|__ECOSYSTEM__|${ECOSYSTEM}|" -e "s|__WORKDIR__|$(to_dep_dir "$d")|"
    done
    sed -n '/^  - package-ecosystem: "github-actions"/,$p' "$TEMPLATES/dependabot.yml"
  } > "$REPO/.github/dependabot.yml"
  DIRS_SHOWN="$(to_dep_dir "$WORKDIR")"
  for d in ${EXTRA_DIRS[@]+"${EXTRA_DIRS[@]}"}; do DIRS_SHOWN="$DIRS_SHOWN $(to_dep_dir "$d")"; done
  echo "  wrote .github/dependabot.yml (${ECOSYSTEM} in ${DIRS_SHOWN})"
fi

if [ "$SET_SECRETS" = "1" ]; then
  [ -n "${OPS_INGEST_HMAC_SECRET:-}" ] || die "--set-secrets needs OPS_INGEST_HMAC_SECRET in the environment"
  [ -n "${OPS_INGEST_URL:-}" ]         || die "--set-secrets needs OPS_INGEST_URL in the environment"
  SLUG=$(git -C "$REPO" remote get-url origin | sed 's#.*github.com[:/]##; s#\.git$##')
  # Best-effort: setting a repo secret needs admin, and two of the target repos live under
  # an account where we have push but not admin. Those repos still run their own checks;
  # report.mjs skips the POST when the secret is absent rather than failing the job.
  if gh secret set OPS_INGEST_HMAC_SECRET --repo "$SLUG" --body "$OPS_INGEST_HMAC_SECRET" 2>/dev/null \
     && gh secret set OPS_INGEST_URL --repo "$SLUG" --body "$OPS_INGEST_URL" 2>/dev/null; then
    echo "  set repo secrets on $SLUG"
  else
    echo "  WARNING: could not set secrets on $SLUG (needs admin). CI will run but not report." >&2
  fi
fi

echo "enrolled $REPO as client '$CLIENT' (stack $STACK, workdir $WORKDIR, security cron '$SECURITY_CRON')"
echo "review the three files, then commit them."
