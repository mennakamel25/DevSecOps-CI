#!/usr/bin/env bash
# Read-only server audit for the nightly pipeline. Install as root:
#
#   sudo install -o root -g root -m 0755 ci-audit.sh /usr/local/sbin/ci-audit
#   echo 'deploy ALL=(root) NOPASSWD: /usr/local/sbin/ci-audit' | sudo tee /etc/sudoers.d/ci-audit
#   sudo chmod 0440 /etc/sudoers.d/ci-audit
#
# Tools (once):
#   sudo apt-get install -y lynis
#   sudo git clone --depth 1 https://github.com/docker/docker-bench-security /opt/docker-bench-security
#
# Output lines the report understands:
#   WARNING|<test-id>|<message>|<details>|<solution>|   (Lynis)
#   [WARN] <id> - <message>                              (Docker Bench)
set -uo pipefail

echo "== Lynis =="
if command -v lynis > /dev/null 2>&1; then
  lynis audit system --quick --no-colors --quiet > /dev/null 2>&1
  grep -E '^warning\[\]=' /var/log/lynis-report.dat | sed -E 's/^warning\[\]=/WARNING|/'
else
  echo "lynis is not installed"
fi

echo "== Docker Bench =="
if [ -x /opt/docker-bench-security/docker-bench-security.sh ]; then
  (cd /opt/docker-bench-security && ./docker-bench-security.sh -b 2> /dev/null) | grep -E '^\[WARN\]'
else
  echo "docker-bench-security is not installed"
fi
exit 0
