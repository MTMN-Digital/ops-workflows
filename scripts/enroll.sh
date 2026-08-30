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
#             [--node-version 20] [--security-cron "<5-field cron>"] [--set-secrets]
#
# Idempotent: re-running overwrites the three files and nothing else. It never commits and
# never pushes; that stays a deliberate human step.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATES="$(dirname "$HERE")/templates"

REPO=""; CLIENT=""; STACK=""; WORKDIR="."; COMMANDS=""; INSTALL=""
NODE_VERSION="20"; SECURITY_CRON=""; SET_SECRETS=0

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
  {
    echo "# Enrolled in MTMN ops. The whole implementation lives in"
    echo "# MTMN-Digital/ops-workflows; this file only says which repo this is and how to"
    echo "# check it. Regenerate with tools/ops-workflows/scripts/enroll.sh, do not hand-edit."
    echo "name: ${wf}"
    echo "$trigger"
    echo "jobs:"
    echo "  ${wf}:"
    echo "    uses: MTMN-Digital/ops-workflows/.github/workflows/_${wf}.yml@v1"
    echo "    with:"
    echo "      stack: ${STACK}"
    echo "      client: ${CLIENT}"
    echo "      workdir: ${WORKDIR}"
    echo "      node-version: '${NODE_VERSION}'"
    if [ "$wf" = "ci" ]; then
      [ -n "$INSTALL" ] && echo "      install: ${INSTALL}"
      if [ -n "$COMMANDS" ]; then
        echo "      commands: |"
        printf '%s\n' "$COMMANDS" | sed 's/^/        /'
      fi
    fi
    echo "    secrets: inherit"
  } > "$REPO/.github/workflows/${file}"
  echo "  wrote .github/workflows/${file}"
}

emit_caller "ci.yml" "ci" "on: [push, pull_request]"
emit_caller "security.yml" "security" "$(printf 'on:\n  schedule:\n    - cron: '\''%s'\''\n  workflow_dispatch:' "$SECURITY_CRON")"

# Dependabot's directory is repo-root-relative and must start with a slash. "/." is not the
# repo root to Dependabot, it is a directory literally named ".", so the bare dot has to go.
DEP_DIR="${WORKDIR#./}"
[ "$DEP_DIR" = "." ] && DEP_DIR=""
DEP_DIR="/${DEP_DIR}"
DEP_DIR="${DEP_DIR%/}"
[ -z "$DEP_DIR" ] && DEP_DIR="/"
case "$STACK" in
  node)          ECOSYSTEM="npm" ;;
  static-python) ECOSYSTEM="pip" ;;
esac
sed -e "s|__ECOSYSTEM__|${ECOSYSTEM}|" -e "s|__WORKDIR__|${DEP_DIR}|" \
  "$TEMPLATES/dependabot.yml" > "$REPO/.github/dependabot.yml"
echo "  wrote .github/dependabot.yml (${ECOSYSTEM} in ${DEP_DIR})"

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
