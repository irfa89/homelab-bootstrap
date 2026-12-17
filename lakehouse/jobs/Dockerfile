# The lakehouse's nightly jobs: ghcr.io/irfa89/lake-jobs:<VERSION>. PUBLIC image: code only, never a password,
# address or data. Addresses and keys come from the pod's environment (gitops/manifests/airflow/dags).
# Built by .github/workflows/lake-jobs.yml when VERSION changes.
FROM python:3.13-slim-trixie
COPY requirements.txt install.sh /tmp/
RUN useradd -u 1000 -m lake && install -d -o lake /opt/jobs
USER lake
RUN sh /tmp/install.sh
ENV HOME=/home/lake PATH=/opt/jobs/bin:$PATH ADBC_DRIVER_PATH=/opt/jobs/adbc PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1 \
    DBT_SEND_ANONYMOUS_USAGE_STATS=false DO_NOT_TRACK=1
COPY jobs.py cleanup.py /opt/jobs/app/
COPY dbt /opt/jobs/app/dbt
ENTRYPOINT ["python", "/opt/jobs/app/jobs.py"]
