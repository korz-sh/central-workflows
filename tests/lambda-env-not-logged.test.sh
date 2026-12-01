#!/usr/bin/env bash
# No workflow prints a Lambda's environment.
#
# `aws lambda update-function-code` (and -configuration, get-function-configuration) answer with the whole
# function configuration, Environment.Variables included. deploy-lambda.yml printed it to the job log on every
# staging deploy, so the database password of identity, rbac and entitlement sat in the GitHub log
# (postgres-in-aws 3.9, spec db-migrate-runner "Clean job log", CWE-532). Each such call must narrow its output
# with --query or discard it.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
python3 - "$HERE"/../.github/workflows/*.yml <<'PY'
import re, sys
bad = []
for f in sys.argv[1:]:
    text = open(f).read()
    # join continuation lines so one command is one line
    for n, cmd in enumerate(re.sub(r"\\\n\s*", " ", text).splitlines(), 1):
        if re.search(r"^\s*#", cmd):
            continue
        if re.search(r"aws lambda (update-function-code|update-function-configuration|get-function-configuration)\b", cmd):
            if "--query" not in cmd and ">/dev/null" not in cmd.replace("> /dev/null", ">/dev/null"):
                bad.append(f"{f.split('/')[-1]}: {cmd.strip()[:120]}")
for b in bad:
    print("prints the function config:", b)
print("ok    no workflow prints a Lambda environment" if not bad else f"FAIL  {len(bad)} call(s)")
sys.exit(1 if bad else 0)
PY
