# Lab Work 14 — High Availability, Security and Cost Optimization

**Variant:** Local Alternative (Docker Compose "region": HAProxy, three app zones, PostgreSQL primary + streaming replica, secrets as files).
**Repository:** `lab14-review` · All command output is in `evidence/` (one file per step; raw logs in `evidence/raw/`).

> Times: host commands are in local time (UTC+5); timestamps printed *inside* containers (page `checked …`, writer, backup) are UTC. A page `checked 10:57:33` = host `15:57:33`.

Files: `compose.yaml`, `haproxy.cfg`, `app/` (web + writer), `db/` (init, replica entrypoint, backup), `audit.sh`, `failover.sh`, `drill-failover.sh`, `watch.sh`, `init-secrets.sh`, `RUNBOOK.md`, `REVIEW.md`.

Start from scratch:
```bash
./init-secrets.sh                                   # creates secrets/*.txt (git-ignored)
docker compose down -v && echo db-primary > config/db_host && docker compose up -d --build
./watch.sh http://localhost:8080/
```

---

## Task 1 — The Audit Nobody Passed

**Incident.** The "previous engineer's" `compose.override.yaml` (merged automatically by Compose) plus `.env` and a commit with `git add -f secrets/` were applied exactly as in the handout (`evidence/task1-0-legacy-applied.txt`).

### Findings, each proven with a command (`evidence/task1-1-findings.txt`)

| # | Audit finding | Proof (command → output) | Fix | Remove enough, or rotate? |
|---|---|---|---|---|
| F1 | DB reachable from untrusted networks | `docker compose ps` → `db-primary 0.0.0.0:5432->5432/tcp`; `docker inspect … PortBindings` → `{"5432/tcp":[{"HostIp":"","HostPort":"5432"}]}`; `psql -h 127.0.0.1 -U app` from the host → `app\|5432\|72` (login worked) | delete the `ports:` (override removed) | Removing is enough **for the port**, but the password that was usable through it was also leaked (F4) → rotated |
| F2 | Credentials in plain text: env var | `docker inspect … .Config.Env` → `/lab14ha-web-b-1 "DB_PASSWORD=00c9…"` | remove `DB_PASSWORD` from the environment; app reads `/run/secrets/app_db_password` | **Rotate**: anyone with `docker inspect`/`/proc/*/environ`, crash dumps, logs saw it |
| F3 | Admin access open: container as root | `docker compose exec web-b id -u` → `0` (web-a, writer → `10001`); as root it could write into `/app` (`touch /app/pwned` succeeded) | remove `user: root` (image runs as uid 10001) | Removing is enough (no secret involved) |
| F4 | Credentials in Git | `git ls-files -- secrets .env` → 3 secret files; `git log --all --oneline -- .env secrets/` → `0d0437c working config`; `git show HEAD:secrets/app_db_password.txt` → the password | `rm -rf .git`, fresh repo with `.gitignore` before the first commit | **Rotate all three** (app, replicator, postgres) |
| F5 | Credentials in plain text: `.env` | `ls -l .env` → `-rw-r--r--` world-readable; contains `APP_DB_PASSWORD=00c9…` | delete `.env` | **Rotate** (same value as F2/F4) |
| F6 | Hidden config: the override | `ls compose*.yaml` → `compose.override.yaml`; `docker compose config` shows `db-primary ports: 5432` and `web-b user: root` that are *not* in `compose.yaml` | delete it, add it to `.gitignore`, `audit.sh` fails if it exists | n/a |
| — | Instance metadata (IMDSv1) | No equivalent in the Compose region (AWS-only finding) | — | — |

(`.env` itself was *not* committed: the existing `.gitignore` caught it. The secrets were committed only because of `git add -f`, which bypasses `.gitignore`.)

### `audit.sh`

