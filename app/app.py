"""Student Records web application (two-tier AWS capstone).

- Reads DB credentials for the limited `student_app` user from AWS Secrets
  Manager (AWSCURRENT) using the EC2 instance IAM role. Never logs passwords.
- Uses a bounded psycopg2 ThreadedConnectionPool and parameterized SQL.
- Exposes GET /health (verifies DB connectivity with SELECT 1).
"""

import html
import json
import logging
import os
import signal
import sys
import threading
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import boto3
import psycopg2
from botocore.exceptions import ClientError
from psycopg2 import pool

APP_PORT = int(os.environ.get("APP_PORT", "8080"))
DB_SECRET_ID = os.environ["DB_SECRET_ID"]
AWS_REGION = os.environ["AWS_REGION"]
LOG_FILE = os.environ.get("LOG_FILE", "")
POOL_MIN_CONN = 1
POOL_MAX_CONN = 5


class JsonFormatter(logging.Formatter):
    def format(self, record: logging.LogRecord) -> str:
        return json.dumps({
            "ts": self.formatTime(record, "%Y-%m-%dT%H:%M:%SZ"),
            "level": record.levelname,
            "msg": record.getMessage(),
        })


def setup_logger() -> logging.Logger:
    log = logging.getLogger("student_records")
    log.setLevel(logging.INFO)
    fmt = JsonFormatter()
    sh = logging.StreamHandler(sys.stdout)
    sh.setFormatter(fmt)
    log.addHandler(sh)
    if LOG_FILE:
        fh = logging.FileHandler(LOG_FILE)
        fh.setFormatter(fmt)
        log.addHandler(fh)
    return log


logger = setup_logger()
_pool_lock = threading.Lock()
_db_pool = None


def load_database_config() -> dict:
    """Fetch limited student_app credentials from Secrets Manager (AWSCURRENT)."""
    client = boto3.client("secretsmanager", region_name=AWS_REGION)
    try:
        resp = client.get_secret_value(
            SecretId=DB_SECRET_ID,
            VersionStage="AWSCURRENT",
        )
    except ClientError as exc:
        code = exc.response.get("Error", {}).get("Code", "Unknown")
        raise RuntimeError(f"Secrets Manager error: {code}") from exc
    secret = json.loads(resp["SecretString"])
    return {
        "host": secret["host"],
        "port": int(secret["port"]),
        "dbname": secret["dbname"],
        "user": secret["username"],
        "password": secret["password"],
        "sslmode": "require",
        "connect_timeout": 3,
    }


def get_pool():
    global _db_pool
    if _db_pool is not None:
        return _db_pool
    with _pool_lock:
        if _db_pool is None:
            cfg = load_database_config()
            _db_pool = pool.ThreadedConnectionPool(POOL_MIN_CONN, POOL_MAX_CONN, **cfg)
            logger.info(
                "Initialized DB pool for user=%s host=%s:%s/%s (max=%d)",
                cfg["user"], cfg["host"], cfg["port"], cfg["dbname"], POOL_MAX_CONN,
            )
    return _db_pool


def reset_pool() -> None:
    global _db_pool
    with _pool_lock:
        if _db_pool is not None:
            try:
                _db_pool.closeall()
            except Exception:
                pass
            _db_pool = None


