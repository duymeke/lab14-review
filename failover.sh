#!/usr/bin/env bash
# Automatic failover: 3 failed checks of the primary in a row = promote the replica.
#   1. fence the old primary (so it can never accept writes again: no split brain)
#   2. promote db-replica (pg_promote)
#   3. repoint config/db_host (the app reads it on every request)
#   4. wait for the first db=ok through the load balancer
# Usage: ./failover.sh [lb-url]      (run from the project directory)
set -uo pipefail
cd "$(dirname "$0")"
URL=${1:-http://localhost:8080/}
ts() { echo "$(date +%T.%N | cut -c1-12) $*"; }

fails=0
ts "watching db-primary (current db_host: $(cat config/db_host))"
while true; do
  if docker compose exec -T db-replica pg_isready -h db-primary -t 1 -q; then
    fails=0
  else
    fails=$((fails + 1))
    ts "primary check failed ($fails/3)"
  fi
  if [ "$fails" -ge 3 ]; then
    ts "FAILOVER started"
    # 1. fencing: make sure the old primary is down and stays down.
    #    On a network blip it may still be alive and taking writes.
    docker compose kill db-primary >/dev/null 2>&1
    docker compose stop db-primary >/dev/null 2>&1
    ts "fenced db-primary (killed + stopped; it will not restart by itself)"
    # 2. promote
    out=$(docker compose exec -T db-replica psql -U postgres -tAc \
          "SELECT pg_promote(wait => true, wait_seconds => 30)")
    ts "promoted db-replica (pg_promote returned: $out)"
    # 3. repoint: rewrite the file in place (same inode, the bind mount sees it)
    echo db-replica > config/db_host
    ts "repointed config/db_host -> $(cat config/db_host)"
    # 4. verify what users see
    for _ in $(seq 1 60); do
      if curl -s -m 2 "$URL" | grep -q 'db=ok'; then ts "first db=ok through the load balancer"; break; fi
      sleep 0.2
    done
    ts "FAILOVER done. Next: RUNBOOK.md 'after a failover' (rebuild the old primary as a replica)"
    break
  fi
  sleep 1
done