13 checks: no published DB ports (primary, replica), nothing on host port 5432, no `PASSWORD=` in any container environment, no `.env` with a password, no `compose.override.yaml`, every `web-*` and the writer run as uid 10001, nothing under `secrets/`/`.env` tracked, never in `git log --all`, and `secrets/ backups/ .env` are git-ignored.

* Before the fix: **9 FAIL, exit 1** (`evidence/task1-2-audit-before.txt`)
* After the fix: **all PASS, exit 0** (`evidence/task1-6-audit-after.txt`; and on the final stack with web-c and backup: `task5-audit-final.txt`)

### Removing the legacy changes — what users saw (`evidence/task1-3-fix.txt`)

`rm compose.override.yaml .env && docker compose up -d` recreates **db-primary** and web-b: **1 failed HTTP request of 88, `db=DOWN` for 7.8 s** (15:54:14.4 – 15:54:22.2) while the primary container was replaced. Lesson: even a security fix needs a maintenance window (or a failover to the replica first).

### Password rotation without downtime (`evidence/task1-4-rotation.txt`)

```bash
NEW=$(openssl rand -hex 16)
psql -c "ALTER ROLE app PASSWORD '$NEW'" && printf '%s\n' "$NEW" > secrets/app_db_password.txt
```
* The file was rewritten **in place** (same inode 984294); `md5sum` inside web-a equals the host file at once.
* `watch.sh` at 0.1 s: **164 requests, 0 failed, 0 `db=DOWN`**. The two steps were 141 ms apart; a request falling in that window would show `db=DOWN` once. The app reads the password **on every request → no restart**.
* **The writer** read the password once at start-up: its open session kept writing (`written id=167, 168`), but after a forced reconnect (`pg_terminate_backend`, = any DB restart or failover) it failed with `FATAL: password authentication failed` until `docker compose restart writer`. A rotation that "worked" would have broken the writer at the next failover.
* **replicator**: its password is also stored on the replica in `primary_conninfo` (`password=7922…`) → `ALTER ROLE replicator …` on the primary + `ALTER SYSTEM SET primary_conninfo = …` + `pg_reload_conf()` on the replica; `pg_stat_replication` → `db-replica|streaming|async`.
* **postgres**: `ALTER ROLE postgres …` + file rewrite; login with the new value ok.
* Old values taken from the leaked commit: all three → `FATAL: password authentication failed` (`task1-5-after.txt`). Then `rm -rf .git`; the new repository was started with `.gitignore` = `secrets/ backups/ .env compose.override.yaml`.

**How I checked that no secret is in the repository:** `git ls-files | grep -E '^(secrets/|\.env)'` → nothing; `grep -rE '[0-9a-f]{32}' evidence/` → nothing; for each `secrets/*.txt`, `grep -rl "$(cat file)" --exclude-dir=secrets .` → nothing. Evidence files show only the first 4 characters of the old (rotated) passwords.

### Explain

* **Was 0.0.0.0/0 on 5432 exploitable (AWS: no internet route, `publicly_accessible=false`)?** Not directly from the internet — there is no route and no public IP. But it allows *every* address that can route to the DB: any instance in the VPC, peered VPCs, VPN users, a compromised web server or any future resource placed in that subnet. The rule is a latent hole: one change (a public IP, an IGW route, a peering) turns it into a real one, and an auditor can't see the "only because" conditions. Least privilege = allow 5432 only from the web SG. Locally the published port *was* exploitable: `0.0.0.0:5432` is reachable from every network the laptop is on (café Wi-Fi), and I logged in from the host.
* **Least privilege instead of `dbadmin`:** the master user can `DROP DATABASE`, create roles, read every table, change `pg_hba`/parameters, disable logging, and grant itself anything. A least-privilege setup: a `shop_app` role that owns nothing, with `CONNECT` on the DB and `SELECT/INSERT/UPDATE` on the app tables only (no `DELETE` on `notes` if not needed, no DDL); a separate `migrator` role for schema changes used only by deployments; the master password kept in Secrets Manager/SSM SecureString and used by nobody day-to-day. With the app password an attacker can read/modify app data; with the master password they own the whole instance, can delete it all and cover the tracks. Locally the app already uses `app` (table owner, no superuser) — still more than needed (an owner can `DROP TABLE`).
* **Why deleting `.env` from the latest commit is not enough:** Git keeps every version: `git log --all -- .env` and `git show <old>:.env` still return it; every clone, fork, CI cache and backup has it; after a push GitHub and its forks keep it. Rewriting history (`git filter-repo`) helps against *future* readers only — the secret must be treated as leaked and rotated.

