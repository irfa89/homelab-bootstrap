# DuckDB (+ dbt and PyIceberg for step 3) to query the lake from the Aurora. Built by scripts/lake.sh.
FROM python:3.13-slim-trixie
COPY requirements.txt install.sh /tmp/
RUN useradd -u 1000 -m lake && install -d -o lake /opt/proof
USER lake
RUN sh /tmp/install.sh
ENV PATH=/opt/proof/bin:$PATH ADBC_DRIVER_PATH=/opt/proof/adbc PYTHONUNBUFFERED=1
COPY lake.py /opt/proof/lake.py
ENTRYPOINT ["python", "/opt/proof/lake.py"]
