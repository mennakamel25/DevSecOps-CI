# DevSecOps CI/CD pipeline: from pull request to server with zero hands

A complete, production-style CI/CD + DevSecOps pipeline on **GitHub Actions** for a multi-service
product, with **HashiCorp Vault** for secrets, **Sonatype Nexus** for packages and images, and
**Docker Compose** for deployment. It runs on **GitHub Free** (private repositories), with no
paid merge queue and no stored CI secrets.

> Open a PR. **Green** → merged, deployed, reported. **Red** → nothing moves, and you know why.

![Architecture](docs/architecture.png)

## Highlights

- **3 pipelines**: PR checks, deploy on every merge, and a nightly security + load test report.
- **A merge queue on GitHub Free** that auto-merges green PRs. It re-tests each PR on top of the
  latest `dev` before merging, which catches *semantic* conflicts.
- **6 security gates on every PR**: gitleaks, Semgrep, Trivy, Hadolint, actionlint, zizmor. They
  block only what the PR *adds*: old findings are warnings, never a blocker.
- **Quarantined tests**: known-failing tests never run on a PR. After a merge they run report-only.
- **Zero secrets in Git**: jobs log in to Vault with **GitHub OIDC** and get 5-minute tokens. Each
  job can read only its own paths, and deploy secrets are readable only from the deploy workflow on `dev`.
- **Supply chain through Nexus**: npm, PyPI and Docker are proxied. PRs use a pull-only user, and
  only merges can push images.
- **Safe deploys**:
  - An SSH key that can run exactly one script (forced command), one key per service.
  - `docker compose up --wait` health checks, with an automatic rollback to the previous image.
- **Nightly report**:
  - TruffleHog/gitleaks on the full history, Trivy on the running images.
  - OWASP ZAP + Nuclei against the live URLs, and nmap/testssl/Lynis/Docker Bench on the server.
  - k6 at 300 virtual users.
  - One HTML + PDF report goes to Nexus, and a card to Microsoft Teams.

## The three pipelines

![CI types](docs/ci-types.png)

| Workflow | Trigger | What it does |
|---|---|---|
| `pr-checks.yml` | every PR into `dev` | `tests.yml` + `security.yml` on the PR's code. The job `pr-checks result` is what the queue reads. |
| `merge-queue.yml` | pr-checks completed, push to dev, every 30 min, manual | FIFO queue. When dev moved, it runs update-branch and re-tests. When green on the latest dev, it squash-merges with a GitHub App token. It comments on failures and conflicts. |
| `dev.yml` | push to `dev` | Guard (alert on direct pushes), tests (+ quarantine) and security on all of dev. Then build → Trivy → push to Nexus → SSH deploy → smoke test → rollback → Teams. |
| `security.yml` | called by the two above | gitleaks (new commits), Semgrep (baseline), Trivy fs (new findings only), Hadolint + Trivy image (OS), actionlint + zizmor. |
| `tests.yml` | called by the two above | The stack's tests. See `examples/tests/` for Node + Postgres, Vite/npm, pnpm + browser tests, and Python. |
| `nightly.yml` | every evening, local time | Scans every repo, the running images, the URLs and the server, runs the k6 load test, and stores a PDF report in Nexus with a card in Teams. |

### Merge queue

![Merge queue](docs/merge-queue.png)

| Situation | What the queue does |
|---|---|
| Draft, or label `do-not-merge` | skipped |
| pr-checks running | waits (first in line) |
| pr-checks failed / merge conflict | skipped + one comment |
| green, but dev moved since it was tested | merges dev into the PR branch, pr-checks runs again |
| green on top of the latest dev | squash merge by the GitHub App, one per run |

A GitHub App does the merge because a push made with the default `GITHUB_TOKEN` does not start other
workflows. With the App, the merge starts `dev.yml`.

### Security gate

![Security](docs/security-gate.png)

Every check compares with the base commit, so a PR fails only on what it adds. Accepted risks go
in `.trivyignore` (with a reason and an end date). A Semgrep false positive gets
`# nosemgrep: <rule-id>` on the line.

### Nightly

![Nightly](docs/nightly.png)

### Deploy

![Deploy](docs/deploy.png)

## Repository layout

