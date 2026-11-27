# REVIEW — Narxoz Shop: available, secure, affordable

For: Head of IT · Variant: **Local** (Docker Compose "region") · Date: 2026-11-27

## 1. Architecture (as it is now)

```
                         ┌───────────────── one host = one "region" (accepted SPOF) ─────────────────┐
 users ─► :8080  lb (HAProxy, health check 1 s, retries 3 + redispatch)
                   ├──► web-a (zone a) ┐
                   ├──► web-b (zone b) ├─ non-root (uid 10001), read config/db_host + password file per request
                   └──► web-c (zone c) ┘
                                       └──► db-primary ──async streaming──► db-replica  (no published ports)
          writer (1 row/s) ────────────────┘        ▲                          ▲ pg_promote() by failover.sh
          backup (pg_dump -Fc / 2 min, keep 5) ─────┘ (follows config/db_host)
          failover.sh: 3 failed checks → fence old primary → promote replica → repoint config/db_host
          audit.sh: 13 security checks, exit 1 on any FAIL
```

## 2. Game-day table (expected vs measured)

| Drill | Expected | Measured | Evidence |
|---|---|---|---|
| T1 remove published port + root user (recreates db-primary, web-b) | short blip | **1 failed HTTP of 88, db=DOWN 7.8 s** (primary container recreated) | `evidence/task1-3-fix.txt` |
| T1 rotate `app` password (ALTER ROLE, then rewrite file in place) | 0 s | **0 failed, 0 db=DOWN of 164 requests** (gap between the two steps 141 ms); web tier needs no restart | `task1-4-rotation.txt` |
| T1 writer after rotation | keeps old session | old session kept writing; on reconnect **password authentication failed** until `restart writer` | `task1-4-rotation.txt` |
| T2 kill zone a, then zone b | 0 failed, answers from c | **0 failed of 108, 0 db=DOWN**; after both kills zone c served 62/62 | `task2-2-drill.txt` |
| T3 failover run 1 | RTO 4–6 s, RPO 0–1 rows | **RTO 3.4 s, RPO 0 rows**, 0 failed HTTP, 15 pages `db=DOWN` (~3.2 s) | `task3-run1.txt` |
| T3 failover run 2 | same | **RTO 3.5 s, RPO 0 rows**, 0 failed HTTP, 15 pages `db=DOWN` (~3.1 s) | `task3-run2.txt` |
| T4 `DELETE FROM notes` → restore from dump | RPO ≤ 120 rows, RTO 1–2 min | **RPO 96 rows, RTO 50.2 s**; first attempt used a dump taken *after* the DELETE (24 rows) – see finding | `task4-2…4-4` |

## 3. Security audit (Task 1)

Before (`evidence/task1-2-audit-before.txt`): **9 FAIL, exit 1** — port 5432 published on 0.0.0.0, password in web-b's environment, `.env` with the password, a silently merged `compose.override.yaml`, web-b running as root, all three secrets tracked in Git and in history.

After (`task1-6-audit-after.txt`, and on the final stack `task5-audit-final.txt`): **13 PASS, exit 0**.
All three passwords (app, replicator, postgres) were rotated because they were in Git; the old values were tested and rejected (`task1-5-after.txt`). The throwaway history was deleted (`rm -rf .git`) and never pushed.

## 4. Cost

| | $/month |
|---|---|
| Last month (bill) | **212.97** |
| Next month, today's architecture on AWS (3 AZ × 1 t3.micro, ALB, RDS Multi-AZ) | **≈ 100.47** |
| Difference | **−112.50 (−53 %)** while adding a third zone, a load balancer and Multi-AZ |

Three biggest savings: delete `loadtest-db` (−$129.94), delete idle NAT `nat-test` (−$33.75), delete the unattached 100 GB `old-db-disk` after a snapshot (−$10.00). Full line-by-line analysis: REPORT.md, Task 5.

## 5. Architecture decision records