---

## Task 2 — The Zone Outage at Registration

### SPOF table

| Component | Copies | What happens when it fails | Fixed here / accepted |
|---|---|---|---|
| Load balancer (HAProxy) | **1** | Whole shop down | **Accepted locally** (one host); on AWS it is the ALB — managed, nodes in every AZ |
| Web servers | 3 (zones a, b, c) | Health check (1 s, fall 2) removes it; retries + redispatch hide in-flight errors | **Fixed**: 3 × 1, losing any zone leaves 2 = peak |
| Writer | 1 | Rows stop being written; restarts by policy | Accepted (stateless, `restart: unless-stopped`) |
| Database primary | 1 + async replica | `failover.sh` promotes the replica in ~3.5 s | **Fixed** (Task 3); AWS: Multi-AZ |
| Database data (bad write) | dumps every 2 min, 5 kept | Replica copies the damage; restore from dump | **Fixed** (Task 4); RPO ≤ 2 min accepted |
| DB address (`config/db_host`) | 1 file | If wrong/missing, every page `db=DOWN` | Accepted: it is a file in the repo, one command to fix; AWS: SSM parameter (regional, highly available) or the RDS endpoint DNS |
| `failover.sh` | 1 process | No automatic failover → RUNBOOK manual steps | Accepted; on AWS RDS does it |
| Secrets files | 1 copy on the host | Lost → rotate and recreate (`init-secrets.sh` + ALTER ROLE) | Accepted |
| The laptop (= Terraform state on AWS) | **1** | Everything is gone, including backups in `backups/` | **Accepted for the lab**; production: backups off-host (S3), state in S3 + lock |
| The region | 1 | Shop down | **Accepted**: multi-region costs more than the shop's downtime |

### Third zone

`web-c` (`ZONE: c`) added to `compose.yaml` and `server web-c web-c:8000 check` to the HAProxy backend; `curl` ×6 → `zone=a, b, c, a, b, c` (`evidence/task2-1-web-c.txt`).

### Drill (`evidence/task2-2-drill.txt`)

| | Expected | Measured |
|---|---|---|
| kill web-a at 15:56:53, kill web-b at 15:57:01 | 0 failed, 0 db=DOWN, answers from b+c then c | **108 requests, 0 failed, 0 db=DOWN, 0 s outage**. Before: a 8 / b 8 / c 7; after kill a: b 11 / c 12; after kill b: c 62 |

The **one component without a copy**: the HAProxy container `lb` (and, really, the Docker host itself). AWS would use an **Application Load Balancer** (one node per AZ, managed) — and, for the host, separate AZs.

### Explain

