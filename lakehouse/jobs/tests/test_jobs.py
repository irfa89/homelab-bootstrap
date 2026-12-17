import os
import sys
from datetime import datetime, timezone

sys.path.insert(0, os.environ.get("JOBS_DIR", os.path.join(os.path.dirname(__file__), "..")))
import jobs


def test_app_names():
    for ns, pod, want in [
        ("data", "pg-1", "pg"),
        ("data", "valkey-7c9d8f6b5-x2x4q", "valkey"),
        ("data", "platform-probe-29432165-bcdfg", "platform-probe"),
        ("data", "pg-backup-29432130-q8x7z", "pg-backup"),
        ("observability", "prometheus-kps-prometheus-0", "prometheus-kps-prometheus"),
        ("observability", "loki-0", "loki"),
        ("observability-agents", "alloy-k7r2z", "alloy"),
        ("observability-agents", "alloy-xkvbz", "alloy"),
        ("tailscale", "ingress-0", "ingress"),
        ("kube-system", "coredns-5f5c8b7d9b-hzxkm", "coredns"),
        ("airflow", "airflow-api-server-744cdbdfc4-4mspn", "airflow-api-server"),
        ("airflow", "airflow-scheduler-8584d8d6f-vr8xb", "airflow-scheduler"),
        ("lakehouse", "garage-696d9c7df7-vzljf", "garage"),
        ("lakehouse", "garage-setup-j9n6c", "garage-setup"),
        ("batch", "second-try-4brqbcc6", "second-try"),
        ("batch", "lake-export-crlo5he3", "lake-export"),
        ("data", "cnpg-local-cache", "cnpg-local-cache"),
    ]:
        assert jobs.app_name(ns, pod) == want, pod


def test_days_follow_the_local_clock():
    u = lambda *a: datetime(*a, tzinfo=timezone.utc)
    assert jobs.day_bounds("2026-12-14") == (u(2026, 12, 14, 5), u(2026, 12, 15, 5))
    start, end = jobs.day_bounds("2027-03-14")       # clocks go forward: 23 hours
    assert (end - start).total_seconds() == 23 * 3600
    start, end = jobs.day_bounds("2026-11-01")       # clocks go back: 25 hours
    assert (end - start).total_seconds() == 25 * 3600
