#!/usr/bin/env bash
# build-docker-ecr.yml (ci-cost-reduction, Ubicloud pilot): a caller may pick
# the build runner with `runner-labels` (JSON, e.g. '"ubicloud-standard-2"');
# empty keeps today's GitHub/KORZ_BUILD_RUNNER_LABELS routing (no CodeBuild
# branch since infraestructure#614). Static: reads the workflow.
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
inp = call["inputs"].get("runner-labels", {})
check("runner-labels is an optional input defaulting to empty", inp.get("required") is False and inp.get("default") == "")
ro = wf["jobs"]["build-and-push"]["runs-on"]
check("runner-labels wins when set", ro.startswith("${{ inputs.runner-labels != '' && fromJSON(inputs.runner-labels) || "))
check("the old routing is still the fallback", ro.endswith("|| fromJSON(vars.KORZ_BUILD_RUNNER_LABELS || '" + '"ubuntu-latest"' + "') }}"))
check("no CodeBuild runner branch is left", "codebuild" not in ro.lower() and ("KORZ_" + "CODEBUILD_") not in ro)
sys.exit(1 if fails else 0)
PY
