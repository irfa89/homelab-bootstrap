"""Every night at 01:00: yesterday's metrics from Prometheus into the lakehouse.

lake_export (bronze) -> lake_dbt (silver, gold, tests) -> lake_publish (small copy in Postgres, heartbeat).

A missed night is caught up by itself: Airflow starts one run per missed day, and Prometheus keeps 7 days.
Load a day again (safe, the day is replaced): Trigger -> day = 2026-12-16. Empty = yesterday.
"""
from datetime import timedelta

import pendulum
from airflow.sdk import DAG, Param

from lake_jobs import READ, WRITE, lake_job

# The run's own time, not "now": a late or repeated run still loads the day it stands for.
DAY = ("{{ params.day or "
       "(dag_run.run_after.astimezone(dag.timezone) - macros.timedelta(days=1)).strftime('%Y-%m-%d') }}")

with DAG(
    "lake_nightly",
    schedule="0 1 * * *",
    start_date=pendulum.datetime(2026, 12, 15, tz="America/New_York"),     # first day loaded: Dec 14 (Prometheus' first)
    catchup=True,
    max_active_runs=1,
    dagrun_timeout=timedelta(hours=2),
    params={"day": Param(None, type=["null", "string"], format="date", description="Empty = yesterday")},
    tags=["lake"],
    doc_md=__doc__,
):
    export = lake_job("lake_export", ["export", DAY], secrets=["lake-writer"], env={
        **WRITE,
        "PROMETHEUS_URL": "http://kps-prometheus.observability.svc.cluster.local:9090",
        "HOSTS": "192.168.68.201=um890,192.168.68.202=inspiron,192.168.68.203=pi4",     # new machine: add it here
    })
    transform = lake_job("lake_dbt", ["dbt", DAY], secrets=["lake-writer"], env=WRITE)
    publish = lake_job("lake_publish", ["publish", DAY], secrets=["lake-reader", "lake-publish"], env={
        **READ,
        "PGHOST": "pg-rw.data.svc.cluster.local", "PGDATABASE": "lake_gold", "PGUSER": "lake_gold", "PGSSLMODE": "require",
        "KUMA_URL": "http://uptime-kuma.observability.svc.cluster.local:3001",
    })
    export >> transform >> publish
