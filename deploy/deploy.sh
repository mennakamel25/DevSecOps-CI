#!/usr/bin/env bash
# MyApp: the only command CI can run on a server. Installed as an SSH forced command,
# one key per repository, each bound to its own service:
#
#   ~deploy/.ssh/authorized_keys
#   command="/opt/deploy/deploy.sh api",no-pty,no-port-forwarding,no-agent-forwarding,no-X11-forwarding ssh-ed25519 AAAA... ci-myapp-api
#   command="/opt/deploy/deploy.sh web",...      ssh-ed25519 AAAA... ci-myapp-web
#   command="/opt/deploy/deploy.sh admin",...    ssh-ed25519 AAAA... ci-myapp-admin
#   command="/opt/deploy/deploy.sh worker",...   ssh-ed25519 AAAA... ci-myapp-worker
#   command="/opt/deploy/deploy.sh ssr",...      ssh-ed25519 AAAA... ci-myapp-ssr
#
# Allowed commands (from SSH_ORIGINAL_COMMAND):
#   deploy <git-sha>   pull that image, start it, wait until healthy; back to the previous one if not
#   rollback           start the previous image of this service again
#   status             the image tag of every service + docker compose ps
#   audit              run /usr/local/sbin/ci-audit (nightly server checks)
# A deploy may send an env file on stdin (the worker service): it replaces env/<service>.env.
set -euo pipefail

SERVICE="${1:-}"
CONF=/opt/deploy/myapp.conf     # root-owned, not writable by the deploy user
[ -f "$CONF" ] || { echo "config $CONF not found" >&2; exit 1; }
# shellcheck source=/dev/null
. "$CONF"

APP_DIR="${APP_DIR:-/opt/myapp}"
BACKUP_DIR="${BACKUP_DIR:-/opt/backups/myapp}"
KEEP_BACKUPS="${KEEP_BACKUPS:-14}"
TAGS="$APP_DIR/tags.env"

# service -> its compose services and the variable that holds its image tag
case "$SERVICE" in
  api)     UNITS=(api);                         TAG_VAR=API_TAG ;;
  web)     UNITS=(web);                         TAG_VAR=WEB_TAG ;;
  admin)   UNITS=(admin);                       TAG_VAR=ADMIN_TAG ;;
  worker)  UNITS=(worker);                      TAG_VAR=WORKER_TAG ;;
  ssr)     UNITS=(ssr);                         TAG_VAR=SSR_TAG ;;
  *) echo "unknown service '$SERVICE' (check authorized_keys)" >&2; exit 1 ;;
esac

log() { printf '%s [%s] %s\n' "$(date -u +%FT%TZ)" "$SERVICE" "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }

compose() {
  docker compose --project-directory "$APP_DIR" -f "$APP_DIR/docker-compose.yml" \
    --env-file "$APP_DIR/.env" --env-file "$TAGS" "$@"
}

get_tag() { grep -E "^$1=" "$TAGS" 2> /dev/null | tail -n1 | cut -d= -f2- || true; }
set_tag() {   # rewrite tags.env atomically
  local var=$1 val=$2 tmp
  tmp=$(mktemp "$APP_DIR/.tags.XXXXXX")
  { grep -vE "^$var=" "$TAGS" 2> /dev/null || true; echo "$var=$val"; } > "$tmp"
  chmod 640 "$tmp"
  mv "$tmp" "$TAGS"
}

backup_db() {
  [ -n "${BACKUP_CMD:-}" ] || { log "no BACKUP_CMD, skipping database backup"; return 0; }
  mkdir -p "$BACKUP_DIR"
  local file
  file="$BACKUP_DIR/db-$(date -u +%Y%m%dT%H%M%SZ).sql.gz"
  log "backing up the database"
  bash -c "$BACKUP_CMD" > "$file" || { rm -f "$file"; die "database backup failed"; }
  [ -s "$file" ] || { rm -f "$file"; die "database backup is empty"; }
  # keep the newest $KEEP_BACKUPS backups
  find "$BACKUP_DIR" -maxdepth 1 -name 'db-*.sql.gz' -printf '%T@ %p\n' | sort -rn |
    tail -n +"$((KEEP_BACKUPS + 1))" | cut -d' ' -f2- | xargs -r rm -f
}

receive_env() {   # env file on stdin (optional)
  local tmp
  tmp=$(mktemp)
  cat > "$tmp"
  if [ -s "$tmp" ]; then
    mkdir -p "$APP_DIR/env"
    install -m 600 "$tmp" "$APP_DIR/env/$SERVICE.env"
    log "installed env/$SERVICE.env ($(wc -l < "$tmp") lines)"
  fi
  rm -f "$tmp"
}

start() {   # start this service with the tag now in tags.env, wait for health
  compose pull --quiet "${UNITS[@]}"
  compose up -d --no-deps --wait --wait-timeout "${HEALTH_TIMEOUT:-180}" "${UNITS[@]}"
}

do_deploy() {
  local sha=$1 prev
  [[ "$sha" =~ ^[0-9a-f]{7,40}$ ]] || die "invalid commit sha"
  receive_env
  touch "$TAGS"
  prev=$(get_tag "$TAG_VAR")
  [ "$SERVICE" = api ] && backup_db
  set_tag "$TAG_VAR" "$sha"
  log "deploying $sha (previous: ${prev:-none})"
  if start; then
    [ -n "$prev" ] && [ "$prev" != "$sha" ] && set_tag "PREV_$TAG_VAR" "$prev"
    docker image prune -af --filter "until=168h" > /dev/null 2>&1 || true
    log "deployed $sha"
  else
    log "not healthy, going back to ${prev:-nothing}"
    compose logs --tail 80 "${UNITS[@]}" || true
    if [ -n "$prev" ]; then
      set_tag "$TAG_VAR" "$prev"
      start || log "previous version did not start either"
    fi
    exit 1
  fi
}

do_rollback() {
  local prev cur
  prev=$(get_tag "PREV_$TAG_VAR")
  cur=$(get_tag "$TAG_VAR")
  [ -n "$prev" ] || die "no previous version recorded"
  set_tag "$TAG_VAR" "$prev"
  set_tag "PREV_$TAG_VAR" "$cur"
  log "rolling back $cur -> $prev"
  start
  log "rolled back to $prev"
}

do_status() {
  grep -E '^(API|WEB|ADMIN|WORKER|SSR)_TAG=' "$TAGS" 2> /dev/null || true
  compose ps --format '{{.Service}}\t{{.Image}}\t{{.Status}}' || true
}

# One operation at a time on this server: the four repositories share it.
exec 9> "$APP_DIR/.deploy.lock"
flock -w 900 9 || die "another deploy has held the lock for 15 minutes"

read -r -a ARGS <<< "${SSH_ORIGINAL_COMMAND:-}"
case "${ARGS[0]:-}" in
  deploy)   [ "${#ARGS[@]}" -eq 2 ] || die "usage: deploy <sha>"; do_deploy "${ARGS[1]}" ;;
  rollback) do_rollback ;;
  status)   do_status ;;
  audit)    exec sudo -n /usr/local/sbin/ci-audit ;;
  *)        die "command not allowed: ${SSH_ORIGINAL_COMMAND:-<empty>}" ;;
esac
