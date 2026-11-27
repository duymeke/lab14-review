#!/usr/bin/env bash
# One failover game-day run, measured end to end.
# Usage: ./drill-failover.sh <run-number>   -> evidence/task3-run<N>.txt
# Resets the stack, lets the writer write, kills the primary with failover.sh running,
# then computes RTO (kill -> first db=ok) and RPO (ids the writer reported vs ids in the new primary).
set -uo pipefail
cd "$(dirname "$0")"
N=${1:?run number}
OUT=evidence/task3-run$N.txt; RAW=evidence/raw; mkdir -p "$RAW"
ts() { date +%T.%N | cut -c1-12; }

docker compose down -v >/dev/null 2>&1
echo db-primary > config/db_host
docker compose up -d >/dev/null 2>&1
sleep 25                                  # writer writes ~20 rows, replica streams

DURATION=40 ./watch.sh http://localhost:8080/ 0.2 > "$RAW/watch-run$N.txt" 2>&1 &
./failover.sh > "$RAW/failover-run$N.txt" 2>&1 &
sleep 4
KILL=$(ts); docker compose kill db-primary >/dev/null 2>&1
wait

# RPO: every id the writer printed as "written" must be in the new primary
docker compose logs writer --no-log-prefix | grep -o 'written id=[0-9]*' | cut -d= -f2 | sort -n > "$RAW/written-run$N.txt"
docker compose exec -T db-replica psql -U postgres -d app -tAc "select id from notes order by id" | sort -n > "$RAW/inprimary-run$N.txt"
LOST=$(comm -23 "$RAW/written-run$N.txt" "$RAW/inprimary-run$N.txt" | wc -l)
FIRST_OK=$(awk -v k="$KILL" '$1>k && /db=ok/ {print $1; exit}' "$RAW/watch-run$N.txt")
FIRST_BAD=$(awk -v k="$KILL" '$1>k && (/db=DOWN/||/FAIL/) {print $1; exit}' "$RAW/watch-run$N.txt")
rto() { python3 - "$1" "$2" <<'PY'
import sys; from datetime import datetime as d
f="%H:%M:%S.%f"; print(round((d.strptime(sys.argv[2],f)-d.strptime(sys.argv[1],f)).total_seconds(),1))
PY
}
{
  echo "## Run $N"
  echo "primary killed at        $KILL"
  echo "--- failover.sh"; cat "$RAW/failover-run$N.txt"
  echo "--- watch.sh (users)";   tail -1 "$RAW/watch-run$N.txt"
  echo "first bad page           ${FIRST_BAD:--}"
  echo "first db=ok after kill   $FIRST_OK"
  echo "RTO (kill -> first db=ok)  $(rto "$KILL" "$FIRST_OK") s"
  echo "writer reported written: $(wc -l < "$RAW/written-run$N.txt") ids (max $(tail -1 "$RAW/written-run$N.txt"))"
  echo "ids in new primary:      $(wc -l < "$RAW/inprimary-run$N.txt")"
  echo "RPO: reported-but-missing ids = $LOST"
  echo "--- writer around the failover"
  docker compose logs writer --no-log-prefix | grep -B2 -A3 -m1 FAILED
  docker compose logs writer --no-log-prefix | grep -A1 'connected to db-replica' | head -2
} | tee "$OUT"
