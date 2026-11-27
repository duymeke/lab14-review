#!/usr/bin/env bash
# Creates the three secret files (never committed: secrets/ is in .gitignore).
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p secrets backups
for s in postgres_password app_db_password replicator_password; do
  [ -s "secrets/$s.txt" ] || openssl rand -hex 16 > "secrets/$s.txt"
done
ls -l secrets
