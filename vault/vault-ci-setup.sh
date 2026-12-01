#!/usr/bin/env bash
# Give the MyApp pipelines access to Vault: the GitHub OIDC login, the roles and the
# policies (what terraform/github_actions.tf describes), done with the vault CLI.
# Safe to run again: everything is written, nothing is deleted.
#
#   ./vault-ci-setup.sh plan       print what would be written (nothing is changed)
#   ./vault-ci-setup.sh apply      write it
#   ./vault-ci-setup.sh approle    print the API's role_id and make a new secret_id
#                                  (for /opt/myapp/.env on the dev server)
#
# Before: vault login  (token from the UI: user menu -> Copy token; needs admin rights)
set -euo pipefail

export VAULT_ADDR="${VAULT_ADDR:-https://vault.example.com}"
unset VAULT_CACERT VAULT_CAPATH

ORG=your-org
declare -A REPO=(
  [api]=my-api
  [web]=my-web
  [admin]=my-admin
  [worker]=my-worker
  [ssr]=my-ssr
)
SERVICES="api web admin worker ssr"
JWT_PATH=github-actions
GH_ISSUER=https://token.actions.githubusercontent.com

MODE="${1:-}"
case "$MODE" in plan | apply | approle) ;; *) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;; esac

command -v vault > /dev/null || { echo "vault CLI not found" >&2; exit 1; }
command -v jq > /dev/null || { echo "jq not found (apt install jq)" >&2; exit 1; }
vault token lookup > /dev/null 2>&1 || { echo "Not logged in: run  vault login  first" >&2; exit 1; }

say() { printf '\n== %s\n' "$*"; }
# run: print the command in plan mode, run it in apply mode. Data comes on stdin.
run() {
  if [ "$MODE" = plan ]; then
    echo "   vault $*"
    [ -t 0 ] || sed 's/^/      | /'
  else
    vault "$@" > /dev/null
    echo "   ok: vault $*"
  fi
}

all_repos_json() {
  for s in $SERVICES; do echo "$ORG/${REPO[$s]}"; done | jq -R . | jq -sc .
}

if [ "$MODE" = approle ]; then
  echo "API_VAULT_ROLE_ID=$(vault read -field=role_id auth/approle/role/myapp-api-dev/role-id)"
  echo "API_VAULT_SECRET_ID=$(vault write -f -field=secret_id auth/approle/role/myapp-api-dev/secret-id)"
  echo
  echo "Put both lines in /opt/myapp/.env on the dev server (mode 600). Do not paste them anywhere else."
  exit 0
fi

# ------------------------------------------------------------------ login method
say "GitHub OIDC login at auth/$JWT_PATH"
if vault auth list -format=json | jq -e --arg p "$JWT_PATH/" 'has($p)' > /dev/null; then
  echo "   already enabled"
else
  run auth enable -path="$JWT_PATH" -description="GitHub Actions OIDC (CI/CD pipelines)" jwt < /dev/null
fi
run write "auth/$JWT_PATH/config" oidc_discovery_url="$GH_ISSUER" bound_issuer="$GH_ISSUER" < /dev/null
run auth tune -default-lease-ttl=5m -max-lease-ttl=15m "$JWT_PATH/" < /dev/null

# ------------------------------------------------------------------ policies
say "Policies"
run policy write ci-myapp-read - << 'EOF'
path "secret/data/ci/nexus-read" { capabilities = ["read"] }
EOF

for s in $SERVICES; do
  run policy write "ci-myapp-$s-dev" - << EOF
path "secret/data/ci/nexus"      { capabilities = ["read"] }
path "secret/data/ci/teams"      { capabilities = ["read"] }
path "secret/data/ci/github-app" { capabilities = ["read"] }
path "secret/data/myapp/dev/$s"    { capabilities = ["read"] }
path "secret/data/myapp/dev/$s-ci" { capabilities = ["read"] }
EOF
done