```
.github/
  workflows/   pr-checks.yml  merge-queue.yml  dev.yml  security.yml  tests.yml  nightly.yml
  actions/     nexus-login/   vault-dotenv/    ssh-deploy/   notify-teams/
  scripts/     trivy-new.sh   lint-changed.sh  run-tests.sh  quarantine.py  nightly-report.mjs
  quarantined-tests.txt
examples/
  tests/        tests-node-postgres.yml  tests-frontend-npm.yml  tests-frontend-pnpm-browser.yml  tests-python.yml
  dockerfiles/  Dockerfile.node-api  Dockerfile.node-ssr  Dockerfile.static-spa (+ nginx.spa.conf)  Dockerfile.python
deploy/         docker-compose.yml  deploy.sh  setup-server.sh  ci-audit.sh  env.example  nginx.conf.example
vault/          vault-ci-setup.sh  vault-import.sh  github_actions.tf
tests/load/k6.js
```

Each service repository gets the same `.github/` folder. Only three things differ per repository:
- `tests.yml` (pick one from `examples/tests/`);
- `SERVICE` in `dev.yml` (`api` | `web` | `admin` | `worker` | `ssr`);
- the `Dockerfile` (pick one from `examples/dockerfiles/`).

`nightly.yml` lives in one repository only.

## Setup

Replace `nexus.example.com`, `vault.example.com`, `your-org`, `my-*` and `myapp` with your own values.

### 1. Vault

KV v2 engine at `secret/`:

| Path | Keys | Used by |
|---|---|---|
| `ci/nexus-read` | `NEXUS_USER`, `NEXUS_PASSWORD` (pull-only user) | tests + security, PRs included |
| `ci/nexus` | `NEXUS_USER`, `NEXUS_PASSWORD` (push user) | build/push, nightly |
| `ci/teams` | `TEAMS_WEBHOOK_URL`, `TEAMS_REPORT_WEBHOOK_URL` (may be empty) | notifications |
| `ci/github-app` | `CLIENT_ID`, `PRIVATE_KEY` | merge queue, private dependency, nightly |
| `myapp/dev/<service>` | the service's env (`VITE_*` for front ends) | build / deploy / runtime |
| `myapp/dev/<service>-ci` | `DEPLOY_SSH_KEY` | deploy |

Then run the setup scripts. Read each one before running it.
- `vault/vault-ci-setup.sh apply` creates the GitHub OIDC login, the roles and the policies. It
  needs an admin token, and `vault/github_actions.tf` is the same thing in Terraform.
- `vault/vault-import.sh` loads `.env` files, generates the deploy keys and shows a status table.
  It never prints values.

### 2. Nexus

- A pull-only role and user (read + browse on `docker-group`, `npm-group`, `pypi-group`).
- A push user (adds add/edit on `docker-hosted` and on a raw `ci-reports` repository).
- A pull user for the servers.

### 3. GitHub

- **GitHub App** (Contents, Pull requests, Workflows: read & write; Actions: read), installed on
  the service repositories.
- **Default branch = `dev`**: `schedule` and `workflow_run` only run from the default branch.
- **Repository variables**:

  | Variable | Notes |
  |---|---|
  | `VAULT_ADDR` | the Vault address |
  | `MERGE_BOT_LOGIN` | `your-ci-app[bot]` |
  | `DEV_HOST`, `DEV_SSH_PORT`, `DEV_KNOWN_HOSTS` | the deploy server |
  | `SMOKE_URL` | per repository |
  | `DEV_*_URL`, `ALLOWED_PORTS` | nightly repository only |
  | `PRIVATE_DEP_REPO` | optional |

### 4. Server

```bash
sudo ./deploy/setup-server.sh --firewall   # Docker, deploy user, folders, compose, CI keys, ufw
sudo -u deploy docker login nexus.example.com -u <server-pull-user>
# then fill /opt/myapp/.env (see deploy/env.example)
```

`deploy.sh` is the only thing a CI key can run:

| Command | What it does |
|---|---|
| `deploy <sha>` | pull, `up --wait`, and roll back to the previous tag if the service is unhealthy |
| `rollback` | start the previous image of this service again |
| `status` | show the tags and `docker compose ps` |
| `audit` | run the server audit for the nightly report |

## Developer workflow

1. Branch from `dev`, push, and open a PR into `dev`.
2. When the checks are green, the queue merges the PR. When they are red, fix the problem and push to the same branch.
3. Within minutes the change is on the dev server, and Teams reports the result.

Lint and format checks run only on the files you changed:
```bash
.github/scripts/lint-changed.sh "$(git merge-base origin/dev HEAD)"
```

## Tech

GitHub Actions · HashiCorp Vault · Sonatype Nexus · Docker / Compose · gitleaks · Semgrep · Trivy ·
Hadolint · actionlint · zizmor · OWASP ZAP · Nuclei · TruffleHog · nmap · testssl.sh · Lynis ·
Docker Bench · k6 · Microsoft Teams
