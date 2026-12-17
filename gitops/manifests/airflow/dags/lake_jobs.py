"""What the lakehouse's DAGs share: the image, the addresses, and one way to start a job (code: lakehouse/jobs)."""
from datetime import timedelta

from lab_pod import lab_pod

IMAGE = "ghcr.io/irfa89/lake-jobs:0.1.0"      # built by .github/workflows/lake-jobs.yml from lakehouse/jobs/VERSION
LAKE = {"S3_ENDPOINT": "garage.lakehouse.svc.cluster.local:3900"}
WRITE = {**LAKE, "CATALOG_URL": "http://lakekeeper.lakehouse.svc.cluster.local:8181/catalog"}
READ = {**LAKE, "CATALOG_URL": "http://lakekeeper-read.lakehouse.svc.cluster.local:8181/catalog"}     # the read-only door


def lake_job(task_id, arguments, *, env, secrets, **kwargs):
    """The task id picks the NetworkPolicy in batch.yaml (label lab/job)."""
    return lab_pod(task_id, IMAGE, ["python", "/opt/jobs/app/jobs.py", *arguments], env=env, secrets=secrets,
                   memory="512Mi", memory_limit="1536Mi", cpu_limit="2",
                   **{"retries": 2, "retry_delay": timedelta(minutes=5), "execution_timeout": timedelta(minutes=30), **kwargs})
