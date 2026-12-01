# GitHub Actions -> Vault for the MyApp project, with no secret stored in GitHub.
#
# Every job asks GitHub for a short-lived OIDC token (aud = "vault"). Vault checks GitHub's
# signature and the claims below, and returns a Vault token that lives 5 minutes and can
# read only what that job needs.
#
#   role                 accepted from (claims)                                   can read
#   -------------------  -------------------------------------------------------  ------------------------------------------
#   myapp-read         any job of the 5 repos (PRs too)                         secret/ci/nexus-read
#   myapp-<svc>-dev    <repo>/.github/workflows/dev.yml on refs/heads/dev       secret/ci/nexus, ci/teams, ci/github-app,
#                                                                                 secret/myapp/dev/<svc>, .../<svc>-ci
#   myapp-queue        <repo>/.github/workflows/merge-queue.yml on dev          secret/ci/github-app, ci/teams
#   myapp-nightly      my-api/.github/workflows/nightly.yml on dev         secret/ci/nexus, ci/github-app, ci/teams,
#                                                                                 secret/myapp/dev/api-ci
#
#   secret/ci/nexus-read         NEXUS_USER, NEXUS_PASSWORD   Nexus user "ci-read" (pull only)
#   secret/ci/nexus              NEXUS_USER, NEXUS_PASSWORD   Nexus user "ci-publish" (pull, push images, upload reports)
#   secret/ci/teams              TEAMS_WEBHOOK_URL, TEAMS_REPORT_WEBHOOK_URL (may be empty)
#   secret/ci/github-app         CLIENT_ID, PRIVATE_KEY       the "your-ci-app" GitHub App
#   secret/myapp/dev/<svc>     web/admin/ssr: VITE_* build values · worker: runtime env · api: runtime env (read by the API itself, AppRole below)
#   secret/myapp/dev/<svc>-ci  DEPLOY_SSH_KEY               CI key locked to "deploy.sh <svc>" on the dev server
#
# Why job_workflow_ref: a job only gets the deploy role when it runs dev.yml as it is ON the
# dev branch. A PR that edits dev.yml runs as refs/pull/N/merge and is refused.
#
# Vault must be reachable from the internet over HTTPS for GitHub's runners.

variable "github_org" {
  type    = string
  default = "your-org"
}

variable "myapp_repositories" {
  description = "Service => GitHub repository name (same letter case as on GitHub)"
  type        = map(string)
  default = {
    api     = "my-api"
    web     = "my-web"
    admin   = "my-admin"
    worker = "my-worker"
    ssr  = "my-ssr"
  }
}

locals {
  myapp_full = { for svc, name in var.myapp_repositories : svc => "${var.github_org}/${name}" }

  # Vault "glob" bound claims accept a comma-separated list; each item may use *.
  myapp_all_repos = join(",", values(local.myapp_full))
}

resource "vault_jwt_auth_backend" "github" {
  path               = "github-actions"
  type               = "jwt"
  description        = "GitHub Actions OIDC (CI/CD pipelines)"
  oidc_discovery_url = "https://token.actions.githubusercontent.com"
  bound_issuer       = "https://token.actions.githubusercontent.com"

  tune {
    default_lease_ttl = "5m"
    max_lease_ttl     = "15m"
    token_type        = "default-service"
  }
}

# ---------------------------------------------------------------- myapp-read (PR checks, tests)
resource "vault_policy" "myapp_read" {
  name   = "ci-myapp-read"
  policy = <<-EOT
    path "secret/data/ci/nexus-read" {
      capabilities = ["read"]
    }
  EOT
}

resource "vault_jwt_auth_backend_role" "myapp_read" {
  backend         = vault_jwt_auth_backend.github.path
  role_name       = "myapp-read"
  role_type       = "jwt"
  user_claim      = "repository"
  bound_audiences = ["vault"]

  bound_claims_type = "string"
  bound_claims = {
    repository = local.myapp_all_repos
  }

  token_policies = [vault_policy.myapp_read.name]
  token_ttl      = 300
  token_max_ttl  = 600
}

