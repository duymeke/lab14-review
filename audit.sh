#!/usr/bin/env bash
# Security audit of the lab14ha stack. Exit 1 = at least one check failed.
# Run from the project directory with the stack up: ./audit.sh
set -uo pipefail
cd "$(dirname "$0")"
fail=0
check() { if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1 (got: $2)"; fail=1; fi; }

# --- 1. database reachable from untrusted networks -------------------------
for s in db-primary db-replica; do
  check "$s publishes no port" "$(docker inspect "$(docker compose ps -q $s)" \
    --format '{{json .HostConfig.PortBindings}}')" "{}"
done
check "nothing listens on host port 5432" \
  "$(timeout 2 bash -c '</dev/tcp/127.0.0.1/5432' 2>/dev/null && echo open || echo closed)" closed

# --- 2. credentials in plain text ------------------------------------------
check "no PASSWORD= in any container's environment" "$(docker inspect $(docker compose ps -q) \
  --format '{{json .Config.Env}}' | grep -c 'PASSWORD=')" 0
check "no .env file with a password in the project" \
  "$( [ -f .env ] && grep -ci password .env || echo 0)" 0
check "no compose.override.yaml (silently merged into compose.yaml)" \
  "$( [ -e compose.override.yaml ] && echo present || echo absent)" absent

# --- 3. admin access open / containers running as root ---------------------
for s in $(docker compose config --services | grep '^web-'); do
  check "$s does not run as root" "$(docker compose exec -T "$s" id -u 2>/dev/null)" 10001
done
check "writer does not run as root" "$(docker compose exec -T writer id -u 2>/dev/null)" 10001

# --- 4. secrets in Git ------------------------------------------------------
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  check "nothing under secrets/ or .env is tracked by git" \
    "$(git ls-files -- secrets .env | wc -l | tr -d ' ')" 0
  check ".env and secrets/ never appear in git log --all" \
    "$(git log --all --oneline -- .env secrets/ | wc -l | tr -d ' ')" 0
  check "secrets/, backups/ and .env are git-ignored" \
    "$(git check-ignore --no-index secrets/x .env backups/x | wc -l | tr -d ' ')" 3
else
  echo "FAIL not a git repository (cannot check git history)"; fail=1
fi

exit $fail
