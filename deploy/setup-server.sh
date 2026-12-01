#!/usr/bin/env bash
# One-time setup of a MyApp deploy server (Ubuntu 22.04 / 24.04). Run as root from the
# folder this script is in (it needs the files next to it):
#
#   sudo ./setup-server.sh                 install + configure (safe to run again)
#   sudo ./setup-server.sh --firewall      also turn on ufw: SSH + the app ports only
#
# What it does:
#   - Docker Engine + compose plugin (Ubuntu packages) if missing
#   - user "deploy" (no password, no sudo except the read-only audit), in the docker group
#   - /opt/myapp (docker-compose.yml, .env, env/, data/), /opt/deploy (deploy.sh, myapp.conf)
#   - /usr/local/sbin/ci-audit + its sudoers line, lynis
#   - ~deploy/.ssh/authorized_keys from ./authorized_keys.myapp (the lines vault-import.sh printed)
# What it does NOT do (it prints them at the end): docker login, the API AppRole ids.
set -euo pipefail
cd "$(dirname "$0")"

[ "$(id -u)" -eq 0 ] || { echo "run as root (sudo)" >&2; exit 1; }
for f in docker-compose.yml deploy.sh ci-audit.sh env.example; do
  [ -f "$f" ] || { echo "missing $f next to this script" >&2; exit 1; }
done
FIREWALL=0
[ "${1:-}" = "--firewall" ] && FIREWALL=1

APP=/opt/myapp
DEP=/opt/deploy
step() { printf '\n== %s\n' "$*"; }

step "Docker"
if ! command -v docker > /dev/null 2>&1; then
  apt-get update -qq
  apt-get install -y -qq docker.io docker-compose-v2 > /dev/null
  systemctl enable --now docker
fi
docker --version
docker compose version
need="2.24.0"
have=$(docker compose version --short 2> /dev/null | sed 's/^v//')
if [ "$(printf '%s\n%s\n' "$need" "$have" | sort -V | head -1)" != "$need" ]; then
  echo "docker compose $have is too old (need >= $need for env_file 'required: false')" >&2
  exit 1
fi

step "User deploy"
if ! id deploy > /dev/null 2>&1; then
  adduser --disabled-password --gecos "MyApp CI deploy" deploy > /dev/null
fi
usermod -aG docker deploy
passwd -l deploy > /dev/null 2>&1 || true   # key login only

step "Folders"
install -d -o deploy -g deploy -m 0750 "$APP" "$APP/env" "$APP/data" "$APP/data/api-uploads" "$APP/data/worker"
install -d -o deploy -g deploy -m 0750 /opt/backups/myapp
install -d -o root -g root -m 0755 "$DEP"

step "Files"
install -o deploy -g deploy -m 0640 docker-compose.yml "$APP/docker-compose.yml"
install -o root -g root -m 0755 deploy.sh "$DEP/deploy.sh"          # deploy can run it, not change it
if [ ! -f "$DEP/myapp.conf" ]; then
  cat > "$DEP/myapp.conf" << 'EOF'
# /opt/deploy/myapp.conf   (owner root: the deploy user reads it, cannot change it)
APP_DIR=/opt/myapp
BACKUP_DIR=/opt/backups/myapp
KEEP_BACKUPS=14
HEALTH_TIMEOUT=180
# Database backup before every API deploy: create /opt/myapp/env/db-backup.env
# (PGHOST, PGPORT, PGUSER, PGPASSWORD, PGDATABASE) and uncomment the next line.
# BACKUP_CMD='set -o pipefail; docker compose --project-directory /opt/myapp -f /opt/myapp/docker-compose.yml --env-file /opt/myapp/.env --profile tools run --rm -T pgdump | gzip'
EOF
  chmod 0644 "$DEP/myapp.conf"
fi
if [ ! -f "$APP/.env" ]; then
  sed 's/^BIND_ADDR=.*/BIND_ADDR=0.0.0.0/' env.example > "$APP/.env"
  echo "   created $APP/.env (BIND_ADDR=0.0.0.0: no domain yet)"
else
  echo "   $APP/.env exists, not changed"
fi
chown deploy:deploy "$APP/.env"
chmod 0600 "$APP/.env"
touch "$APP/tags.env" && chown deploy:deploy "$APP/tags.env" && chmod 0640 "$APP/tags.env"
[ -f nginx-myapp.conf.example ] && install -m 0644 nginx-myapp.conf.example "$DEP/nginx-myapp.conf.example"

step "Server audit (nightly report)"
install -o root -g root -m 0755 ci-audit.sh /usr/local/sbin/ci-audit
echo 'deploy ALL=(root) NOPASSWD: /usr/local/sbin/ci-audit' > /etc/sudoers.d/ci-audit
chmod 0440 /etc/sudoers.d/ci-audit
visudo -cf /etc/sudoers.d/ci-audit > /dev/null
command -v lynis > /dev/null 2>&1 || apt-get install -y -qq lynis > /dev/null || true

step "SSH keys for CI"
install -d -o deploy -g deploy -m 0700 /home/deploy/.ssh
if [ -f authorized_keys.myapp ]; then
  grep -E '^restrict,command="/opt/deploy/deploy\.sh (api|web|admin|worker|ssr)" ssh-ed25519 ' authorized_keys.myapp \
    > /home/deploy/.ssh/authorized_keys || true
  chown deploy:deploy /home/deploy/.ssh/authorized_keys
  chmod 0600 /home/deploy/.ssh/authorized_keys
  echo "   $(wc -l < /home/deploy/.ssh/authorized_keys) CI keys installed"
else
  echo "   authorized_keys.myapp not found: put the 5 'restrict,command=...' lines in it and run again"
fi

if [ "$FIREWALL" -eq 1 ]; then
  step "Firewall (ufw)"
  apt-get install -y -qq ufw > /dev/null
  ufw allow OpenSSH > /dev/null
  ufw allow 5001,8081,8082,8083,9221/tcp > /dev/null
  ufw --force enable > /dev/null
  ufw status | sed 's/^/   /'
  echo "   NOTE: Docker publishes ports through its own iptables rules, around ufw."
  echo "   With BIND_ADDR=127.0.0.1 (later, behind nginx) only 22/80/443 should be open."
fi

cat << EOF

== Done. Still to do by hand (secrets never go through this script):

1) Let the server pull images from Nexus (as the deploy user, password of server-pull):
     sudo -u deploy docker login nexus.example.com -u server-pull

2) On the VAULT server:  ./vault-ci-setup.sh approle
   then put the two lines it prints in $APP/.env here:
     sudo nano $APP/.env        (API_VAULT_ROLE_ID=..., API_VAULT_SECRET_ID=...)

3) Check:
     sudo -u deploy docker compose --project-directory $APP -f $APP/docker-compose.yml \\
       --env-file $APP/.env --env-file $APP/tags.env config --quiet && echo compose OK
EOF
