#!/usr/bin/env bash
# make-secrets.sh — create every lab password once and load them into Kubernetes.
#   Run on the Aurora:  ./scripts/make-secrets.sh
#
# - Keeps all passwords in ~/.lab-secrets.env (mode 600). Re-running reuses that file,
#   so it is safe to run again; it never changes a password that already exists.
# - Creates the namespaces data, models, observability, apps and the secrets in them
#   (label lab/backup=true, so the nightly backup can keep a copy later).
# - Writes apps/rag-starter/.env (gitignored) so the starter app runs on the Aurora.
# Save ~/.lab-secrets.env in your password manager as a secure note afterwards.
set -euo pipefail

ENV_FILE="$HOME/.lab-secrets.env"
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"

command -v kubectl >/dev/null || { echo "kubectl not found"; exit 1; }
command -v openssl >/dev/null || { echo "openssl not found"; exit 1; }
kubectl get nodes >/dev/null || { echo "kubectl cannot reach the cluster (check ~/.kube/config)"; exit 1; }

gen() { openssl rand -hex 24; }

if [[ -f "$ENV_FILE" ]]; then
  echo "Reusing existing $ENV_FILE"
  # shellcheck disable=SC1090
  source "$ENV_FILE"
fi

: "${PG_APP_PASSWORD:=$(gen)}"
: "${PG_LITELLM_PASSWORD:=$(gen)}"
: "${PG_MLFLOW_PASSWORD:=$(gen)}"
: "${VALKEY_PASSWORD:=$(gen)}"
: "${QDRANT_API_KEY:=$(gen)}"
: "${NEO4J_PASSWORD:=$(gen)}"
: "${LITELLM_MASTER_KEY:=sk-$(gen)}"

if [[ -z "${GEMINI_API_KEY:-}" ]]; then
  read -rsp "Paste your Gemini API key (or press Enter to add it later): " GEMINI_API_KEY
  echo
fi
GEMINI_API_KEY="${GEMINI_API_KEY:-}"

umask 077
cat > "$ENV_FILE" <<EOF
# Home lab secrets — keep a copy in your password manager. Never commit this file.
PG_APP_PASSWORD=$PG_APP_PASSWORD
PG_LITELLM_PASSWORD=$PG_LITELLM_PASSWORD
PG_MLFLOW_PASSWORD=$PG_MLFLOW_PASSWORD
VALKEY_PASSWORD=$VALKEY_PASSWORD
QDRANT_API_KEY=$QDRANT_API_KEY
NEO4J_PASSWORD=$NEO4J_PASSWORD
LITELLM_MASTER_KEY=$LITELLM_MASTER_KEY
GEMINI_API_KEY=$GEMINI_API_KEY
EOF
chmod 600 "$ENV_FILE"
echo "Saved $ENV_FILE"

ns() {
  kubectl create namespace "$1" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
}

# secret <namespace> <name> [kubectl create secret generic args...]
secret() {
  local namespace=$1 name=$2; shift 2
  kubectl -n "$namespace" create secret generic "$name" "$@" --dry-run=client -o yaml \
    | kubectl label --local -f - lab/backup=true -o yaml \
    | kubectl apply -f - >/dev/null
  echo "  secret $namespace/$name"
}

echo "Namespaces"
for n in data models observability apps; do ns "$n"; echo "  $n"; done

echo "Secrets"
PG_IN_CLUSTER="pg-rw.data.svc.cluster.local:5432"

secret data pg-app      --type=kubernetes.io/basic-auth --from-literal=username=app     --from-literal=password="$PG_APP_PASSWORD"
secret data pg-litellm  --type=kubernetes.io/basic-auth --from-literal=username=litellm --from-literal=password="$PG_LITELLM_PASSWORD"
secret data pg-mlflow   --type=kubernetes.io/basic-auth --from-literal=username=mlflow  --from-literal=password="$PG_MLFLOW_PASSWORD"
secret data valkey      --from-literal=password="$VALKEY_PASSWORD"
secret data qdrant      --from-literal=api-key="$QDRANT_API_KEY"
secret data neo4j       --from-literal=NEO4J_AUTH="neo4j/$NEO4J_PASSWORD"

secret models litellm-env \
  --from-literal=LITELLM_MASTER_KEY="$LITELLM_MASTER_KEY" \
  --from-literal=DATABASE_URL="postgresql://litellm:$PG_LITELLM_PASSWORD@$PG_IN_CLUSTER/litellm" \
  --from-literal=GEMINI_API_KEY="${GEMINI_API_KEY:-not-set}" \
  --from-literal=UI_USERNAME=admin \
  --from-literal=UI_PASSWORD="$LITELLM_MASTER_KEY"

secret observability mlflow-env \
  --from-literal=MLFLOW_BACKEND_STORE_URI="postgresql://mlflow:$PG_MLFLOW_PASSWORD@$PG_IN_CLUSTER/mlflow"

# rag-starter is parked (2026-12-07): its in-cluster secret is no longer created.
# secret apps rag-starter-env \
#   --from-literal=DATABASE_URL="postgresql://app:$PG_APP_PASSWORD@$PG_IN_CLUSTER/app" \
#   --from-literal=LITELLM_BASE_URL="http://litellm.models.svc.cluster.local:4000/v1" \
#   --from-literal=LITELLM_API_KEY="$LITELLM_MASTER_KEY" \
#   --from-literal=MLFLOW_TRACKING_URI="http://mlflow.observability.svc.cluster.local:5000"

# Local .env for running rag-starter on the Aurora against the UM890.
# Postgres is ClusterIP only: first run  kubectl -n data port-forward svc/pg-rw 5432:5432
APP_ENV="$REPO_DIR/apps/rag-starter/.env"
cat > "$APP_ENV" <<EOF
DATABASE_URL=postgresql://app:$PG_APP_PASSWORD@localhost:5432/app
LITELLM_BASE_URL=http://um890:4000/v1
LITELLM_API_KEY=$LITELLM_MASTER_KEY
MLFLOW_TRACKING_URI=http://um890:5000
EOF
chmod 600 "$APP_ENV"
echo "Wrote $APP_ENV"

if [[ -z "$GEMINI_API_KEY" ]]; then
  echo
  echo "No Gemini key yet: cloud-chat will not work until you add it."
  echo "Later: put GEMINI_API_KEY=... in $ENV_FILE, re-run this script, then"
  echo "       kubectl -n models rollout restart deploy/litellm"
fi
echo
echo "Done. Now copy $ENV_FILE into your password manager."
