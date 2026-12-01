#!/usr/bin/env bash
# Fill Vault for the MyApp CI/CD from .env files, in one go, on the Vault server.
#
#   ./vault-import.sh status        what is in Vault now: every path, every key, EMPTY / MISSING
#                                   (never prints a value)
#   ./vault-import.sh plan          what "apply" would write (key names only)
#   ./vault-import.sh apply         write every file in ./import/ to Vault, then shred the files
#   ./vault-import.sh ssh-keys [service...]
#                                   make deploy keys (default: all 5), store them in Vault, print
#                                   the authorized_keys lines for the dev server.
#                                   One new service only:  ./vault-import.sh ssh-keys ssr
#   ./vault-import.sh github-app <CLIENT_ID> <file.pem>
#                                   store the GitHub App key (multi-line) and shred the .pem
#
# Before: vault login   (Vault UI -> user menu top right -> "Copy token", paste it)
#
# The files in ./import/ are named after the Vault path, with "__" in place of "/":
#   import/myapp__dev__api.env      -> secret/myapp/dev/api
#   import/myapp__dev__web.env      -> secret/myapp/dev/web      (VITE_* lines only)
#   import/myapp__dev__admin.env    -> secret/myapp/dev/admin    (VITE_* lines only)
#   import/myapp__dev__worker.env   -> secret/myapp/dev/worker
#   import/myapp__dev__ssr.env      -> secret/myapp/dev/ssr      (VITE_* lines only)
#   import/ci__teams.env              -> secret/ci/teams
# Format: the normal .env format (KEY=value, # comments, quotes are removed).
# "apply" REPLACES the whole secret with the file's content.
set -euo pipefail
cd "$(dirname "$0")"

MOUNT=secret
IMPORT_DIR=import
export VAULT_ADDR="${VAULT_ADDR:-https://vault.example.com}"
unset VAULT_CACERT VAULT_CAPATH   # the public certificate is Let's Encrypt; the old self-signed CA breaks it

# What the pipeline reads: path -> required keys (space separated).
# For the app env paths only a few keys are listed: the ones the app can not start without.
declare -A EXPECTED=(
  [ci/nexus-read]="NEXUS_USER NEXUS_PASSWORD"
  [ci/nexus]="NEXUS_USER NEXUS_PASSWORD"
  [ci/teams]="TEAMS_WEBHOOK_URL TEAMS_REPORT_WEBHOOK_URL"
  [ci/github-app]="CLIENT_ID PRIVATE_KEY"
  [myapp/dev/api]="JWT_SECRET PGHOST PGPORT PGUSER PGPASSWORD PGDATABASE"
  [myapp/dev/web]="VITE_API_URL"
  [myapp/dev/admin]="VITE_API_BASE_URL"
  [myapp/dev/worker]="PUBLIC_BASE_URL"
  [myapp/dev/ssr]="VITE_API_BASE_URL"
  [myapp/dev/api-ci]="DEPLOY_SSH_KEY"
  [myapp/dev/web-ci]="DEPLOY_SSH_KEY"
  [myapp/dev/admin-ci]="DEPLOY_SSH_KEY"
  [myapp/dev/worker-ci]="DEPLOY_SSH_KEY"
  [myapp/dev/ssr-ci]="DEPLOY_SSH_KEY"
)
ORDER="ci/nexus-read ci/nexus ci/teams ci/github-app myapp/dev/api myapp/dev/web myapp/dev/admin myapp/dev/worker myapp/dev/ssr myapp/dev/api-ci myapp/dev/web-ci myapp/dev/admin-ci myapp/dev/worker-ci myapp/dev/ssr-ci"
# Keys that may stay empty on purpose.
OPTIONAL_EMPTY="TEAMS_WEBHOOK_URL TEAMS_REPORT_WEBHOOK_URL"

need() { command -v "$1" > /dev/null || { echo "missing: $1 (apt install $2)" >&2; exit 1; }; }
need vault vault
need jq jq
need python3 python3

check_login() {
  if ! vault token lookup > /dev/null 2>&1; then
    echo "Not logged in to Vault. Run:  vault login   and paste the token from the UI (user menu -> Copy token)." >&2
    exit 1
  fi
}

# .env file -> JSON object on stdout. $2 = "vite" keeps only VITE_* keys.
env_to_json() {
  python3 - "$1" "${2:-}" << 'PY'
import json, re, sys
path, only = sys.argv[1], sys.argv[2]
out = {}
for raw in open(path, encoding="utf-8-sig"):
    line = raw.rstrip("\r\n").strip()
    if not line or line.startswith("#") or "=" not in line:
        continue
    if line.startswith("export "):
        line = line[7:].lstrip()
    k, v = line.split("=", 1)
    k, v = k.strip(), v.strip()
    if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", k):
        print(f"  ! skipped a line with an invalid name: {k!r}", file=sys.stderr)
        continue
    if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
        v = v[1:-1]
    elif " #" in v:                      # inline comment after an unquoted value
        v = v.split(" #", 1)[0].rstrip()
    if only == "vite" and not k.startswith("VITE_"):
        continue
    out[k] = v
print(json.dumps(out))
PY
}

path_of() { local f; f=$(basename "$1" .env); echo "${f//__//}"; }
filter_of() { case "$1" in myapp/dev/web | myapp/dev/admin | myapp/dev/ssr) echo vite ;; *) echo "" ;; esac; }