run policy write ci-myapp-queue - << 'EOF'
path "secret/data/ci/github-app" { capabilities = ["read"] }
path "secret/data/ci/teams"      { capabilities = ["read"] }
EOF

run policy write ci-myapp-nightly - << 'EOF'
path "secret/data/ci/nexus"           { capabilities = ["read"] }
path "secret/data/ci/github-app"      { capabilities = ["read"] }
path "secret/data/ci/teams"           { capabilities = ["read"] }
path "secret/data/myapp/dev/api-ci" { capabilities = ["read"] }
EOF

run policy write app-myapp-api-dev - << 'EOF'
path "secret/data/myapp/dev/api" { capabilities = ["read"] }
EOF

# ------------------------------------------------------------------ roles
say "Roles (who may log in as what)"
repos=$(all_repos_json)

# Any job of the 5 repositories, pull requests included: Nexus read-only user only.
jq -n --argjson r "$repos" '{
  role_type: "jwt", user_claim: "repository", bound_audiences: ["vault"],
  bound_claims_type: "string", bound_claims: {repository: $r},
  token_policies: ["ci-myapp-read"], token_ttl: 300, token_max_ttl: 600
}' | run write "auth/$JWT_PATH/role/myapp-read" -

# Build + deploy: only dev.yml as it is on the dev branch of that repository.
for s in $SERVICES; do
  full="$ORG/${REPO[$s]}"
  jq -n --arg repo "$full" --arg s "$s" '{
    role_type: "jwt", user_claim: "repository", bound_audiences: ["vault"],
    bound_claims_type: "string",
    bound_claims: {
      repository: $repo,
      ref: "refs/heads/dev",
      job_workflow_ref: ($repo + "/.github/workflows/dev.yml@refs/heads/dev")
    },
    token_policies: ["ci-myapp-" + $s + "-dev"], token_ttl: 300, token_max_ttl: 900
  }' | run write "auth/$JWT_PATH/role/myapp-$s-dev" -
done

# Merge queue: merge-queue.yml on the dev branch of any of the 5 repositories.
jq -n --argjson r "$repos" '{
  role_type: "jwt", user_claim: "repository", bound_audiences: ["vault"],
  bound_claims_type: "string",
  bound_claims: {
    repository: $r,
    job_workflow_ref: [$r[] | . + "/.github/workflows/merge-queue.yml@refs/heads/dev"]
  },
  token_policies: ["ci-myapp-queue"], token_ttl: 300, token_max_ttl: 600
}' | run write "auth/$JWT_PATH/role/myapp-queue" -

# Nightly report: nightly.yml on the dev branch of my-api only.
api="$ORG/${REPO[api]}"
jq -n --arg repo "$api" '{
  role_type: "jwt", user_claim: "repository", bound_audiences: ["vault"],
  bound_claims_type: "string",
  bound_claims: {
    repository: $repo,
    job_workflow_ref: ($repo + "/.github/workflows/nightly.yml@refs/heads/dev")
  },
  token_policies: ["ci-myapp-nightly"], token_ttl: 600, token_max_ttl: 900
}' | run write "auth/$JWT_PATH/role/myapp-nightly" -

# ------------------------------------------------------------------ API runtime (AppRole)
say "AppRole for the API container on the dev server"
if vault auth list -format=json | jq -e 'has("approle/")' > /dev/null; then
  echo "   approle already enabled"
else
  run auth enable approle < /dev/null
fi
run write auth/approle/role/myapp-api-dev \
  token_policies=app-myapp-api-dev token_ttl=10m token_max_ttl=30m secret_id_ttl=0 < /dev/null

echo
if [ "$MODE" = plan ]; then
  echo "Nothing was changed. Run:  ./vault-ci-setup.sh apply"
else
  echo "Done. Roles: myapp-read, myapp-{api,web,admin,worker,ssr}-dev, myapp-queue, myapp-nightly."
  echo "Next: ./vault-ci-setup.sh approle   (role_id + secret_id for the dev server)"
fi
