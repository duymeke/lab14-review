"""Writer: inserts one row per second and logs every committed id.

The log is the ground truth for RPO: an id printed as "written" was
committed on the server the writer was connected to.

Note: the password is read ONCE, at start-up (like most real apps).
The DB address is read on every reconnect.
"""
import os
import time
from datetime import datetime

import psycopg2

HOST_FILE = os.environ.get("DB_HOST_FILE", "/config/db_host")
PASSWORD_FILE = os.environ.get("DB_PASSWORD_FILE", "/run/secrets/app_db_password")
DB_NAME = os.environ.get("DB_NAME", "app")
INTERVAL = float(os.environ.get("WRITE_INTERVAL", "1"))


def now():
    return datetime.now().strftime("%H:%M:%S.%f")[:12]


def read(path):
    with open(path) as f:
        return f.read().strip()


PASSWORD = read(PASSWORD_FILE)
print(f"{now()} writer started (password read once)", flush=True)

conn = None
while True:
    try:
        if conn is None:
            host = read(HOST_FILE)
            conn = psycopg2.connect(host=host, dbname=DB_NAME, user="app",
                                    password=PASSWORD, connect_timeout=2)
            conn.autocommit = True
            print(f"{now()} connected to {host}", flush=True)
        with conn.cursor() as cur:
            cur.execute("INSERT INTO notes(body) VALUES (%s) RETURNING id",
                        (f"note {time.time():.3f}",))
            print(f"{now()} written id={cur.fetchone()[0]}", flush=True)
    except Exception as e:  # noqa: BLE001
        msg = str(e).strip().splitlines()[0][:100] if str(e).strip() else type(e).__name__
        print(f"{now()} write FAILED: {msg}", flush=True)
        try:
            if conn is not None:
                conn.close()
        except Exception:  # noqa: BLE001
            pass
        conn = None
    time.sleep(INTERVAL)
