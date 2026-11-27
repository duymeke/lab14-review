# RUNBOOK — Narxoz Shop (lab14ha, local "region")

Nobody needs to "call Aidar". Every command below can be run by whoever is on call.

## 0. What the system looks like

```
users ─► lb (HAProxy :8080) ─► web-a | web-b | web-c ─► config/db_host ─► db-primary ──stream──► db-replica
                                        writer ───────────┘       
```

* The app reads `config/db_host` and `secrets/app_db_password.txt` **on every request**.
* The writer reads the password **once at start-up**, the DB address on every reconnect.

## 1. Database primary fails

### What happens automatically (`./failover.sh` must be running)

| Step | Who | Typical time (measured, 2 runs) |
|---|---|---|
| 3 failed `pg_isready` checks, 1 s apart | failover.sh | ~3 s |
| Fence the old primary (`kill` + `stop`) | failover.sh | 0.2 s |
| `pg_promote()` on db-replica | failover.sh | 0.2 s |
| `config/db_host` ← `db-replica` | failover.sh | <0.01 s |
| Web pages back to `db=ok` | app (reads db_host per request) | next request |
| Writer reconnects to db-replica | writer (reconnect loop) | ≤1 s |

Measured RTO 3.4 s / 3.5 s, RPO 0 rows, 0 failed HTTP requests (pages showed `db=DOWN` for ~3 s).

Start it in a separate terminal and leave it running:

```bash
./failover.sh            # prints a timestamp for every step
```

### What a human must still do (no rush: the shop is up, but has NO database copy now)

1. **Confirm** the new primary takes writes:
   ```bash
   cat config/db_host                                   # db-replica
   docker compose exec db-replica psql -U postgres -tAc "select pg_is_in_recovery()"   # f
   ./watch.sh http://localhost:8080/                    # db=ok host=db-replica
   docker compose logs writer --tail 3                  # written id=...
   ```
2. **Find out why the old primary died** before touching it: `docker compose logs db-primary --tail 50`.
3. **Rebuild the old primary as a replica of the new one** (never just start it again: it
   would come back as a second primary = split brain). In this Compose setup the simplest
   correct way is to swap roles:
   * wipe the old primary's volume: `docker compose rm -sf db-primary && docker volume rm lab14ha_primary-data`
   * start a replica that clones from `db-replica` (same `replica-entrypoint.sh`, with
     `-h db-replica`), wait until `pg_stat_replication` on db-replica shows it `streaming`.
   * In the lab we reset instead: `docker compose down -v && echo db-primary > config/db_host && docker compose up -d`
     (this loses data: only for drills).
4. **Restart `./failover.sh`** — it stops after one failover on purpose.
5. Write the incident row: time of failure, RTO, RPO, what users saw.

### How to check that it worked

```bash
docker compose exec db-replica psql -U postgres -tAc "select pg_is_in_recovery()"     # f  (it is primary)
curl -s localhost:8080/                                                                   # db=ok host=db-replica
docker compose ps db-primary                                                              # not running (fenced)
```

## 2. A zone (web container) fails

Nothing to do: HAProxy health checks (1 s, fall 2) remove it, `retries 3` + `option redispatch`
resend in-flight requests. Two zones remain, which carry the peak (static stability).
Bring it back: `docker compose up -d`. Check: `for i in 1 2 3; do curl -s localhost:8080/; done` shows a, b, c.

## 3. Password rotation (no restart of the web tier)

```bash
NEW=$(openssl rand -hex 16)
docker compose exec -T db-primary psql -U postgres -c "ALTER ROLE app PASSWORD '$NEW'" \
  && printf '%s\n' "$NEW" > secrets/app_db_password.txt     # rewrite IN PLACE (same inode), not via an editor
docker compose restart writer                                # the writer only reads the password at start-up
./audit.sh
```
Replicator: also `ALTER SYSTEM SET primary_conninfo` on the replica + `pg_reload_conf()` (its password is stored there).

## 4. Security audit

`./audit.sh` — exit 0 = all PASS. Run it after every change to `compose*.yaml` and before every push.
