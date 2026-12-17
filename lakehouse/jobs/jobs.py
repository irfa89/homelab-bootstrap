"""The lakehouse's nightly jobs. Airflow runs each one in its own pod (DAG lake_nightly, lake_cleanup).

  jobs.py export  DAY    Prometheus -> bronze.metrics_5m          (DAY = a local calendar day, 2026-12-17)
  jobs.py dbt     DAY    bronze -> silver -> gold, with tests
  jobs.py publish DAY    gold -> small copies in Postgres, then the heartbeat to Uptime Kuma
  jobs.py cleanup        all tables: forget versions older than 7 days and delete files nothing uses

Every job can run twice for the same day: the day is replaced, never added again.
"""
import json
import math
import os
import re
import socket
import sys
import time
import urllib.parse
import urllib.request
from datetime import date, datetime, timedelta, timezone
from zoneinfo import ZoneInfo

E = os.environ
TZ = ZoneInfo(E.get("LAB_TZ", "America/New_York"))
STEP = 300
HERE = os.path.dirname(os.path.abspath(__file__))

# name: (PromQL, what a row is about, must there be data?). 5-minute averages, or the value at that moment.
NODE = 'job="node-exporter"'
METRICS = {
    "up": (f"avg by (instance) (avg_over_time(up{{{NODE}}}[5m]))", "host", True),
    "cpu_pct": (f'100 * (1 - avg by (instance) (rate(node_cpu_seconds_total{{{NODE}, mode="idle"}}[5m])))', "host", True),
    "mem_pct": (f"100 * (1 - node_memory_MemAvailable_bytes{{{NODE}}} / node_memory_MemTotal_bytes{{{NODE}}})", "host", True),
    "disk_pct": (f'100 * (1 - max by (instance) (node_filesystem_avail_bytes{{{NODE}, mountpoint="/"}}'
                 f' / node_filesystem_size_bytes{{{NODE}, mountpoint="/"}}))', "host", True),
    "backup_disk_pct": (f'100 * (1 - max by (instance) (node_filesystem_avail_bytes{{{NODE}, mountpoint="/srv/backups"}}'
                        f' / node_filesystem_size_bytes{{{NODE}, mountpoint="/srv/backups"}}))', "host", False),
    # The hottest sensor of the machine. Readings outside 1-119 are broken sensors, not temperatures.
    "temp_max_c": (f"max by (instance) ((node_hwmon_temp_celsius{{{NODE}}} > 0 < 120)"
                   f" or (node_thermal_zone_temp{{{NODE}}} > 0 < 120))", "host", False),
    "mem_mb": ('sum by (namespace, pod) (container_memory_working_set_bytes'
               '{job="kubelet", container!="", container!="POD"}) / 1048576', "app", True),
    # 5m30s = one scrape more than the step, so a restart between two windows is counted once, not missed.
    "restarts": ('sum by (namespace, pod) (changes(kube_pod_container_status_restarts_total'
                 '{job="kube-state-metrics"}[330s])) > 0', "app", False),
}


def log(*a):
    print(*a, flush=True)


def wait_for(*addresses, seconds=90):
    """NetworkPolicy rules learn a new pod's IP a moment after it starts, so the first connections can be refused."""
    for address in addresses:
        host, port = address.rsplit(":", 1)
        end = time.time() + seconds
        while True:
            try:
                socket.create_connection((host, int(port)), timeout=5).close()
                break
            except OSError as e:
                if time.time() > end:
                    sys.exit(f"{address} can't be reached: {e}")
                time.sleep(2)


def day_bounds(day):
    """Start and end of a local day, as UTC. 23 or 25 hours long when the clocks change."""
    d = date.fromisoformat(day)
    start = datetime(d.year, d.month, d.day, tzinfo=TZ)
    n = d + timedelta(days=1)
    return start.astimezone(timezone.utc), datetime(n.year, n.month, n.day, tzinfo=TZ).astimezone(timezone.utc)


def app_name(namespace, pod):
    """The app a pod belongs to: its name without the random parts Kubernetes and Airflow add."""
    r = "[bcdfghjklmnpqrstvwxz2456789]{5}"        # Kubernetes' random suffix never has a vowel, 0, 1 or 3
    if namespace == "batch":
        return re.sub(r"-[a-z0-9]{8}$", "", pod)                  # Airflow task: name-<8>
    for pattern in (rf"-\d{{8}}-{r}$",                             # CronJob: name-<minutes>-<5>
                    rf"-[a-f0-9]{{6,10}}-{r}$",                    # Deployment: name-<hash>-<5>
                    r"-\d{1,3}$",                                 # StatefulSet, CNPG: name-<n>
                    rf"-{r}$"):                                   # DaemonSet, Job: name-<5>
        short = re.sub(pattern, "", pod)
        if short != pod:
            return short
    return pod


