# Central Workflows

Reusable GitHub Actions workflows for all Korz services. Each service repo calls these via `workflow_call` — no duplicated pipeline logic.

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
      pass-github-token-build-arg: true  # optional, default: true
      codeartifact-domain: korz          # optional — mint a pip token for the build
      codeartifact-region: us-east-2     # optional, default: us-east-2
    secrets:
      AWS_ROLE_ARN_STAGING: ${{ secrets.AWS_ROLE_ARN_STAGING }}
      GH_PAT: ${{ secrets.GH_PAT }}  # optional
```

`codeartifact-domain` is empty by default and mints nothing, so the existing
callers are untouched. Set it when the Dockerfile installs a package published
to CodeArtifact rather than public PyPI: the token is minted with the role this
job already assumes, masked, and passed as the `CODEARTIFACT_AUTH_TOKEN` build
arg. Consume it in an `ARG` — an `ENV` would bake a credential into the image.

**Outputs:** `image-uri`, `image-tag`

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

### CI (validate → test → coverage → korz-status)

#### `ci-dotnet.yml`

```yaml
jobs:
  ci:
    uses: korz-sh/central-workflows/.github/workflows/ci-dotnet.yml@main
    with:
      service-name: my-service          # required
      dotnet-version: '10.0.x'          # optional, default: 10.0.x
      coverage-json-path: 'coverage/coverage.json'  # optional
    secrets: inherit
```

#### `ci-go.yml`

```yaml
jobs:
  ci:
    uses: korz-sh/central-workflows/.github/workflows/ci-go.yml@main
    with:
      service-name: my-service   # required
      go-version: '1.23.x'       # optional, default: 1.23.x
    secrets: inherit
```

#### `ci-node.yml`

```yaml
jobs:
  ci:
    uses: korz-sh/central-workflows/.github/workflows/ci-node.yml@main
    with:
      service-name: my-service          # required
      node-version: '20.x'              # optional, default: 20.x
      package-manager: npm              # optional: npm | pnpm, default: npm
      pnpm-version: '9.1.4'             # optional
      coverage-glob: 'src/**/*.ts'      # optional
      run-type-check: false             # optional, default: false
    secrets: inherit
```

#### `ci-python.yml`

```yaml
jobs:
  ci:
    uses: korz-sh/central-workflows/.github/workflows/ci-python.yml@main
    with:
      service-name: my-service              # required
      python-version: '3.12'                # optional, default: 3.12
      requirements: requirements-dev.txt    # optional
      test-command: 'python -m pytest tests/ -q'   # optional
      lint-command: ''                      # optional — empty skips the lint job
      extra-checks: ''                      # optional — non-pytest gates
      codeartifact-domain: korz             # optional — for private packages
      codeartifact-repository: tessera      # optional
    secrets: inherit
```

The venv is not a style choice: PEP 668 marks Debian's Python
externally-managed, so a plain `pip install` dies on a self-hosted runner and
succeeds on GitHub's image. Every Python repo here was hand-rolling the same
six steps and had already drifted.

`codeartifact-domain` mints a 12-hour pip token with the assumed AWS role, for
packages published privately (`tessera-db`). Empty by default, so nothing
changes for the repos that install only from public PyPI.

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
```

It compares the commit with `base_ref` (a push's `before`, optional) or else the last successful
run of the caller's workflow on the default branch. No previous deploy, or a `before` that is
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

#### `deploy-lambda.yml` — Deploy ECR image to AWS Lambda

Triggered via `workflow_run`. Caller passes event context as inputs.

```yaml
# In your service repo:
on:
  workflow_run:
    workflows: ['Build']
    branches: [develop, main]
    types: [completed]

jobs:
  deploy:
    uses: korz-sh/central-workflows/.github/workflows/deploy-lambda.yml@main
    with:
      ecr-repo: my-service                                          # required
      build-conclusion: ${{ github.event.workflow_run.conclusion }} # required
      trigger-branch: ${{ github.event.workflow_run.head_branch }}  # required
      staging-branch: develop           # optional, default: develop
      extra-staging-branch: master      # optional — second branch for staging
      aws-region-staging: us-east-2     # optional
      aws-region-prod: us-east-1        # optional
      create-release-tag: false         # optional — git tag on prod deploy
    secrets:
      AWS_ROLE_ARN_STAGING: ${{ secrets.AWS_ROLE_ARN_STAGING }}
      AWS_ROLE_ARN_PROD: ${{ secrets.AWS_ROLE_ARN_PROD }}
```

Lambda function names are read from repository variables `LAMBDA_FUNCTION_STAGING` and `LAMBDA_FUNCTION_PROD`.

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

#### `publish-status.yml` — Publish coverage to korz-status dashboard

Called internally by `ci-dotnet.yml`, `ci-go.yml`, and `ci-node.yml`. Pushes coverage percentage and badge to [korz-status](https://github.com/korz-sh/korz-status).

```yaml
uses: korz-sh/central-workflows/.github/workflows/publish-status.yml@main
with:
  service-name: my-service
  coverage-percentage: ${{ steps.coverage.outputs.percentage }}
  run-id: ${{ github.run_id }}
secrets:
  GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}
```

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
