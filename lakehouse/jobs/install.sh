#!/bin/sh
# Install dbt, DuckDB and the rest into /opt/jobs, and make dbt use that same DuckDB.
# Without duckdb.toml, dbt downloads a DuckDB driver of its own choice at run time.
set -eu
python3 -m venv /opt/jobs
/opt/jobs/bin/pip install --no-cache-dir -r /tmp/requirements.txt
/opt/jobs/bin/python - <<'PY'
import duckdb, _duckdb, pathlib
con = duckdb.connect()
for ext in ("httpfs", "avro", "iceberg"):
    con.install_extension(ext)
    con.load_extension(ext)
d = pathlib.Path("/opt/jobs/adbc"); d.mkdir()
(d / "duckdb.toml").write_text(f'''manifest_version = 1
name = "DuckDB"
version = "{duckdb.__version__}"
[ADBC]
version = "v1.1.0"
[Driver]
entrypoint = "duckdb_adbc_init"
[Driver.shared]
linux_amd64 = "{_duckdb.__file__}"
''')
PY
