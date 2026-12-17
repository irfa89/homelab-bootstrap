"""Work with the lake. Used by scripts/lake.sh and scripts/lake-drill.sh; addresses and keys come from the environment.

  lake.py sql "SELECT ..."   one read-only query; tables are lake.<schema>.<table>
  lake.py canary             add a row to lake.ops.canary (needs the writer key and Lakekeeper itself)
  lake.py state              every table: name, current version, rows (JSON)
  lake.py compare FILE       every table in FILE (a "state") must be readable here, at the same version, with the same rows
  lake.py locked             prove that this address and key can read but not change anything
"""
import json
import os
import sys
import urllib.error
import urllib.request

import duckdb

E = os.environ
CANARY = "lake.ops.canary"


def connect(read_only=True):
    con = duckdb.connect()
    con.execute("SET TimeZone='UTC'")
    for ext in ("httpfs", "avro", "iceberg"):
        con.execute(f"LOAD {ext}")
    con.execute(f"""CREATE SECRET garage (TYPE s3, KEY_ID '{E['S3_KEY']}', SECRET '{E['S3_SECRET']}',
        ENDPOINT '{E['S3_ENDPOINT']}', REGION 'garage', URL_STYLE 'path', USE_SSL false)""")
    con.execute(f"""ATTACH 'lake' AS lake (TYPE iceberg, ENDPOINT '{E['CATALOG_URL']}',
        AUTHORIZATION_TYPE 'none', ACCESS_DELEGATION_MODE 'none'{', READ_ONLY' if read_only else ''})""")
    return con


def tables(con):
    return [f'lake."{s}"."{t}"' for s, t in con.execute(
        "SELECT schema_name, table_name FROM duckdb_tables() WHERE database_name = 'lake' ORDER BY ALL").fetchall()]


def state():
    con = connect()
    out = {}
    for t in tables(con):
        snaps = con.execute(f"SELECT snapshot_id FROM iceberg_snapshots({t}) ORDER BY sequence_number DESC LIMIT 1").fetchall()
        if snaps:
            v = snaps[0][0]
            out[t] = {"version": v, "rows": con.execute(f"SELECT count(*) FROM {t} AT (VERSION => {v})").fetchone()[0]}
    return out


def compare(path):
    want = json.load(open(path))
    if not want:
        sys.exit("FAIL  no tables to compare")
    con, bad = connect(), 0
    here = set(tables(con))
    for t, w in want.items():
        try:
            if t not in here:
                raise RuntimeError("the table is missing")
            # Reads every column, so every data file is opened.
            rows = len(con.execute(f"SELECT * FROM {t} AT (VERSION => {w['version']})").fetchall())
            ok, note = rows == w["rows"], f"{rows} rows (want {w['rows']}) at version {w['version']}"
        except Exception as e:
            ok, note = False, str(e)[:300]
        print(f"{'OK  ' if ok else 'FAIL'}  {t}: {note}", flush=True)
        bad += not ok
    return 1 if bad else 0


def locked():
    """Each try must be refused by the door or by Garage, not by DuckDB's own READ_ONLY."""
    bad = 0

    def expect(label, ok):
        nonlocal bad
        print(f"{'OK  ' if ok else 'FAIL'}  {label}", flush=True)
        bad += not ok

    def http(method, path, body=None):
        base = E["CATALOG_URL"].removesuffix("/catalog")
        req = urllib.request.Request(base + path, method=method, data=body, headers={"Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=10) as r:
                return r.status
        except urllib.error.HTTPError as e:
            return e.code

    before = connect().execute(f"SELECT count(*) FROM {CANARY}").fetchone()[0]
    expect(f"reads {CANARY} ({before} rows)", before > 0)
    expect("the catalog answers a GET", http("GET", "/catalog/v1/config?warehouse=lake") == 200)
    for method in ("POST", "DELETE", "PUT", "PATCH"):
        expect(f"{method} is refused (403)", http(method, "/catalog/v1/lake/namespaces", b"{}" if method != "DELETE" else None) == 403)
    for path in ("/management/v1/warehouse", "/catalog/../management/v1/warehouse", "/catalog/%2e%2e/management/v1/warehouse"):
        expect(f"{path} is refused (403)", http("GET", path) == 403)
    for label, sql in (("DROP TABLE", f"DROP TABLE {CANARY}"), ("DELETE", f"DELETE FROM {CANARY}"),
                       ("writing a file with the reader key", "COPY (SELECT 1 AS a) TO 's3://lake/locked-test.parquet'")):
        try:
            connect(read_only=False).execute(sql)
            expect(f"{label} is refused", False)
        except Exception as e:
            expect(f"{label} is refused", "403" in str(e) or "Forbidden" in str(e) or "AccessDenied" in str(e))
    expect("nothing changed", connect().execute(f"SELECT count(*) FROM {CANARY}").fetchone()[0] == before)
    return 1 if bad else 0


def canary():
    con = connect(read_only=False)
    con.execute("CREATE SCHEMA IF NOT EXISTS lake.ops")
    con.execute(f"CREATE TABLE IF NOT EXISTS {CANARY} (written_at TIMESTAMP, note VARCHAR)")
    con.execute(f"INSERT INTO {CANARY} VALUES (now()::TIMESTAMP, ?)", [sys.argv[2] if len(sys.argv) > 2 else "by hand"])
    print(f"{CANARY}: {con.execute(f'SELECT count(*) FROM {CANARY}').fetchone()[0]} rows")


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "sql" and len(sys.argv) == 3:
        connect().sql(sys.argv[2]).show(max_rows=100)
    elif cmd == "canary":
        canary()
    elif cmd == "state":
        print(json.dumps(state(), indent=2))
    elif cmd == "compare" and len(sys.argv) == 3:
        sys.exit(compare(sys.argv[2]))
    elif cmd == "locked":
        sys.exit(locked())
    else:
        sys.exit(__doc__)
