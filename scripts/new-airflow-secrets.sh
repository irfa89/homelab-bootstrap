#!/usr/bin/env bash
# new-airflow-secrets.sh — make Airflow's secrets and write them, encrypted, to secrets/airflow.sops.yaml:
#   airflow/airflow-env    database address, encryption and signing keys (names = Airflow's own variables)
#   airflow/airflow-admin  your login's password
#   data/pg-airflow        the Postgres login
# First make a password in Bitwarden ("Airflow lab", user shariq, 16+ characters). The script asks for it twice,
# hidden. Prints no secrets; no plaintext touches the disk. Never overwrites.
# New UI password later: sops secrets/airflow.sops.yaml -> apply-secrets.sh -> sync the app airflow in Argo CD.
set -euo pipefail
umask 077
die() { echo "$*" >&2; exit 1; }
cd "$(dirname "$0")/.."
target=secrets/airflow.sops.yaml
[[ ! -e $target ]] || die "$target exists already. Edit it with: sops $target"
for t in sops openssl; do command -v "$t" >/dev/null || die "$t not found"; done

read -rsp "Airflow password for shariq (hidden): " pw; echo
read -rsp "Again: " pw2; echo
[[ $pw == "$pw2" ]] || die "They differ. Nothing changed."
[[ ${#pw} -ge 16 ]] || die "Use at least 16 characters. Nothing changed."
# These would need escaping in the file below.
[[ $pw != *[\"\\]* ]] || die 'Use a password without " and \. Nothing changed.'

db=$(openssl rand -hex 32)
out=$(sops encrypt --filename-override "$target" /dev/stdin <<YAML
apiVersion: v1
kind: Secret
metadata:
    name: airflow-env
    namespace: airflow
type: Opaque
stringData:
    AIRFLOW__DATABASE__SQL_ALCHEMY_CONN: "postgresql+psycopg2://airflow:$db@pg-rw.data.svc.cluster.local:5432/airflow?sslmode=require"
    AIRFLOW__CORE__FERNET_KEY: "$(openssl rand -base64 32 | tr '+/' '-_')"
    AIRFLOW__API__SECRET_KEY: "$(openssl rand -hex 32)"
    AIRFLOW__API_AUTH__JWT_SECRET: "$(openssl rand -hex 32)"
---
apiVersion: v1
kind: Secret
metadata:
    name: airflow-admin
    namespace: airflow
type: Opaque
stringData:
    password: "$pw"
---
apiVersion: v1
kind: Secret
metadata:
    name: pg-airflow
    namespace: data
    labels:
        cnpg.io/reload: "true"
type: kubernetes.io/basic-auth
stringData:
    username: airflow
    password: "$db"
YAML
) || die "Could not encrypt $target. Nothing changed."
printf '%s\n' "$out" > "$target"
chmod 644 "$target"
./scripts/check-encrypted.sh "$target"
echo "OK: wrote $target. Next: scripts/apply-secrets.sh --check $target, then without --check."
