#!/bin/bash
# Logical backup of the current primary every BACKUP_INTERVAL seconds, keep the last BACKUP_KEEP.
set -uo pipefail
INTERVAL=${BACKUP_INTERVAL:-120}
KEEP=${BACKUP_KEEP:-5}
export PGPASSWORD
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
  sleep "$INTERVAL"
done