### ADR-1: 3 zones × 1 server instead of 2 × 1 (or 2 × 2)
* **Decision:** 3 web servers, one per zone.
* **Alternatives:** 2 × 1 (cheapest, but loses 50 % capacity with a zone); 2 × 2 (statically stable, 4 servers).
* **Trade-off:** peak needs 2 servers; after losing any zone 3 × 1 leaves 2 (= 100 % of peak), 2 × 2 also leaves 2 but pays for 4. Static stability: nothing has to be launched during an AZ outage, when every other customer is launching in the same zones.
* **Cost:** +1 t3.micro + its public IPv4 + 1 ALB IP ≈ **+$15.5/month** vs 2 × 1 (t3.micro 7.59 + EBS 0.64 + 2 public IPv4 7.30); **−$8.2/month** vs 2 × 2 (one instance fewer, one ALB IP more).

### ADR-2: RDS Multi-AZ (synchronous) instead of an asynchronous replica + failover.sh
* **Decision:** on AWS use Multi-AZ; locally failover.sh with fencing.
* **Alternatives:** async read replica + self-written promotion (what we built locally); single-AZ + restore.
* **Trade-off:** Multi-AZ is synchronous (RPO 0 for committed data), automatic, the endpoint name stays the same; but it doubles instance + storage cost and does **not** protect from bad writes. Our async replica measured RPO 0 here only because lag was milliseconds; under load it can lose the last commits, and self-written promotion risks split brain without fencing.
* **Cost:** db.t3.micro single-AZ $15.44 → Multi-AZ **$30.88/month (+$15.44)**.

### ADR-3: Point-in-time backups (PITR) instead of / in addition to dumps every 2 minutes
* **Decision:** on AWS rely on automated backups with PITR (retention 7 days); keep logical dumps locally.
* **Alternatives:** pg_dump every 2 min (built here, RPO ≤ 2 min, measured 96 rows); nightly snapshots only (RPO up to 24 h).
* **Trade-off:** PITR gives an RPO of seconds to any moment in the window (restore to 1 minute before the DELETE), but the restore creates a **new instance** (10–20 min) and needs a repoint; dumps restore in seconds for a small DB but RPO = interval and they compete with production I/O. Our run also showed dumps can capture the broken state if they keep running after the incident – stop the backup job first and pick the dump *before* the incident time.
* **Cost:** backup storage up to the DB size is free; 7 days of a 20 GB DB ≈ $0; 30 days ≈ a few $/month (charged beyond the free amount at $0.095/GB-month).

### ADR-4: Web servers in public subnets behind the ALB, no NAT gateway
* **Decision:** no NAT; instances in public subnets, security group accepts 8080/80 only from the ALB SG; SSM Session Manager instead of SSH.
* **Alternatives:** private subnets + 1 NAT ($33/month) or 3 NATs (one per AZ, ~$99/month for HA).
* **Trade-off:** NAT gives no inbound path at all; we get the same effect with SGs, and pay public IPv4 ($3.65/IP/month) instead.
* **Cost:** saves $33.75 (1 NAT) – $98.55 (NAT per AZ) per month.

## 6. Risks we accept (from the SPOF table)

| Risk | Why we accept it |
|---|---|
| The whole "region" (one laptop / one AWS region) | Multi-region doubles cost and needs data replication across regions; a regional outage is rare and the shop is not life-critical. RTO = rebuild from Git + backups. |
| HAProxy is a single container locally | On AWS this becomes the ALB, which is managed and multi-AZ. Locally it is the one component with no copy. |
| Async replication can lose the last commits (local) | Measured 0 rows at our load; AWS uses synchronous Multi-AZ. |
| Logical dump RPO ≤ 2 min (local) | Accepted for the lab; on AWS PITR gives seconds. |
| `failover.sh` runs on the same host | It is not itself highly available; if it dies, failover is manual (RUNBOOK §1). On AWS RDS does it. |
| Terraform state / laptop | State would be in S3 + DynamoDB lock in production; the Learner Lab does not allow it. |
