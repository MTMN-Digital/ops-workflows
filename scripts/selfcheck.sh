#!/usr/bin/env bash
# Proves this repo before it can break every repo that calls it.
#
# A reusable workflow has a blast radius the repo it lives in does not: one bad expression
# here fails CI in every enrolled repository at once, with no job and no log to read,
# reported only as "a workflow file issue". That has already happened once, from an empty
# expression delimiter inside a shell COMMENT, which GitHub parses anyway. Hence actionlint,
# and hence linting the files enroll.sh generates rather than only the ones checked in.
#
# Runs locally with no arguments. actionlint is downloaded if it is not on PATH.
set -euo pipefail

cd "$(dirname "$(dirname "$(readlink -f "$0")")")"
ROOT="$PWD"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail=0
note() { printf '\n== %s\n' "$1"; }

note "actionlint on the reusable workflows"
if command -v actionlint >/dev/null 2>&1; then
  LINT=actionlint
else
  V="${ACTIONLINT_VERSION:-1.7.12}"
  curl -fsSL "https://github.com/rhysd/actionlint/releases/download/v${V}/actionlint_${V}_linux_amd64.tar.gz" \
    | tar -xz -C "$TMP" actionlint
  LINT="$TMP/actionlint"
fi
"$LINT" -color=false .github/workflows/*.yml || fail=1

note "node scripts parse"
for f in scripts/*.mjs; do node --check "$f" || fail=1; done
bash -n scripts/*.sh || fail=1

note "enroll.sh output is valid, for every shape it supports"
# Both stacks, a nested workdir, and the two-app case, because the generated callers are
# what actually run and they are not checked in anywhere to be linted.
git init -q "$TMP/r" && git -C "$TMP/r" remote add origin git@github.com:owner/name.git
scripts/enroll.sh --repo "$TMP/r" --client a --stack node --workdir . --extra-dir sub >/dev/null
scripts/enroll.sh --repo "$TMP/r" --client a --stack node --workdir sub --suffix -sub --no-dependabot >/dev/null
scripts/enroll.sh --repo "$TMP/r" --client a --stack static-python --suffix -py --no-dependabot >/dev/null
"$LINT" -color=false "$TMP/r"/.github/workflows/*.yml || fail=1
python3 - "$TMP/r" <<'PY' || fail=1
import sys, pathlib, yaml
r = pathlib.Path(sys.argv[1])
dep = yaml.safe_load((r / ".github/dependabot.yml").read_text())
dirs = [(u["package-ecosystem"], u["directory"]) for u in dep["updates"]]
assert dirs == [("npm", "/"), ("npm", "/sub"), ("github-actions", "/")], dirs
names = sorted(p.name for p in (r / ".github/workflows").iterdir())
assert names == ["ci-py.yml", "ci-sub.yml", "ci.yml", "security-py.yml", "security-sub.yml", "security.yml"], names
# Each package block is cut out of the template by a sed range, so a key added in the wrong
# place silently drops the keys after it. Both the major-ignore and the group must survive.
MAJOR = {"dependency-name": "*", "update-types": ["version-update:semver-major"]}
for u in dep["updates"]:
    if u["package-ecosystem"] != "github-actions":
        assert MAJOR in u.get("ignore", []), u
        assert u["groups"]["minor-and-patch"]["update-types"] == ["minor", "patch"], u
# Callers leave Node to the reusable default, and Dependabot branches run CI once, on
# pull_request. PyYAML reads a bare `on` key as boolean True.
ci = yaml.safe_load((r / ".github/workflows/ci.yml").read_text())
assert ci[True]["push"] == {"branches-ignore": ["dependabot/**"]}, ci[True]
assert "node-version" not in ci["jobs"]["ci"]["with"], ci["jobs"]["ci"]["with"]
print("enroll.sh output OK", dirs)
PY

note "run-steps records every step and does not stop at the first failure"
OPS_KIND=ci OPS_CLIENT=t OPS_STACK=node \
OPS_COMMANDS=$'echo one\n# skipped\nfalse\necho three' \
  node scripts/run-steps.mjs "$TMP" "$TMP/run.json" >/dev/null
python3 - "$TMP/run.json" <<'PY' || fail=1
import json, sys
d = json.load(open(sys.argv[1]))
assert [s["name"] for s in d["steps"]] == ["echo one", "false", "echo three"], d["steps"]
assert [s["status"] for s in d["steps"]] == ["passed", "failed", "passed"]
assert d["status"] == "failed", d["status"]
print("run-steps OK")
PY

note "guard-esc accepts the full set and rejects a short one"
printf 'const esc=s=>String(s).replace(/[&<>"\x27`\\/=]/g,c=>E[c]);\n' > "$TMP/good.js"
printf 'const esc=s=>String(s).replace(/[&<>]/g,c=>E[c]);\n' > "$TMP/short.js"
node scripts/guard-esc.mjs "$TMP/good.js" >/dev/null || { echo "guard-esc rejected a correct helper"; fail=1; }
if node scripts/guard-esc.mjs "$TMP/short.js" >/dev/null 2>&1; then
  echo "guard-esc accepted a helper that escapes only & < >"; fail=1
fi
[ "$fail" = 0 ] && echo "guard-esc OK"

note "report.mjs skips rather than fails when it is not configured"
( unset OPS_INGEST_URL OPS_INGEST_HMAC_SECRET
  echo '{}' > "$TMP/p.json"
  node scripts/report.mjs "$TMP/p.json" | grep -q skipping ) || { echo "report.mjs did not skip"; fail=1; }
[ "$fail" = 0 ] && echo "report.mjs OK"

note "no em dashes, and nothing key-shaped or internal"
python3 - "$ROOT" "$(basename "$0")" <<'PY' || fail=1
import pathlib, re, sys
# Written as escapes so this dictionary does not itself match on every run.
DASHES = {"\u2014": "em dash", "\u2013": "en dash", "\u2012": "figure dash", "\u2015": "horizontal bar"}
# Deliberately GENERIC. An earlier version listed every client slug by name, which in a
# public repository is the leak it was written to prevent: the check would have published
# the customer list. Repository names are checked before pushing, from outside this repo,
# where the list can stay private.
# No generic "long base64-ish run" rule: it matches ordinary URLs and paths, and a check
# that cries wolf on every push is one people stop reading. Key PREFIXES are specific enough.
LEAK = re.compile(r"(\.internal\b|\.local\b|BEGIN [A-Z ]*PRIVATE KEY"
                  r"|\b(?:gh[pousr]|sbp|sk-[a-zA-Z]*)_[A-Za-z0-9]{16,}|\bAKIA[0-9A-Z]{16}\b)")
bad = 0
for p in sorted(pathlib.Path(sys.argv[1]).rglob("*")):
    if not p.is_file() or ".git/" in str(p):
        continue
    raw = p.read_bytes()
    if b"\x00" in raw:  # grep silently skips these; do not let a NUL hide a hit
        continue
    for i, line in enumerate(raw.decode("utf-8", "replace").splitlines(), 1):
        for ch, name in DASHES.items():
            if ch in line:
                bad += 1; print(f"{p}:{i} {name}")
        # The sweeper cannot pass its own pattern definitions, so it is exempt from the
        # leak half only. The dash half above still covers it.
        if p.name == sys.argv[2]:
            continue
        for m in LEAK.finditer(line):
            bad += 1; print(f"{p}:{i} must not be public: {m.group(0)[:24]!r}")
print("clean" if not bad else f"{bad} problem(s)")
sys.exit(1 if bad else 0)
PY

printf '\n%s\n' "$([ "$fail" = 0 ] && echo 'selfcheck: PASS' || echo 'selfcheck: FAIL')"
exit "$fail"
