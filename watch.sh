#!/usr/bin/env bash
# What users see: one request every INTERVAL seconds, one line per request.
# Usage: ./watch.sh http://localhost:8080/ [interval]     (Ctrl-C = summary)
#        DURATION=60 ./watch.sh http://localhost:8080/    (stop after 60 s)
URL=${1:-http://localhost:8080/}
INTERVAL=${2:-0.5}
DURATION=${DURATION:-0}
total=0 failed=0 down=0 first_fail="" last_fail="" first_down="" last_down=""
start=$(date +%s)

summary() {
  echo "---"
  echo "requests=$total failed=$failed (first ${first_fail:--}, last ${last_fail:--})" \
       "db_down=$down (first ${first_down:--}, last ${last_down:--})"
  exit 0
}
trap summary INT TERM

while true; do
  t=$(date +%T.%N | cut -c1-12)
  out=$(curl -s -m 2 -w '\nHTTP=%{http_code}' "$URL")
  code=${out##*HTTP=}
  body=$(head -1 <<<"$out")
  total=$((total + 1))
  if [ "$code" != 200 ]; then
    failed=$((failed + 1)); first_fail=${first_fail:-$t}; last_fail=$t
    echo "$t FAIL http=$code"
  else
    case "$body" in *db=DOWN*) down=$((down + 1)); first_down=${first_down:-$t}; last_down=$t;; esac
    echo "$t $body"
  fi
  if [ "$DURATION" -gt 0 ] && [ $(( $(date +%s) - start )) -ge "$DURATION" ]; then summary; fi
  sleep "$INTERVAL"
done
