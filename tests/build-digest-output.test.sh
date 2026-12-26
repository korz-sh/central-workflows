#!/usr/bin/env bash
# build-docker-ecr.yml outputs the digest it pushed (t_c1b8625b, sec-audit M1
# follow-up). A staging deploy that only knows `:latest` ships whatever was
# pushed under that tag last. With `image-digest` a caller can hand deploy-lambda
# the exact manifest of its own build.
#
# The chain is checked link by link: workflow output -> job output -> the step id
# of docker/build-push-action, which pushes (so `digest` is set) with provenance
# off (so the digest is the single-arch manifest Lambda accepts, not an index).
#
# Static: reads the workflow, no Docker, no AWS. Usage: build-digest-output.test.sh [workflows dir]
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
WFDIR="${1:-$HERE/../.github/workflows}"
python3 - "$WFDIR" <<'PY'
import os, sys, yaml

wfdir = sys.argv[1]
fails = 0
def check(name, ok):
    global fails
    print(("ok    " if ok else "FAIL  ") + name)
    fails += not ok

wf = yaml.safe_load(open(os.path.join(wfdir, "build-docker-ecr.yml")))
call = (wf.get(True) or wf.get("on"))["workflow_call"]
out = (call.get("outputs") or {}).get("image-digest") or {}
check("workflow output image-digest exists", bool(out))
check("workflow output reads the build-and-push job output",
      out.get("value") == "${{ jobs.build-and-push.outputs.image-digest }}")
check("the existing outputs are still there", {"image-uri", "image-tag"} <= set(call.get("outputs") or {}))

job = wf["jobs"]["build-and-push"]
check("job output image-digest reads the build step's digest",
      (job.get("outputs") or {}).get("image-digest") == "${{ steps.build.outputs.digest }}")

steps = job.get("steps") or []
build = [s for s in steps if s.get("id") == "build"]
check("exactly one step has id build", len(build) == 1)
if build:
    s = build[0]
    w = s.get("with") or {}
    check("step build is docker/build-push-action", (s.get("uses") or "").startswith("docker/build-push-action@"))
    check("step build pushes", w.get("push") is True)
    check("step build has provenance off (a manifest, not an index)", w.get("provenance") is False)
    check("step build sets no platforms (one arch, one manifest)", "platforms" not in w)

sys.exit(1 if fails else 0)
PY
