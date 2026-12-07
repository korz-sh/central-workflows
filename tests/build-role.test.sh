#!/usr/bin/env bash
# build-docker-ecr.yml (aws-multi-account S2.8): a caller that passes
# AWS_ROLE_ARN_BUILD builds with the tooling build role; one that does not keeps
# today's staging role. Static: reads the workflow, no AWS.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
WF="$HERE/../.github/workflows/build-docker-ecr.yml"
python3 - "$WF" <<'PY'
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
call = wf[True]["workflow_call"] if True in wf else wf["on"]["workflow_call"]
fails = 0
def check(name, ok):
    global fails
    print(("ok    " if ok else "FAIL  ") + name); fails += not ok
check("AWS_ROLE_ARN_BUILD is an optional secret", call["secrets"].get("AWS_ROLE_ARN_BUILD", {}).get("required") is False)
step = next(s for j in wf["jobs"].values() for s in j.get("steps", []) if s.get("name") == "Configure AWS credentials")
check("the build role wins, staging is the fallback",
      step["with"]["role-to-assume"] == "${{ secrets.AWS_ROLE_ARN_BUILD || secrets.AWS_ROLE_ARN_STAGING }}")
sys.exit(1 if fails else 0)
PY