* **Capacity after losing a zone:** 2 AZ × 1 → 1 of 2 servers = **50 %** of peak (the 120 % CPU incident). 3 AZ × 1 → 2 of 3 = **67 %** of the fleet, and exactly the 2 servers the peak needs = 100 % of required capacity. That's why 3 × 1 satisfies the rule with 3 servers while 2 AZs need 2 × 2 = 4.
* **What static stability buys:** during a real AZ outage the control plane (EC2 launch API, ASG) is overloaded and the remaining AZs run short of capacity because every customer tries to launch there at once; launches are slow or fail with `InsufficientInstanceCapacity`. A statically stable fleet already has the needed servers running, so it doesn't depend on any launch succeeding — the data plane (ALB health checks) just stops sending traffic to the dead zone.
* **Extra cost:** +1 t3.micro $7.59 + 8 GB EBS $0.64 + public IPv4 of the instance $3.65 + one more ALB IP $3.65 ≈ **+$15.53/month** vs 2 × 1. Compared to the alternative that also meets the rule (2 × 2) it is **$8.23/month cheaper**.
* (AWS part, not run) After `-var az_down=<az>` the ASG may still launch an instance because the desired capacity (3) is higher than the healthy count: it tries to rebalance into the remaining AZs. It's not a problem — 2 are already serving; the launch is extra headroom, and when the AZ returns, AZ rebalancing moves it back.

---

## Task 3 — The Failover Only Aidar Knows

