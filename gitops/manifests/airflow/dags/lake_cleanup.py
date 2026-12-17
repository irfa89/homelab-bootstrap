"""Every Sunday at 05:30: forget table versions older than 7 days and delete the files nothing uses any more.

After the nightly run (01:00) and the backups (03:30-04:10 in winter, an hour later in summer).
"""
from datetime import timedelta

import pendulum
from airflow.sdk import DAG

from lake_jobs import WRITE, lake_job

with DAG(
    "lake_cleanup",
    schedule="30 5 * * 0",
    start_date=pendulum.datetime(2026, 12, 18, tz="America/New_York"),
    catchup=False,
    max_active_runs=1,
    dagrun_timeout=timedelta(hours=2),
    tags=["lake"],
    doc_md=__doc__,
):
    lake_job("lake_cleanup", ["cleanup"], secrets=["lake-writer"], env=WRITE)
