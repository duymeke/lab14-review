#!/bin/bash
# Runs once, when the primary's data directory is created.
set -euo pipefail
APP_PW=$(cat /run/secrets/app_db_password)
REPL_PW=$(cat /run/secrets/replicator_password)

psql -v ON_ERROR_STOP=1 -U postgres -d app <<SQL
CREATE ROLE app LOGIN PASSWORD '${APP_PW}';
CREATE ROLE replicator REPLICATION LOGIN PASSWORD '${REPL_PW}';
CREATE TABLE notes (
  id         bigserial PRIMARY KEY,
  body       text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE notes OWNER TO app;
SQL

echo "host replication replicator all scram-sha-256" >> "$PGDATA/pg_hba.conf"