cmd_status() {
  check_login
  printf '%-26s %s\n' "PATH" "KEYS (ok / EMPTY / MISSING)"
  for p in $ORDER; do
    if ! data=$(vault kv get -mount="$MOUNT" -format=json "$p" 2> /dev/null | jq -c '.data.data // {}'); then
      printf '%-26s %s\n' "$p" "*** NOT IN VAULT ***"
      continue
    fi
    line=""
    for k in ${EXPECTED[$p]}; do
      if ! jq -e --arg k "$k" 'has($k)' <<< "$data" > /dev/null; then
        line+="$k:MISSING  "
      elif jq -e --arg k "$k" '.[$k] == ""' <<< "$data" > /dev/null; then
        case " $OPTIONAL_EMPTY " in *" $k "*) line+="$k:empty(ok)  " ;; *) line+="$k:EMPTY  " ;; esac
      else
        line+="$k:ok  "
      fi
    done
    others=$(jq -r --arg e "${EXPECTED[$p]}" '($e | split(" ")) as $x | [keys[] | select(. as $k | $x | index($k) | not)] | length' <<< "$data")
    empties=$(jq -r '[to_entries[] | select(.value == "")] | length' <<< "$data")
    printf '%-26s %s(+%s other keys, %s empty in total)\n' "$p" "$line" "$others" "$empties"
  done
  echo
  echo "Only key names and EMPTY/MISSING are shown, never values."
}

cmd_plan_or_apply() {
  local mode=$1
  shopt -s nullglob
  local files=("$IMPORT_DIR"/*.env)
  if [ "${#files[@]}" -eq 0 ]; then
    echo "No files in $IMPORT_DIR/. Put the .env files there, named like myapp__dev__api.env" >&2
    exit 1
  fi
  [ "$mode" = apply ] && check_login
  for f in "${files[@]}"; do
    p=$(path_of "$f")
    if [ -z "${EXPECTED[$p]+x}" ]; then
      echo "!! $f -> $p is not a path the pipeline uses (typo in the file name?). Skipped."
      continue
    fi
    json=$(env_to_json "$f" "$(filter_of "$p")")
    n=$(jq 'length' <<< "$json")
    empty=$(jq -r '[to_entries[] | select(.value == "") | .key] | join(" ")' <<< "$json")
    missing=""
    for k in ${EXPECTED[$p]}; do
      jq -e --arg k "$k" 'has($k)' <<< "$json" > /dev/null || missing+="$k "
    done
    echo "== $f  ->  $MOUNT/$p  ($n keys)"
    echo "   keys:    $(jq -r 'keys | join(" ")' <<< "$json")"
    [ -n "$empty" ] && echo "   EMPTY:   $empty"
    [ -n "$missing" ] && echo "   MISSING: $missing"
    if [ "$mode" = apply ]; then
      if [ "$n" -eq 0 ]; then echo "   nothing to write, skipped"; continue; fi
      vault kv put -mount="$MOUNT" "$p" - <<< "$json" > /dev/null
      shred -u "$f" 2> /dev/null || rm -f "$f"
      echo "   written to Vault, file shredded"
    fi
  done
  [ "$mode" = plan ] && echo && echo "Nothing written. Run:  ./vault-import.sh apply"
}

cmd_ssh_keys() {
  need ssh-keygen openssh-client
  check_login
  TMPK=$(mktemp -d)
  trap 'rm -rf "${TMPK:-}"' EXIT
  local tmp=$TMPK
  local services=("$@")
  [ "${#services[@]}" -gt 0 ] || services=(api web admin worker ssr)
  for s in "${services[@]}"; do
    case "$s" in api | web | admin | worker | ssr) ;; *) echo "unknown service: $s" >&2; exit 1 ;; esac
  done
  echo "# Put these lines in /home/deploy/.ssh/authorized_keys on the DEV server:"
  for s in "${services[@]}"; do
    ssh-keygen -q -t ed25519 -N "" -C "ci-myapp-$s" -f "$tmp/$s"
    vault kv put -mount="$MOUNT" "myapp/dev/$s-ci" DEPLOY_SSH_KEY=@"$tmp/$s" > /dev/null
    echo "restrict,command=\"/opt/deploy/deploy.sh $s\" $(cat "$tmp/$s.pub")"
    shred -u "$tmp/$s" 2> /dev/null || rm -f "$tmp/$s"
  done
  echo "# Private keys are in Vault (myapp/dev/<service>-ci, key DEPLOY_SSH_KEY) and were deleted here."
  echo "# Running this again makes NEW keys: update authorized_keys again."
}

cmd_github_app() {
  local id=${1:?usage: github-app <CLIENT_ID> <file.pem>} pem=${2:?usage: github-app <CLIENT_ID> <file.pem>}
  check_login
  grep -q "BEGIN .*PRIVATE KEY" "$pem" || { echo "$pem does not look like a private key (.pem)" >&2; exit 1; }
  vault kv put -mount="$MOUNT" ci/github-app CLIENT_ID="$id" PRIVATE_KEY=@"$pem" > /dev/null
  shred -u "$pem" 2> /dev/null || rm -f "$pem"
  echo "ci/github-app written (CLIENT_ID + PRIVATE_KEY with its line breaks); $pem shredded"
}

case "${1:-}" in
  status) cmd_status ;;
  plan) cmd_plan_or_apply plan ;;
  apply) cmd_plan_or_apply apply ;;
  ssh-keys) shift; cmd_ssh_keys "$@" ;;
  github-app) shift; cmd_github_app "$@" ;;
  *) sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
