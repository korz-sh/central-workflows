#!/usr/bin/env bash
# t_d2b986c8 F1.1 (sec-audit of infraestructure#650): every job that can assume the tooling release role runs
# on a GitHub-hosted runner, with a label no org or repo variable can change.
#
# The release roles (infraestructure app/stacks/ci-release) trust a GitHub OIDC token, and the tooling
# self-hosted fleet (korz-cloud-utility, KORZ_UTILITY_RUNNER_LABELS) is run by tooling principals: a release
# job there would hand its token to whoever controls the fleet or can register a runner. So:
#   - deploy-prod.yml: promote and deploy (id-token: write) run on ubuntu-24.04; guard and record get no
#     id-token and stay on the utility fleet; migrate goes through db-migrate.yml with env prod.
#   - db-migrate.yml: env prod runs on ubuntu-24.04; stage keeps the utility chain.
#   - deploy-agentcore.yml: deploy-target prod runs on ubuntu-24.04; stage keeps the utility chain.
#   - no job with id-token that can reach the release role reads a runner variable.
# The trust is the second lock: it requires runner_environment github-hosted and these files at the pinned sha.
# Static YAML assertions plus the runs-on expressions evaluated for each input. No AWS, no GitHub.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
W="$HERE/../.github/workflows"
PR_CHECK="$W/pr-check.yml"

python3 - "$W" <<'PY'
import re, sys, yaml

W = sys.argv[1]
HOSTED = "ubuntu-24.04"
UTILITY = "${{ fromJSON(vars.KORZ_UTILITY_RUNNER_LABELS || '\"korz-cloud-utility\"') }}"
fails = 0


def ok(msg, cond):
    global fails
    print(("ok    " if cond else "FAIL  ") + msg)
    fails += 0 if cond else 1


def load(name):
    return yaml.safe_load(open(f"{W}/{name}"))


def runs_on(expr, inputs, labels_var=None):
    """Evaluate the two runs-on shapes used here: a literal, or `<input> == 'prod' && 'L' || fromJSON(vars...)`."""
    if "${{" not in expr:
        return expr
    m = re.fullmatch(r"\$\{\{ inputs\.([\w-]+) == 'prod' && '([\w.-]+)' \|\| fromJSON\(vars\.KORZ_UTILITY_RUNNER_LABELS \|\| '\"korz-cloud-utility\"'\) \}\}", expr)
    if m:
        return m.group(2) if inputs.get(m.group(1)) == "prod" else (labels_var or "korz-cloud-utility")
    if expr == UTILITY:
        return labels_var or "korz-cloud-utility"
    raise ValueError("unmodelled runs-on: " + expr)


dp = load("deploy-prod.yml")
jobs = dp["jobs"]
ok("deploy-prod: promote runs on ubuntu-24.04 (literal)", jobs["promote"]["runs-on"] == HOSTED)
ok("deploy-prod: deploy runs on ubuntu-24.04 (literal)", jobs["deploy"]["runs-on"] == HOSTED)
ok("deploy-prod: guard and record stay on the utility chain", [jobs[j]["runs-on"] for j in ("guard", "record")] == [UTILITY] * 2)
ok("deploy-prod: guard and record never get an id-token",
   all("id-token" not in (jobs[j].get("permissions") or {}) for j in ("guard", "record")))
idt = sorted(j for j, v in jobs.items() if (v.get("permissions") or {}).get("id-token") == "write")
ok("deploy-prod: id-token only on promote, migrate, deploy", idt == ["deploy", "migrate", "promote"])
ok("deploy-prod: every step job with an id-token is on a literal hosted label",
   all(jobs[j]["runs-on"] == HOSTED for j in idt if "steps" in jobs[j]))
ok("deploy-prod: migrate is db-migrate.yml with env prod (the only hub caller)",
   jobs["migrate"]["uses"] == "./.github/workflows/db-migrate.yml" and jobs["migrate"]["with"]["env"] == "prod")
ok("deploy-prod: no job's runs-on reads vars. on the id-token jobs",
   not any("vars." in str(jobs[j].get("runs-on", "")) for j in idt))

dm = load("db-migrate.yml")
(mj,) = dm["jobs"].values()
for env, want in (("prod", HOSTED), ("stage", "korz-cloud-utility")):
    ok(f"db-migrate: env {env} runs on {want}", runs_on(mj["runs-on"], {"env": env}) == want)
ok("db-migrate: env prod ignores KORZ_UTILITY_RUNNER_LABELS", runs_on(mj["runs-on"], {"env": "prod"}, "evil-label") == HOSTED)
ok("db-migrate: stage still honours KORZ_UTILITY_RUNNER_LABELS", runs_on(mj["runs-on"], {"env": "stage"}, "x") == "x")
ok("db-migrate: env is required and the script accepts only stage|prod",
   dm[True]["workflow_call"]["inputs"]["env"]["required"] is True
   and "stage | prod) ;;" in open(f"{W}/../../scripts/db-migrate.sh").read())

ac = load("deploy-agentcore.yml")
aj = ac["jobs"]["deploy"]
for tgt, want in (("prod", HOSTED), ("stage", "korz-cloud-utility")):
    ok(f"deploy-agentcore: deploy-target {tgt} runs on {want}", runs_on(aj["runs-on"], {"deploy-target": tgt}) == want)
ok("deploy-agentcore: prod ignores KORZ_UTILITY_RUNNER_LABELS", runs_on(aj["runs-on"], {"deploy-target": "prod"}, "evil") == HOSTED)
ok("deploy-agentcore: default target stays stage", ac[True]["workflow_call"]["inputs"]["deploy-target"]["default"] == "stage")

# Only these three files name the release role secret (no other central workflow can reach it).
import glob, os
names = sorted(os.path.basename(p) for p in glob.glob(f"{W}/*.yml") if "KORZ_RELEASE_ROLE_ARN" in open(p).read()
               and os.path.basename(p) != "pr-check.yml")
ok("only deploy-prod.yml and deploy-agentcore.yml take KORZ_RELEASE_ROLE_ARN", names == ["deploy-agentcore.yml", "deploy-prod.yml"])
hub = sorted(os.path.basename(p) for p in glob.glob(f"{W}/*.yml") if "AWS_ROLE_ARN_HUB" in open(p).read())
ok("only db-migrate.yml (and its caller deploy-prod.yml) use AWS_ROLE_ARN_HUB", hub == ["db-migrate.yml", "deploy-prod.yml"])

sys.exit(1 if fails else 0)
PY
rc=$?
grep -q 'run: bash tests/release-runners.test.sh' "$PR_CHECK" && echo "ok    pr-check runs this test" || { echo "FAIL  pr-check does not run tests/release-runners.test.sh"; rc=1; }
[ "$rc" -eq 0 ] && echo "all release-runners cases passed" || { echo "release-runners: failures"; exit 1; }
