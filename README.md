# lab14-review

Lab Work 14 — High Availability, Security and Cost Optimization (Local variant: Docker Compose "region").

```bash
./init-secrets.sh                                           # secrets/*.txt, never committed
docker compose down -v && echo db-primary > config/db_host && docker compose up -d --build
./watch.sh http://localhost:8080/                           # what users see
./audit.sh                                                  # security audit, exit 0 = all PASS
./failover.sh                                               # automatic DB failover (keep running)
./drill-failover.sh 1                                       # one measured failover game day
```

* `REPORT.md` — every task: incident, evidence, changes, tables, Explain answers
* `REVIEW.md` — one document for the head of IT
* `RUNBOOK.md` — what to do when something fails
* `evidence/` — command output of every step