def run_query(sql: str, params=(), fetch: str = "none", commit: bool = False):
    db_pool = get_pool()
    conn = db_pool.getconn()
    broken = False
    try:
        with conn.cursor() as cur:
            cur.execute(sql, params)
            if fetch == "all":
                result = cur.fetchall()
            elif fetch == "one":
                result = cur.fetchone()
            else:
                result = None
            if commit:
                conn.commit()
            return result
    except psycopg2.OperationalError:
        broken = True
        reset_pool()
        raise
    except Exception:
        if not conn.closed:
            conn.rollback()
        raise
    finally:
        if not conn.closed and db_pool is _db_pool:
            try:
                db_pool.putconn(conn, close=broken)
            except Exception:
                pass


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt: str, *args) -> None:
        logger.info("%s %s", self.client_address[0], fmt % args)

    def _send(self, status: int, content_type: str, body: bytes) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        self.wfile.write(body)

    def _send_json(self, status: int, payload: dict) -> None:
        self._send(status, "application/json", json.dumps(payload).encode("utf-8"))

    def do_GET(self) -> None:
        path = urllib.parse.urlsplit(self.path).path
        if path == "/health":
            try:
                run_query("SELECT 1;", fetch="one")
                self._send_json(200, {"status": "ok", "db": "ok"})
            except Exception as exc:
                logger.error("Health check failed: %s", type(exc).__name__)
                self._send_json(503, {"status": "degraded", "db": "error"})
            return

        if path == "/api/students":
            try:
                rows = run_query(
                    "SELECT id, student_code, full_name, program, created_at "
                    "FROM students ORDER BY id DESC LIMIT 100;",
                    fetch="all",
                )
                items = [
                    {"id": r[0], "student_code": r[1], "full_name": r[2],
                     "program": r[3], "created_at": r[4].isoformat()}
                    for r in rows
                ]
                self._send_json(200, {"students": items})
            except Exception as exc:
                logger.error("GET /api/students failed: %s", type(exc).__name__)
                self._send_json(500, {"error": "database_unavailable"})
            return

        if path == "/":
            try:
                rows = run_query(
                    "SELECT student_code, full_name, program, created_at "
                    "FROM students ORDER BY id DESC LIMIT 50;",
                    fetch="all",
                )
                trs = "".join(
                    f"<tr><td>{html.escape(r[0])}</td><td>{html.escape(r[1])}</td>"
                    f"<td>{html.escape(r[2])}</td><td>{html.escape(str(r[3]))}</td></tr>"
                    for r in rows
                )
                page = (
                    "<!doctype html><html><head><title>Student Records</title></head>"
                    "<body><h1>Student Records</h1>"
                    "<form method='post' action='/students'>"
                    "<input name='student_code' placeholder='Code (e.g. S1001)' required> "
                    "<input name='full_name' placeholder='Full Name' required> "
                    "<input name='program' placeholder='Program' required> "
                    "<button type='submit'>Add</button></form><br>"
                    "<table border='1' cellpadding='6'>"
                    "<tr><th>Code</th><th>Name</th><th>Program</th><th>Created</th></tr>"
                    f"{trs}</table></body></html>"
                )
                self._send(200, "text/html; charset=utf-8", page.encode("utf-8"))
            except Exception as exc:
                logger.error("GET / failed: %s", type(exc).__name__)
                self._send_json(503, {"error": "database_unavailable"})
            return

        self._send_json(404, {"error": "not_found"})

    def do_POST(self) -> None:
        path = urllib.parse.urlsplit(self.path).path
        if path not in ("/api/students", "/students"):
            self._send_json(404, {"error": "not_found"})
            return

        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            self._send_json(400, {"error": "invalid_content_length"})
            return
        if length <= 0 or length > 4096:
            self._send_json(400, {"error": "invalid_content_length"})
            return
        raw = self.rfile.read(length).decode("utf-8")

        if path == "/api/students":
            try:
                data = json.loads(raw)
            except json.JSONDecodeError:
                self._send_json(400, {"error": "invalid_json"})
                return
            code = str(data.get("student_code", "")).strip()
            name = str(data.get("full_name", "")).strip()
            program = str(data.get("program", "")).strip()
        else:
            form = urllib.parse.parse_qs(raw)
            code = form.get("student_code", [""])[0].strip()
            name = form.get("full_name", [""])[0].strip()
            program = form.get("program", [""])[0].strip()

        if not (1 <= len(code) <= 32 and 1 <= len(name) <= 120 and 1 <= len(program) <= 120):
            self._send_json(400, {"error": "validation_failed"})
            return

        try:
            row = run_query(
                "INSERT INTO students (student_code, full_name, program) "
                "VALUES (%s, %s, %s) RETURNING id;",
                (code, name, program),
                fetch="one",
                commit=True,
            )
            if path == "/students":
                self.send_response(303)
                self.send_header("Location", "/")
                self.end_headers()
            else:
                self._send_json(201, {"id": row[0], "student_code": code})
        except psycopg2.IntegrityError:
            self._send_json(409, {"error": "duplicate_student_code"})
        except Exception as exc:
            logger.error("POST %s failed: %s", path, type(exc).__name__)
            self._send_json(500, {"error": "database_unavailable"})


def main() -> None:
    server = ThreadingHTTPServer(("0.0.0.0", APP_PORT), Handler)

    def _shutdown(signum, _frame):
        logger.info("Received signal %s; shutting down", signum)
        reset_pool()
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, _shutdown)
    signal.signal(signal.SIGINT, _shutdown)
    logger.info("Student Records listening on port %d", APP_PORT)
    server.serve_forever()


if __name__ == "__main__":
    main()
