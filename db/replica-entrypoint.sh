#!/bin/bash
# Streaming replica: clone the primary once, then follow it.
set -euo pipefail
PGDATA=/var/lib/postgresql/data

if [ "$(id -u)" = 0 ]; then
  mkdir -p "$PGDATA" && chown -R postgres:postgres "$PGDATA" && chmod 700 "$PGDATA"
  exec gosu postgres bash "$0" "$@"
fi

if [ ! -s "$PGDATA/PG_VERSION" ]; then
  export PGPASSWORD
  PGPASSWORD=$(cat /run/secrets/replicator_password)
  until pg_basebackup -h db-primary -U replicator -D "$PGDATA" -R -X stream -c fast; do
    echo "primary not ready, retrying"; rm -rf "${PGDATA:?}"/*; sleep 1
  done
  chmod 700 "$PGDATA"
fi

exec postgres -c hot_standby=on