# ---------------------------------------------------------------- myapp-<svc>-dev (build + deploy)
resource "vault_policy" "myapp_dev" {
  for_each = local.myapp_full

  name   = "ci-myapp-${each.key}-dev"
  policy = <<-EOT
    path "secret/data/ci/nexus"      { capabilities = ["read"] }
    path "secret/data/ci/teams"      { capabilities = ["read"] }
    path "secret/data/ci/github-app" { capabilities = ["read"] }
    path "secret/data/myapp/dev/${each.key}"    { capabilities = ["read"] }
    path "secret/data/myapp/dev/${each.key}-ci" { capabilities = ["read"] }
  EOT
}

resource "vault_jwt_auth_backend_role" "myapp_dev" {
  for_each = local.myapp_full

  backend         = vault_jwt_auth_backend.github.path
  role_name       = "myapp-${each.key}-dev"
  role_type       = "jwt"
  user_claim      = "repository"
  bound_audiences = ["vault"]

  bound_claims_type = "string"
  bound_claims = {
    repository       = each.value
    ref              = "refs/heads/dev"
    job_workflow_ref = "${each.value}/.github/workflows/dev.yml@refs/heads/dev"
  }

  token_policies = [vault_policy.myapp_dev[each.key].name]
  token_ttl      = 300
  token_max_ttl  = 900
}

# ---------------------------------------------------------------- myapp-queue (merge queue)
resource "vault_policy" "myapp_queue" {
  name   = "ci-myapp-queue"
  policy = <<-EOT
    path "secret/data/ci/github-app" { capabilities = ["read"] }
    path "secret/data/ci/teams"      { capabilities = ["read"] }
  EOT
}

resource "vault_jwt_auth_backend_role" "myapp_queue" {
  backend         = vault_jwt_auth_backend.github.path
  role_name       = "myapp-queue"
  role_type       = "jwt"
  user_claim      = "repository"
  bound_audiences = ["vault"]

  # Comma-separated list = any one of them (glob type).
  bound_claims_type = "glob"
  bound_claims = {
    repository       = local.myapp_all_repos
    job_workflow_ref = join(",", [for r in values(local.myapp_full) : "${r}/.github/workflows/merge-queue.yml@refs/heads/dev"])
  }

  token_policies = [vault_policy.myapp_queue.name]
  token_ttl      = 300
  token_max_ttl  = 600
}

# ---------------------------------------------------------------- myapp-nightly (security + load report)
resource "vault_policy" "myapp_nightly" {
  name   = "ci-myapp-nightly"
  policy = <<-EOT
    path "secret/data/ci/nexus"               { capabilities = ["read"] }
    path "secret/data/ci/github-app"          { capabilities = ["read"] }
    path "secret/data/ci/teams"               { capabilities = ["read"] }
    path "secret/data/myapp/dev/api-ci"     { capabilities = ["read"] }
  EOT
}

resource "vault_jwt_auth_backend_role" "myapp_nightly" {
  backend         = vault_jwt_auth_backend.github.path
  role_name       = "myapp-nightly"
  role_type       = "jwt"
  user_claim      = "repository"
  bound_audiences = ["vault"]

  bound_claims_type = "string"
  bound_claims = {
    repository       = local.myapp_full["api"]
    job_workflow_ref = "${local.myapp_full["api"]}/.github/workflows/nightly.yml@refs/heads/dev"
  }

  token_policies = [vault_policy.myapp_nightly.name]
  token_ttl      = 600
  token_max_ttl  = 900
}

# ---------------------------------------------------------------- API runtime on the dev server (AppRole)
# The API container logs in with role_id + secret_id (in /opt/myapp/.env on the server,
# mode 600) and reads secret/myapp/dev/api at start-up (src/loadVault.js).
#   vault read  auth/approle/role/myapp-api-dev/role-id
#   vault write -f auth/approle/role/myapp-api-dev/secret-id
resource "vault_policy" "myapp_api_runtime_dev" {
  name   = "app-myapp-api-dev"
  policy = <<-EOT
    path "secret/data/myapp/dev/api" { capabilities = ["read"] }
  EOT
}

resource "vault_approle_auth_backend_role" "myapp_api_dev" {
  backend        = vault_auth_backend.approle.path
  role_name      = "myapp-api-dev"
  token_policies = [vault_policy.myapp_api_runtime_dev.name]
  token_ttl      = 600
  token_max_ttl  = 1800
  # Optional hardening: only the dev server may log in with it.
  # secret_id_bound_cidrs = ["<dev server IP>/32"]
  # token_bound_cidrs     = ["<dev server IP>/32"]
}