def prometheus(query, start, end):
    """One value per series and 5 minutes. A point covers the 5 minutes BEFORE it, so the first is at start + 5 min."""
    q = urllib.parse.urlencode({"query": query, "start": start.timestamp() + STEP, "end": end.timestamp(), "step": STEP})
    with urllib.request.urlopen(f"{E['PROMETHEUS_URL']}/api/v1/query_range?{q}", timeout=120) as r:
        body = json.load(r)
    if body["status"] != "success":
        raise RuntimeError(f"Prometheus: {body}")
    return body["data"]["result"]


def lake(read_only=False):
    import duckdb
    con = duckdb.connect()
    con.execute("SET TimeZone='UTC'; SET temp_directory='/tmp/duckdb'; SET memory_limit='1GB'; SET threads=2")
    for ext in ("httpfs", "avro", "iceberg"):
        con.execute(f"LOAD {ext}")
    con.execute(f"""CREATE SECRET garage (TYPE s3, KEY_ID '{E['S3_KEY']}', SECRET '{E['S3_SECRET']}',
        ENDPOINT '{E['S3_ENDPOINT']}', REGION 'garage', URL_STYLE 'path', USE_SSL false)""")
    con.execute(f"""ATTACH 'lake' AS lake (TYPE iceberg, ENDPOINT '{E['CATALOG_URL']}',
        AUTHORIZATION_TYPE 'none', ACCESS_DELEGATION_MODE 'none'{', READ_ONLY' if read_only else ''})""")
    return con


def lake_addresses():
    return E["S3_ENDPOINT"], urllib.parse.urlparse(E["CATALOG_URL"]).netloc


def export(day):
    import pyarrow as pa
    start, end = day_bounds(day)
    if end > datetime.now(timezone.utc):
        sys.exit(f"{day} is not over yet")
    # "192.168.1.5=name,...": names go into the lake, addresses don't (doc 23, L10).
    hosts = dict(h.split("=") for h in E["HOSTS"].split(","))
    wait_for(urllib.parse.urlparse(E["PROMETHEUS_URL"]).netloc, *lake_addresses())

    total = {}
    for metric, (query, about, required) in METRICS.items():
        result = prometheus(query, start, end)
        if not result and required:
            sys.exit(f"Prometheus has no {metric} for {day} (it keeps 7 days). Nothing was changed.")
        for series in result:
            label = series["metric"]
            if about == "host":
                address = label["instance"].rsplit(":", 1)[0]
                if address not in hosts:
                    sys.exit(f"Unknown machine in {metric}: add it to HOSTS in the DAG. Nothing was changed.")
                who = (hosts[address], "", "")
            else:
                who = ("", label["namespace"], app_name(label["namespace"], label["pod"]))
            for ts, value in series["values"]:
                v = float(value)
                if math.isfinite(v):
                    # Several pods of one app: their sum.
                    k = (int(ts), metric, *who)
                    total[k] = total.get(k, 0.0) + v
        log(f"{metric}: {len(result)} series")

    rows = sorted(total.items())
    d = date.fromisoformat(day)
    table = pa.table({
        "day": pa.array([d] * len(rows), pa.date32()),
        "ts": pa.array([datetime.fromtimestamp(k[0], timezone.utc).replace(tzinfo=None) for k, _ in rows], pa.timestamp("us")),
        "metric": [k[1] for k, _ in rows], "host": [k[2] for k, _ in rows], "namespace": [k[3] for k, _ in rows],
        "app": [k[4] for k, _ in rows], "value": [v for _, v in rows]})
    con = lake()
    con.execute("CREATE SCHEMA IF NOT EXISTS lake.bronze")
    con.execute("""CREATE TABLE IF NOT EXISTS lake.bronze.metrics_5m
        (day DATE, ts TIMESTAMP, metric VARCHAR, host VARCHAR, namespace VARCHAR, app VARCHAR, value DOUBLE)""")
    # Prometheus drops its oldest hours first. A reload must not replace a full day by what is left of it.
    ours = sum(1 for k in total if k[1] == "up")
    have = con.execute("SELECT count(*) FROM lake.bronze.metrics_5m WHERE day = ? AND metric = 'up'", [d]).fetchone()[0]
    if ours < have:
        sys.exit(f"Prometheus has {ours} 'up' readings left for {day}, bronze has {have}. Nothing was changed.")
    con.register("new_rows", table)
    con.execute("BEGIN")
    con.execute("DELETE FROM lake.bronze.metrics_5m WHERE day = ?", [d])
    con.execute("INSERT INTO lake.bronze.metrics_5m SELECT * FROM new_rows")
    con.execute("COMMIT")
    n = con.execute("SELECT count(*) FROM lake.bronze.metrics_5m WHERE day = ?", [d]).fetchone()[0]
    if n != len(rows):
        sys.exit(f"bronze has {n} rows for {day}, expected {len(rows)}")
    log(f"bronze.metrics_5m: {n} rows for {day}")


