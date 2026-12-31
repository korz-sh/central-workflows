# Central Workflows

Reusable GitHub Actions workflows for all Korz services. Each service repo calls these via `workflow_call` — no duplicated pipeline logic.

## Branches, releases and pins

This repo follows the git flow of korz-root change `2026-12-29-git-flow-develop-master`:

- `develop` is the default branch and the base of every PR. PR Check runs on every PR except PRs
  into `main`, and on pushes to `develop`. Merging needs it green.
- `main` is the release channel. A release is a `release/<yyyy-mm-dd>-<name>` branch cut from a
  green `develop`, merged into `main` by a PR that runs no check (its tree already passed). The
  resulting `main` sha is the one callers pin.
- **Callers pin a full 40-hex sha of `main`**, never `@main`, a tag or a short sha. A caller on
  `@main` gets every release at once, with no review on its side, so every change here must keep
  today's inputs, secrets and events working (deprecate, never remove, an input a caller passes).
  `scripts/check-caller-pins.sh <caller>/.github/workflows` lists the references that are not
  pinned; each repo's own switch repins its callers.

### Release jobs are GitHub-hosted, always

The jobs that can assume the tooling release role (`KORZ_RELEASE_ROLE_ARN`) never read a runner
variable. `deploy-prod.yml` `promote` and `deploy`, `db-migrate.yml` with `env: prod`, and
`deploy-agentcore.yml` with `deploy-target: prod` run on `ubuntu-24.04`, a literal label (t_d2b986c8 F1.1,
sec-audit of infraestructure#650). The tooling self-hosted fleet (`korz-cloud-utility`) is run by tooling
principals, and a release job there would hand its OIDC token to whoever controls the fleet or can register a
runner. `guard` and `record` get no `id-token` and stay on the utility fleet; stage keeps it too.

The release roles' trust is the second lock (infraestructure `app/stacks/ci-release`). It accepts only a
token whose `job_workflow_ref` is one of these files at the pinned `main` sha, and whose `sub` (under each
release repo's subject template `["repo", "runner_environment", "context"]`) carries
`runner_environment:github-hosted`. So releasing a new `main` sha that these roles must trust is a hand
apply of ci-release too. `tests/release-runners.test.sh` checks the labels.

## Where jobs run (`KORZ_RUNNER_LABELS`)

Test and lint jobs read their `runs-on` from an org variable:

```yaml
runs-on: ${{ fromJSON(vars.KORZ_RUNNER_LABELS || '"ubuntu-latest"') }}
```

Unset, this is exactly `runs-on: ubuntu-latest`. Nothing changes.

Set it to move every test/lint job across all repos to self-hosted runners in
one place, with no PR:

```bash
gh variable set KORZ_RUNNER_LABELS --org korz-sh --body '["self-hosted","korz-dev"]'
gh variable delete KORZ_RUNNER_LABELS --org korz-sh   # back to hosted
```

### Why this exists

When the GitHub-hosted minutes quota is exhausted, every job dies in under four
seconds without executing, annotated *"The job was not started because recent
account payments have failed"*. Self-hosted runners are not billed and are not
blocked by that.

But you cannot get there just by registering a runner. **`ubuntu-latest` is a
reserved label.** Verified 2026-07-31: with a runner online and idle, labelled
`self-hosted,Linux,X64,korz-dev,ubuntu-latest`, a job pinned to `ubuntu-latest`
*still* failed on billing in 3s. GitHub routes that label to a hosted image
before it looks at what is registered. The same commit, same exhausted quota,
with `runs-on: [self-hosted, korz-dev]` ran on a laptop and passed.

So the block is per-label, not per-account, and switching requires changing
`runs-on`. This variable is what makes that one edit instead of 24.

### Deploys stay hosted, on purpose

`deploy-*`, `build-docker-ecr` and `publish-*` are deliberately **not** switchable.
They assume the AWS/ECR/GHCR/Vercel role and ship to production. Saving CI minutes
is not a good enough reason to let production deploys run on whatever machine is
listening. If the quota is out, deploys wait.

### It is not the same machine as `ubuntu-latest`

A self-hosted runner has whatever toolchains are installed on it, not GitHub's
~40 preinstalls. `make doctor` in korz-dev exists to show that gap (it found
node 24 locally against CI's 20, pnpm 11 against 9.1.4). A pass here means *the
workflow executed*, not *it would pass on GitHub's image*.

Runners are ephemeral by default: `make runner-up REPO=x` serves one job and
deregisters.

---

## Workflows

### Build & Publish

#### `build-docker-ecr.yml` — Build and push to Amazon ECR

For Lambda container images. Enforces `provenance: false` (required for Lambda — OCI index breaks function updates).

```yaml
jobs:
  build:
    uses: korz-sh/central-workflows/.github/workflows/build-docker-ecr.yml@main
    with:
      ecr-repo: my-service           # required — explicit, no derivation
      dockerfile: Dockerfile.lambda  # optional, default: Dockerfile.lambda
      aws-region: us-east-2          # optional, default: us-east-2
      codeartifact-domain: korz          # optional — mint a pip token for the build
      codeartifact-region: us-east-2     # optional, default: us-east-2
    secrets:
      AWS_ROLE_ARN_STAGING: ${{ secrets.AWS_ROLE_ARN_STAGING }}
```

No GitHub token reaches the build: there is no `GH_PAT` secret and no
`GITHUB_TOKEN` build arg. `pass-github-token-build-arg` is deprecated and
defaults to `false`; `true` fails the job. Build args are readable in the image
metadata (`docker history --no-trunc`), and build-push-action also writes them
into the job summary and the uploaded `*.dockerbuild` build record, so both of
those are turned off. An image that needs a credential at build time takes it
as a BuildKit secret (`RUN --mount=type=secret`), never as a build arg.

`codeartifact-domain` is empty by default and mints nothing, so the existing
callers are untouched. Set it when the Dockerfile installs a package published
to CodeArtifact rather than public PyPI: the token is minted with the role this
job already assumes, masked, and passed as the BuildKit secret
`codeartifact_token`. Consume it with
`RUN --mount=type=secret,id=codeartifact_token`.

**Outputs:** `image-uri`, `image-tag`, `image-digest` (the `sha256:...` the push
returned; pass it to deploy-lambda's `image-digest` so the staging deploy pins
this build instead of `:latest`. A `workflow_run` deploy gets it from an artifact
the caller's Build uploads, see identity-api)

---

#### `publish-ghcr.yml` — Build and push to GitHub Container Registry

```yaml
jobs:
  publish:
    uses: korz-sh/central-workflows/.github/workflows/publish-ghcr.yml@main
    with:
      image-name: my-service   # required
      build-args: |            # optional, newline-separated
        NPM_TOKEN=${{ secrets.NPM_TOKEN }}
    secrets:
      NPM_TOKEN: ${{ secrets.NPM_TOKEN }}
```

**Outputs:** `image-tag`

---

### Contract breaking-change gate

#### `contract-breaking.yml`

Fails a producer's PR when its committed `openapi.json` removes or narrows something a consumer
may rely on: a removed operation, a removed or retyped response property, a request field that
became required. It compares the file with the one at the merge base, using
[oasdiff](https://github.com/oasdiff/oasdiff) pinned by version and sha256 in
`scripts/contract-breaking.sh`. The script is the only definition; korz-dev's `make verify` runs
the same file, so local and CI agree.

```yaml
jobs:
  contract-breaking:
    uses: korz-sh/central-workflows/.github/workflows/contract-breaking.yml@<sha>
```

Inputs: `document` (default `openapi.json`), `ignore-file` (default `openapi.breaking-allowed.txt`).

**Deploy mode.** Required checks need a paid plan for private repos, so a PR gate alone can be
bypassed by a merge. The same workflow also runs from a producer's deploy workflow, as a job the
deploy `needs:`:

```yaml
  contract-breaking:
    if: github.event.workflow_run.conclusion == 'success'
    permissions: {contents: read, actions: read}
    uses: korz-sh/central-workflows/.github/workflows/contract-breaking.yml@<sha>
    with:
      deploy: true
      ref: ${{ github.event.workflow_run.head_sha }}
      base-branch: develop      # the branch this workflow deploys from; required in deploy mode
```

It compares the commit with `base_ref` (a push's `before`, optional) or else the last successful
run of the caller's workflow on `base-branch` (it used to be the default branch; with the git flow
staging deploys from `develop` and production from the production branch, so the caller says
which). An empty or malformed `base-branch` in deploy mode fails the job. No previous deploy, or a `before` that is
zeros or no longer an ancestor (force push) with nothing else to use: passes with a notice. A
`deployed` that is no longer an ancestor is compared at the merge base. If the lookup of the last
deploy fails, the job fails. A break that is waived by an `openapi.breaking-allowed.txt` line is
waived here too; because the base is the last *deployed* commit, a break stays blocked on every
later push until it is waived or reverted.

An intended break is waived in the same PR with one line per reported change in the ignore file,
in oasdiff's format `<METHOD> <path> <message>`, naming the consumers already updated. A waiver
the PR adds that excuses nothing fails the job; lines left by earlier PRs are inert. Not covered:
removal of an *optional* response property is not reported by oasdiff, and the gate says nothing
about documents that are not committed.

### PR Checks

#### `dotnet-pr-check.yml`

```yaml
jobs:
  pr-check:
    uses: korz-sh/central-workflows/.github/workflows/dotnet-pr-check.yml@main
    with:
      dotnet-version: '10.0'   # optional, default: 10.0
```

#### `go-pr-check.yml`

```yaml
jobs:
  pr-check:
    uses: korz-sh/central-workflows/.github/workflows/go-pr-check.yml@main
    with:
      go-version: '1.22'   # optional, default: 1.22
```

**Jobs:** `test` (with Codecov), `build` (CGO_ENABLED=0 GOOS=linux GOARCH=amd64), `lint` (golangci-lint)

#### `node-pr-check.yml`

```yaml
jobs:
  pr-check:
    uses: korz-sh/central-workflows/.github/workflows/node-pr-check.yml@main
    with:
      node-version: '20'           # optional, default: 20
      package-manager: pnpm        # optional: npm | pnpm, default: npm
      pnpm-version: '9.1.4'        # optional
      codecov-flag: my-service     # optional
      run-e2e: true                # optional, default: false — enables Playwright job
```

---

### Deploy

#### `deploy-lambda.yml` — Deploy an ECR image to the staging Lambda

Staging only. Production is `deploy-prod.yml`. Triggered via `workflow_run`; the caller passes the
event context as inputs.

```yaml
# In your service repo (after its git flow switch):
on:
  workflow_run:
    workflows: ['Build']
    branches: [develop]
    types: [completed]

jobs:
  deploy:
    needs: [image-digest]       # downloads Build's `image-digest` artifact (identity-api pattern)
    uses: korz-sh/central-workflows/.github/workflows/deploy-lambda.yml@<sha>
    with:
      ecr-repo: my-service                                          # required
      build-conclusion: ${{ github.event.workflow_run.conclusion }} # required
      trigger-branch: ${{ github.event.workflow_run.head_branch }}  # required
      staging-branch: develop                                       # required
      image-digest: ${{ needs.image-digest.outputs.digest }}        # required with develop
      image-registry: ${{ vars.TOOLING_ECR_REGISTRY || '' }}        # optional, two-hop tooling path
      health-path: /health                                          # optional
    secrets:
      AWS_ROLE_ARN_STAGING: ${{ secrets.AWS_ROLE_ARN_STAGING }}
      AWS_ROLE_ARN_DEPLOY_HUB: ${{ secrets.AWS_ROLE_ARN_DEPLOY_HUB }}
```

With `staging-branch: develop` an empty `image-digest` fails before any credential: develop
deploys by digest, never `:latest`. A caller still on its old default branch may leave it empty
and gets `:latest` with a notice, as before. The function name is the repository variable
`LAMBDA_FUNCTION_STAGING`.

Deprecated and kept only so today's callers still parse: `prod-branch` (must be empty; set, the
run fails in job `refuse-prod`), `create-release-tag` and `aws-region-prod` (ignored), secret
`AWS_ROLE_ARN_PROD` (optional, unused). Drop them when you next touch the caller.

#### `staging-receipt.yml` — Record what staging runs

Called by the staging workflow as a job after its deploy. It uploads an artifact `staging-receipt`
(`receipt.json`: repo, staging branch, commit, its git tree, workflow name and file, run id and
attempt, `images` map of `sha256:` digests). The production proof reads it to deploy exactly the
digests staging ran for the same tree. Repo, run and workflow come from the github context, the
tree from git; the commit must belong to the triggering event and be on the staging branch.

```yaml
  staging-receipt:
    needs: [deploy, image-digest]
    permissions: {contents: read}
    uses: korz-sh/central-workflows/.github/workflows/staging-receipt.yml@<sha>
    with:
      commit: ${{ github.event.workflow_run.head_sha }}
      staging-branch: develop
      images: '{"my-service": "${{ needs.image-digest.outputs.digest }}"}'
```

#### `deploy-web-client.yml` — Inline build + SSM tag promotion

For services with a unique deploy strategy: builds and pushes the image inline (no separate build.yml), stores the tag in SSM on staging, then promotes it to prod.

```yaml
on:
  push:
    branches: [develop, main]

jobs:
  deploy:
    uses: korz-sh/central-workflows/.github/workflows/deploy-web-client.yml@main
    with:
      ecr-repository: korz/web-client              # required
      ssm-tag-param: /korz/web-client/latest-dev-tag  # optional
      aws-region: us-east-1                         # optional
    secrets:
      AWS_ROLE_ARN: ${{ secrets.AWS_ROLE_ARN }}
```

---

#### `deploy-vercel.yml` — Deploy Next.js to Vercel

For services deployed to Vercel (not Lambda). Staging pushes produce preview deployments; production is gated by the `environment: production` input.

```yaml
on:
  push:
    branches: [master, develop]

jobs:
  deploy:
    uses: korz-sh/central-workflows/.github/workflows/deploy-vercel.yml@main
    with:
      environment: ${{ github.ref_name == 'master' && 'production' || 'preview' }}
      node-version: '20'        # optional
      package-manager: pnpm     # optional: npm | pnpm, default: pnpm
      pnpm-version: '9.1.4'     # optional
    secrets:
      VERCEL_TOKEN: ${{ secrets.VERCEL_TOKEN }}
      VERCEL_ORG_ID: ${{ secrets.VERCEL_ORG_ID }}
      VERCEL_PROJECT_ID: ${{ secrets.VERCEL_PROJECT_ID }}
```

**Required GitHub secrets:** `VERCEL_TOKEN`, `VERCEL_ORG_ID`, `VERCEL_PROJECT_ID`

**Outputs:** `deployment-url`

**Privacy:** Set `PREVIEW_PASSWORD` in Vercel project env vars to enable the middleware password gate. Remove it (or leave unset) to make the site public.

---

## Architecture

```
┌─ Each Service Repo ─────────────────────────────┐
│  .github/workflows/                             │
│  ├── build.yml      → build-docker-ecr.yml      │
│  ├── publish.yml    → publish-ghcr.yml          │
│  ├── ci.yml         → ci-{dotnet|go|node}.yml   │
│  ├── pr-check.yml   → {dotnet|go|node}-pr-check │
│  └── deploy.yml     → deploy-lambda.yml         │
└─────────────────────┬───────────────────────────┘
                      │ workflow_call
                      ↓
┌─ central-workflows (this repo) ─────────────────┐
│  11 reusable workflows                          │
│  Single source of truth for all pipeline logic  │
└─────────────────────┬───────────────────────────┘
                      │
          ┌───────────┼───────────┐
          ↓           ↓           ↓
        ECR         GHCR     korz-status
```

## What stays local per service

Triggers (`on: push/pull_request` with `paths:` and `branches:`) cannot be passed into `workflow_call` — each service keeps its own trigger block. Everything else lives here.
