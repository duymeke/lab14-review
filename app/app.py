"""Narxoz Shop web server: one per zone.

Every request reads the DB address (config/db_host) and the password
(a secret file) again, so a failover or a password rotation is picked up
without a restart.
"""
import os
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import psycopg2

ZONE = os.environ.get("ZONE", "?")
HOST_FILE = os.environ.get("DB_HOST_FILE", "/config/db_host")
PASSWORD_FILE = os.environ.get("DB_PASSWORD_FILE", "/run/secrets/app_db_password")
DB_NAME = os.environ.get("DB_NAME", "app")


def read(path):
    with open(path) as f:
        return f.read().strip()


def check_db():
    host = read(HOST_FILE)
    try:
        conn = psycopg2.connect(host=host, dbname=DB_NAME, user="app",
                                password=read(PASSWORD_FILE), connect_timeout=2)
        try:
            with conn.cursor() as cur:
                cur.execute("SELECT count(*) FROM notes")
                rows = cur.fetchone()[0]
        finally:
            conn.close()
        return f"db=ok host={host} rows={rows}"
    except Exception as e:  # noqa: BLE001 - the page must say why
        reason = str(e).strip().splitlines()[0][:80] if str(e).strip() else type(e).__name__
        return f"db=DOWN host={host} ({reason})"


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/health":
            body = "ok\n"
        else:
            body = f"zone={ZONE} {check_db()} checked {time.strftime('%H:%M:%S')}\n"
        data = body.encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    print(f"zone {ZONE} listening on :8000", flush=True)
    ThreadingHTTPServer(("", 8000), Handler).serve_forever()
