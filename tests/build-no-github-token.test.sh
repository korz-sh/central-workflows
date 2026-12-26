#!/usr/bin/env bash
# No GitHub token reaches a Docker build (t_18d3b661, sec-audit t_b9f4c45c M1).
#
# build-docker-ecr.yml used to take an optional GH_PAT secret and, by default,
# pass `secrets.GH_PAT || secrets.GITHUB_TOKEN` as the GITHUB_TOKEN build arg.
# No caller's Dockerfile declared that arg. A build arg is readable with
# `docker history --no-trunc`, and docker/build-push-action v6+ also writes the
# args unmasked into the job summary and the `*.dockerbuild` build record it
# uploads as an artifact.
#
# Static: reads the workflows, no Docker, no AWS. The guard step's shell is run
# for real. Usage: build-no-github-token.test.sh [workflows dir]
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
WFDIR="${1:-$HERE/../.github/workflows}"
python3 - "$WFDIR" <<'PY'
import glob, os, subprocess, sys, yaml

wfdir = sys.argv[1]
fails = 0
def check(name, ok):
    global fails
    print(("ok    " if ok else "FAIL  ") + name)
    fails += not ok

def load(path):
    return yaml.safe_load(open(path))

def on_block(wf):
    return wf.get(True) or wf.get("on") or {}

ecr = load(os.path.join(wfdir, "build-docker-ecr.yml"))
call = on_block(ecr)["workflow_call"]
check("build-docker-ecr declares no GH_PAT secret", "GH_PAT" not in (call.get("secrets") or {}))

flag = (call.get("inputs") or {}).get("pass-github-token-build-arg")
check("pass-github-token-build-arg is still accepted (callers pass false)", flag is not None)
check("pass-github-token-build-arg defaults to false", flag is not None and flag.get("default") is False)

steps = [s for j in ecr["jobs"].values() for s in (j.get("steps") or [])]
names = [s.get("name") or s.get("uses") for s in steps]
build = next((s for s in steps if s.get("name") == "Build and push"), None)
check("the Build and push step exists", build is not None)
if build is not None:
    w = build.get("with") or {}
    check("Build and push passes no build-args", "build-args" not in w)
    check("Build and push references no GitHub token or GH_PAT",
          not any(t in str(v) for v in w.values() for t in ("GITHUB_TOKEN", "GH_PAT", "github.token")))

guard = next((s for s in steps if "pass-github-token-build-arg" in str(s.get("if", ""))), None)
check("a step is gated on pass-github-token-build-arg", guard is not None)
if guard is not None:
    check("that step runs before checkout and before the build",
          steps.index(guard) < names.index("actions/checkout@v7") and
          (build is None or steps.index(guard) < steps.index(build)))
    r = subprocess.run(["bash", "-c", guard.get("run", "")], capture_output=True, text=True)
    check("that step fails the job (exit %d)" % r.returncode, r.returncode != 0)
    check("that step explains itself with ::error::", "::error::" in r.stdout)

# Every workflow in this repo: no GH_PAT anywhere, and every build-push-action
# step keeps args out of the summary and the uploaded build record.
for f in sorted(glob.glob(os.path.join(wfdir, "*.yml"))):
    base = os.path.basename(f)
    check(base + " mentions no secrets.GH_PAT", "secrets.GH_PAT" not in open(f).read())
    wf = load(f) or {}
    for jn, j in (wf.get("jobs") or {}).items():
        for s in j.get("steps") or []:
            if "docker/build-push-action" not in (s.get("uses") or ""):
                continue
            env = s.get("env") or {}
            for var in ("DOCKER_BUILD_SUMMARY", "DOCKER_BUILD_RECORD_UPLOAD"):
                check("%s job %s: %s=false on build-push-action" % (base, jn, var),
                      str(env.get(var, "")).lower() == "false")

sys.exit(1 if fails else 0)
PY