`failover.sh`: `pg_isready -h db-primary` every second from the replica; after 3 failures: **fence** the old primary (`kill` + `stop`, so it can't come back as a second primary), `pg_promote(wait => true)`, rewrite `config/db_host`, wait for the first `db=ok` through the load balancer, timestamp after every step. `drill-failover.sh N` runs one complete measured game day (reset, 25 s of writes, kill the primary, compute RTO/RPO).

**Expected (written before):** RTO 4–6 s, RPO 0–1 rows, users: a few seconds of `db=DOWN`, 0 failed HTTP.

| Run | Primary killed | Detected (3/3) | Fenced | Promoted | Repointed | First `db=ok` | **RTO** | **RPO** (reported "written" but missing) | Users (watch.sh, 0.2 s) |
|---|---|---|---|---|---|---|---|---|---|
| 1 | 15:58:54.076 | 15:58:56.943 | 57.123 | 57.360 | 57.363 | 15:58:57.499 | **3.4 s** | **0 rows** (63 reported, 63 in new primary) | 182 req, **0 failed**, 15 × `db=DOWN` (54.27–57.28) |
| 2 | 16:00:23.774 | 16:00:26.737 | 26.898 | 27.140 | 27.144 | 16:00:27.275 | **3.5 s** | **0 rows** (62 / 62) | 178 req, **0 failed**, 15 × `db=DOWN` (24.00–27.06) |

* ~85 % of the RTO is detection (3 checks × ~1.1 s); promote + repoint take ~0.4 s. The 47-minute human RTO became 3.5 s.
* Writer: `write FAILED` for ~3 s, then `connected to db-replica` and continues. Ids jump (e.g. 30 → 35) — that is the sequence cache WAL-logged ahead (32 values), **not** lost rows; RPO is counted by comparing every id the writer printed as committed with the ids in the new primary (`comm -23`).
* `RUNBOOK.md`: what is automatic, what a human must still do (find the cause, rebuild the old primary as a replica of the new one — never just start it, restart `failover.sh`), and how to check.

### Explain

* **Sync vs async:** RDS Multi-AZ replicates synchronously — a commit returns only after the standby has the WAL, so committed data is not lost (RPO 0). Our streaming replica is **asynchronous**: the primary confirms the commit before the replica receives it, so it can lose every transaction committed in the last replication lag — usually milliseconds (we measured 0 rows), but seconds or more under heavy write load or a slow network. Our writer would have reported those as "written" while they are gone.
* **Network blip → split brain:** if `pg_isready` fails because of a blip while the old primary is alive, the replica gets promoted and the old primary keeps accepting writes from clients that still point at it (and, after the blip, from anything with a cached address). Two primaries diverge; rows written to the old one are lost or have to be merged by hand. **Fencing** = make the old primary unable to accept writes *before* promoting: STONITH (kill/stop the container/instance — what `failover.sh` does), revoke its network access, or a lease/quorum: only promote when a majority of independent witnesses (Patroni + etcd, ≥3 voters) agree the primary is gone; the old primary demotes itself when it loses the lease. Also: more than 3 checks or checks from 2 places to avoid reacting to one blip.
* **Why the AWS endpoint stays the same and what the app must still do:** the RDS endpoint is a DNS CNAME; on failover AWS repoints it to the standby (TTL 5 s). The app must drop its broken connections and **reconnect** (connection pools must validate / retry), not cache the resolved IP (JVM DNS cache!), retry the failed transaction (idempotently), and re-read credentials if they were rotated. Our writer shows exactly this: it only recovered because it reconnects and re-reads `db_host`.

---

## Task 4 — The Backup Nobody Has Restored

`backup` service: `pg_dump -Fc` of the **current** primary (reads `config/db_host`) every 120 s into `backups/`, keeps the newest 5 (`ls -1t | tail -n +6 | xargs rm`). Writer ran from 11:01:27 to 11:13:03 UTC (11.5 min, 696 rows). Backup log: dumps at 11:01:27, 03:27, … 11:11:27; after the 6th the oldest was removed (5 kept).

**Expected:** RPO = rows since the newest dump before the DELETE (≤ 120), RTO 1–2 min.

`DELETE FROM notes;` at **11:13:03.473 UTC** → `DELETE 696`; the replica had 1 row a moment later (the writer's next insert): **the replica copied the delete**.

| Attempt | Restore point | Rows before DELETE | Rows after restore | Rows lost | DELETE → users see the data again |
|---|---|---|---|---|---|
| 1 (newest dump) | dump 11:13:27 — **taken 24 s after the DELETE** | 696 | 24 (only post-DELETE rows) | 696 | — wrong dump (finding) |
| 2 (dump before the incident) | dump **11:11:27** | 696 | **600** (ids 1–600) | **96** (ids 601–696) | **50.2 s** |

Then the 42 rows written *after* the DELETE (ids 697–738, kept in the renamed old database) were copied back and the sequence moved past them (`setval`), so in the end only the 96 rows from 11:11:27–11:13:03 are lost (`evidence/task4-4-merge.txt`).

### Findings
1. **The newest backup was already the broken one.** I stopped the backup service 20 s after the DELETE, but `bash` as PID 1 ignores SIGTERM, so `docker compose stop` waited 10 s and the loop took one more dump at 11:13:27. Fix: `trap … TERM` + `sleep & wait` in `db/backup.sh` → `stop` takes 0.2 s instead of ~10 s. Runbook: stop backups first, then choose the dump by **time** (`< incident time`), not "the newest".
2. **The handout's `pg_restore --no-owner` breaks the app:** the restored table belongs to `postgres` and the app gets `ERROR: permission denied for table notes` (`evidence/task4-1-no-owner.txt`). I restore without `--no-owner` (role `app` exists in the cluster).
3. **Monitoring said "healthy" the whole time:** `watch.sh` showed 144 requests, 0 failed, 0 `db=DOWN` while `rows=0` was being served. Availability checks don't detect data loss.

**Repoint choice:** restore into `app_restored`, then terminate sessions and `ALTER DATABASE app RENAME TO app_after_delete; ALTER DATABASE app_restored RENAME TO app`. Chosen over `DROP DATABASE app` because it keeps the damaged database as evidence and keeps the rows written *after* the DELETE, which I merged back; the switch itself is a sub-second rename, and the app reconnects on the next request (no config change).

### Explain
* **Why Multi-AZ didn't help:** Multi-AZ / replication protects against losing a *server*, not against a *bad write*: the `DELETE` is a valid committed transaction and is copied to the standby in milliseconds. Only a copy from the past (backup/PITR) helps.
* **What decides the RPO:** PITR (AWS): automated snapshot + continuously archived WAL (uploaded every ~5 min; `LatestRestorableTime` is usually ≤ 5 min behind) → you can restore to any second up to that point, e.g. 1 minute before the DELETE: RPO ≈ the 1 minute you choose plus anything after the restore time. Dumps every 2 min: RPO = time since the last good dump (0–120 s, measured 96 s = 96 rows) — plus the trap above if a dump runs after the incident.
* **Longest step / how to shorten:** in my run the 50 s were mostly *noticing and deciding* (20 s simulated "time to notice", choosing the right dump after the first wrong restore); `pg_restore` of 600 rows and the rename took < 1 s. To shorten: an alert on a sudden drop of `count(*)`/deleted tuples, a scripted restore (`restore.sh <time>`) that picks the dump by time, and practice. On AWS the longest step is creating the new instance (10–20 min): keep the DB small, use a restore runbook script, and repoint via SSM so no deploy is needed.
* **`backup_retention_days` 7/14/30:** how far back you can go (PITR window, how long an unnoticed corruption can be repaired). Backup storage up to the size of the provisioned storage is free; beyond that $0.095/GB-month. With a small, slowly changing DB, 7 days is usually inside the free amount; 30 days with many changes adds a few dollars a month (bill line 8: 30 GB beyond free = $2.85).

---

## Task 5 — The Bill and the Review

### Line by line (us-east-1 list prices)

| # | Line | Last month | Decision | Next month | Reason |
|---|---|---|---|---|---|
| 1 | EC2 t3.micro shop-web | 7.59 | **Replace** by the 3-AZ fleet (3 × t3.micro in an ASG) | 22.77 | Task 2 rule: lose any zone, keep 2 |
| 2 | EBS gp2 8 GB (shop-web) | 0.80 | **Replace** gp2 → gp3, 3 × 8 GB | 1.92 | gp3 $0.08 vs gp2 $0.10/GB, same or better IOPS |
| 3 | EBS gp2 100 GB "old-db-disk", unattached | 10.00 | **Delete** (snapshot first if anyone needs it) | 0.00 | Pays for nothing; a snapshot of used blocks only is cheaper |
| 4 | Public IPv4: shop-web + unattached EIP | 7.30 | **Delete** the unattached EIP; 3 instance IPs + 3 ALB IPs remain | 21.90 | $0.005/h per public IPv4 since 2024, attached or not |
| 5 | NAT gateway "nat-test", nothing behind it | 33.75 | **Delete** | 0.00 | $0.045/h + $0.045/GB for an empty subnet (ADR-4) |
| 6 | RDS db.m5.large "loadtest-db" | 129.94 | **Delete** (final snapshot) | 0.00 | Load test is over; create it again for the next one and delete the same day |
| 7 | RDS db.t3.micro "shop-db" + 20 GB | 15.44 | **Resize to Multi-AZ** | 30.88 | Task 3: automatic failover, RPO 0 |
| 8 | RDS backup storage beyond free | 2.85 | **Reduce**: delete loadtest snapshots, retention 7 days | 0.00 | Shop backups (20 GB DB, 7 days) fit in the free amount |
| 9 | CloudWatch Logs 10 GB in / 10 GB stored | 5.30 | **Keep, trim**: retention 14 days, no debug logs | 2.65 | $0.50/GB ingested is the real cost |
| — | ALB (new) | — | **Add** | 19.35 | $16.43 hours + ~0.5 LCU $2.92 |
| — | Cross-AZ traffic web ↔ RDS (new) | — | | ~1.00 | $0.01/GB each way |
| — | SSM Parameter Store (Standard, SecureString with AWS key) | — | | 0.00 | Free tier for standard parameters |
| | **Total** | **212.97** | | **≈ 100.47** | |

**Hidden costs from the lecture:** unattached EBS volume (3), unattached Elastic IP / public IPv4 charges (4), an idle NAT gateway (5), a forgotten oversized test database (6), backup storage beyond the free amount (8), log ingestion (9). New hidden costs in the new architecture: ALB public IPs (3 × $3.65) and cross-AZ traffic.

### This Compose region, built on AWS

| Container | AWS service |
|---|---|
| `lb` (HAProxy) | Application Load Balancer (multi-AZ, managed) |
| `web-a/b/c` | EC2 t3.micro in an Auto Scaling group across 3 AZs (or ECS Fargate tasks) |
| `writer` | part of the app / an ECS task or a Lambda on a schedule |
| `db-primary` + `db-replica` + `failover.sh` | RDS PostgreSQL **Multi-AZ** (synchronous standby, automatic failover) |
| `backup` + `backups/` | RDS automated backups + PITR (and AWS Backup for copies to another region) |
| `secrets/*.txt` | SSM Parameter Store SecureString (or Secrets Manager, $0.40/secret) |
| `config/db_host` | SSM parameter `/<prefix>/db/host` / the RDS endpoint DNS name |
| `watch.sh` | CloudWatch Synthetics canary / ALB + RDS CloudWatch alarms |
| `audit.sh` | AWS Config rules, Security Hub (not in the Learner Lab), the AWS `audit.sh` |
| laptop / Docker host | the region and its 3 AZs; Terraform state in S3 + DynamoDB lock |

(AWS-only requirements — tagging proof, `schedule.tf`, Pricing Calculator link — belong to the AWS variant and were not done. Note for production: the shop must not be scheduled off at night; a schedule belongs to dev/test copies — e.g. off 20:00–08:00 and weekends saves 128 of 168 h/week = 76 % of their instance-hours.)

### Explain
* **More available *and* more expensive:** 3 AZs × 1 (+$15.5), RDS Multi-AZ (+$15.44), the ALB (+$19.35 incl. LCU), its public IPs, backup retention.
* **Cheaper *and* safer:** deleting the unattached disk (a forgotten copy of old data is a leak risk), releasing the unattached EIP, deleting the idle NAT and the forgotten `loadtest-db` (smaller attack surface, nothing un-patched), removing the published DB port / 0.0.0.0/0 rules (free), SSM instead of SSH (no port 22, no keys), shorter log retention.
* **Budget cut to $40/month:** first give up the third AZ and the ALB (single t3.micro + Elastic IP, ≈ $12) and Multi-AZ (single-AZ RDS $15.44) — accept minutes-to-hours of downtime in a zone outage and a ~10-min restore instead of a 1-min failover: total ≈ $30. **Never give up:** automated backups/PITR that are actually test-restored (data loss is permanent, downtime is not), the security fixes from Task 1 (they cost $0), and monitoring/alerts. 

`REVIEW.md` is the one document for the head of IT (diagram, game-day table, audit before/after, cost, 4 ADRs, accepted risks).

---

## Problems I ran into and how I solved them

1. **Removing a published port recreates the database container** → 7.8 s of `db=DOWN`. Do such fixes in a maintenance window or after a failover.
2. **The writer kept working after the rotation only because its session was old**; it broke on the first reconnect. Fixed by restarting it; better: re-read the password on every reconnect.
3. **Replicator rotation:** the password is copied into the replica's `primary_conninfo` by `pg_basebackup -R`; updated with `ALTER SYSTEM` + reload.
4. **HAProxy and killed containers:** a killed container's DNS name disappears; `resolvers docker` + `init-addr last,libc,none` keep HAProxy starting and re-resolving instead of failing.
5. **The newest dump was post-DELETE** (bash PID 1 ignores SIGTERM) — fixed with a trap; restore by time.
6. **`pg_restore --no-owner` → permission denied** for the app — restored without it.
7. **Sequence after restore** was back at 600 while rows up to 738 existed elsewhere → `setval` before merging.
8. **Container clocks are UTC, host is UTC+5** — all tables say which clock is used.

## Cleanup

```bash
docker compose down -v
docker image rm lab14ha-web
rm -f compose.override.yaml .env
docker ps -a --filter name=lab14ha      # nothing left
```
