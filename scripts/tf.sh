#!/usr/bin/env bash
# tf.sh <stack> <terraform args...> — run Terraform with its state in Postgres (doc 17 #5 Step 2).
#   scripts/tf.sh tailscale plan
#   scripts/tf.sh github init -migrate-state        (once, when moving local state to Postgres)
# Opens a kubectl port-forward to pg-rw on 127.0.0.1 for this one command, reads the terraform
# role's login from SOPS into env vars only (never printed, never in ps args, never on disk),
# then runs terraform under `sops exec-env` with the stack's provider creds. Run on the Aurora.
# Second run at the same time (e.g. the lock test):  TF_PG_PORT=15433 scripts/tf.sh ...
set -euo pipefail
cd "$(dirname "$0")/.."

stack=${1:?usage: scripts/tf.sh <tailscale|github> <terraform args...>}; shift
[[ -f terraform/$stack/creds.sops.env ]] || { echo "no stack terraform/$stack" >&2; exit 2; }
port=${TF_PG_PORT:-15432}

if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
  echo "port $port is already in use — set TF_PG_PORT to another port" >&2; exit 1
fi
kubectl -n data port-forward svc/pg-rw "$port:5432" --address 127.0.0.1 >/dev/null 2>&1 &
pf=$!
trap 'kill "$pf" 2>/dev/null || true' EXIT
for _ in $(seq 1 30); do
  kill -0 "$pf" 2>/dev/null || { echo "kubectl port-forward to data/pg-rw failed" >&2; exit 1; }
  (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null && break
  sleep 0.5
done
(exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null || { echo "pg-rw not reachable on 127.0.0.1:$port" >&2; exit 1; }

secret() { sops decrypt --extract "[\"stringData\"][\"$1\"]" secrets/terraform.sops.yaml; }
# The backend block names only the schema; where and who come from here (libpq variables).
export PG_CONN_STR="postgres://127.0.0.1:${port}/terraform?sslmode=require"
export PGUSER; PGUSER=$(secret username)
export PGPASSWORD; PGPASSWORD=$(secret password)

cd "terraform/$stack"
sops exec-env creds.sops.env "terraform $(printf '%q ' "$@")"