def dbt(day):
    date.fromisoformat(day)
    wait_for(*lake_addresses())
    project = os.path.join(HERE, "dbt")
    # dbt writes to ~/.dbt, but the pod's disk is read-only: give it a home in /tmp. DuckDB's extensions stay where they are.
    home = "/tmp/home"
    os.makedirs(home, exist_ok=True)
    if not os.path.islink(f"{home}/.duckdb"):
        os.symlink(os.path.expanduser("~/.duckdb"), f"{home}/.duckdb")
    os.execvpe("dbt", ["dbt", "build", "--project-dir", project, "--profiles-dir", project, "--target-path", "/tmp/dbt-target",
                      "--log-path", "/tmp/dbt-logs", "--vars", json.dumps({"day": day})],
               {**E, "HOME": home})


GOLD = ("machine_daily", "app_daily", "resource_trend")
PG_TYPE = {"DATE": "date", "VARCHAR": "text", "DOUBLE": "double precision", "BIGINT": "bigint", "INTEGER": "integer",
           "TIMESTAMP": "timestamp"}


def publish(day):
    import psycopg
    from psycopg import sql
    d = date.fromisoformat(day)
    wait_for(*lake_addresses(), f"{E['PGHOST']}:{E.get('PGPORT', '5432')}")
    con = lake(read_only=True)
    with psycopg.connect() as pg:         # address and login: PGHOST, PGDATABASE, PGUSER, PGPASSWORD, PGSSLMODE
        for name in GOLD:
            # Read one fixed version, and store which: an answer from the copy can be traced to the lake (doc 23, L14).
            version = con.execute(f"SELECT snapshot_id FROM iceberg_snapshots(lake.gold.{name}) "
                                  "ORDER BY sequence_number DESC LIMIT 1").fetchone()[0]
            cur = con.execute(f"SELECT * FROM lake.gold.{name} AT (VERSION => {version}) WHERE day = ?", [d])
            cols = [(c[0], PG_TYPE[str(c[1])]) for c in cur.description]
            rows = [(*r, version) for r in cur.fetchall()]
            if not rows:
                sys.exit(f"gold.{name} has no rows for {day}")
            cols.append(("lake_version", "bigint"))
            t = sql.Identifier(name)
            pg.execute(sql.SQL("CREATE TABLE IF NOT EXISTS {} ({}, PRIMARY KEY (row_key))").format(
                t, sql.SQL(", ").join(sql.SQL("{} {}").format(sql.Identifier(c), sql.SQL(ty)) for c, ty in cols)))
            for c, ty in cols:
                pg.execute(sql.SQL("ALTER TABLE {} ADD COLUMN IF NOT EXISTS {} {}").format(t, sql.Identifier(c), sql.SQL(ty)))
            pg.execute(sql.SQL("DELETE FROM {} WHERE day = %s").format(t), [d])
            with pg.cursor() as c:
                c.executemany(sql.SQL("INSERT INTO {} ({}) VALUES ({})").format(
                    t, sql.SQL(", ").join(sql.Identifier(x) for x, _ in cols),
                    sql.SQL(", ").join(sql.Placeholder() * len(cols))), rows)
            log(f"postgres {name}: {len(rows)} rows for {day}, lake version {version}")
    # Here, all three tables are committed together.
    if E.get("PUSH_TOKEN"):
        address = E["KUMA_URL"]
        wait_for(urllib.parse.urlparse(address).netloc)
        try:
            urllib.request.urlopen(f"{address}/api/push/{E['PUSH_TOKEN']}?status=up&msg={day}", timeout=20).close()
        except OSError as e:
            sys.exit(f"The copy is fine, the heartbeat failed: {type(e).__name__}")     # never print the URL: it holds the token
        log("heartbeat sent")


def cleanup_all():
    from cleanup import cleanup
    wait_for(*lake_addresses())
    names = [f"lake.{s}.{t}" for s, t in lake(read_only=True).execute(
        "SELECT schema_name, table_name FROM duckdb_tables() WHERE database_name = 'lake' ORDER BY ALL").fetchall()]
    for name in names:
        cleanup(name, keep_days=7, apply=True)


if __name__ == "__main__":
    jobs = {"export": export, "dbt": dbt, "publish": publish}
    if len(sys.argv) == 3 and sys.argv[1] in jobs:
        jobs[sys.argv[1]](sys.argv[2])
    elif sys.argv[1:] == ["cleanup"]:
        cleanup_all()
    else:
        sys.exit(__doc__)
