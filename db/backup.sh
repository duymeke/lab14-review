#!/bin/bash
# Logical backup of the current primary every BACKUP_INTERVAL seconds, keep the last BACKUP_KEEP.
set -uo pipefail
INTERVAL=${BACKUP_INTERVAL:-120}
KEEP=${BACKUP_KEEP:-5}
export PGPASSWORD
# bash as PID 1 ignores SIGTERM: without this trap `docker compose stop backup` waits 10 s
# and a dump can still run in that window (Task 4 finding: the newest dump was post-DELETE).
trap 'echo "$(date -u +%T) stopping"; exit 0' TERM INT
while true; do
  PGPASSWORD=$(cat /run/secrets/postgres_password)   # re-read: survives a rotation
  host=$(cat /config/db_host)                        # back up whoever is primary now
  f=/backups/app-$(date -u +%Y%m%dT%H%M%SZ).dump
  if pg_dump -h "$host" -U postgres -Fc app > "$f.part" && mv "$f.part" "$f"; then
    echo "$(date -u +%T) backup ok: $f ($(stat -c %s "$f") bytes, host=$host)"
  else
    echo "$(date -u +%T) backup FAILED (host=$host)"; rm -f "$f.part"
  fi
  ls -1t /backups/app-*.dump 2>/dev/null | tail -n +$((KEEP + 1)) | xargs -r rm -f
  sleep "$INTERVAL" & wait $!
done
