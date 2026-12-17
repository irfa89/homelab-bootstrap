"""Does Airflow work? Every night at 00:30: a pod that succeeds, one that needs a second try, one that tries the internet.

check-lab.sh looks at the last run. Run it now: the play button in the UI, or
  kubectl -n airflow exec deploy/airflow-scheduler -c scheduler -- airflow dags trigger lab_smoke
"""
from datetime import timedelta

import pendulum
from airflow.sdk import DAG

from lab_pod import lab_pod

with DAG(
    "lab_smoke",
    schedule="30 0 * * *",
    start_date=pendulum.datetime(2026, 12, 17, tz="America/New_York"),
    catchup=False,
    max_active_runs=1,
    dagrun_timeout=timedelta(minutes=30),
    tags=["lab"],
    doc_md=__doc__,
):
    hello = lab_pod("hello", "busybox:1.37", ["sh", "-c", "echo hello from $(hostname), run $RUN; id"], memory="32Mi",
                    env={"RUN": "{{ run_id }}"})

    # Fails on the first try on purpose: a green run proves that retries work.
    second_try = lab_pod("second_try", "busybox:1.37", ["sh", "-c", 'echo "try $TRY"; [ "$TRY" -ge 2 ]'], memory="32Mi",
                         env={"TRY": "{{ ti.try_number }}"}, retries=1, retry_delay=timedelta(seconds=10))

    # Negative: pods in batch may not reach the internet (NetworkPolicy). 5 s: the rules need a moment to learn the pod.
    no_internet = lab_pod("no_internet", "busybox:1.37",
                          ["sh", "-c", "sleep 5; if nc -z -w 3 1.1.1.1 443; then echo REACHED; exit 1; fi; echo blocked"],
                          memory="32Mi")

    hello >> second_try >> no_internet
