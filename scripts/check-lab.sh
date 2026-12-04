#!/usr/bin/env bash
# check-lab.sh — one command to see whether every lab service works.
#   Run on the Aurora:  ./scripts/check-lab.sh
# Each line prints OK or FAIL with a hint. Safe to run any time.
set -uo pipefail

ENV_FILE="$HOME/.lab-secrets.env"
[[ -f "$ENV_FILE" ]] || { echo "Missing $ENV_FILE — run ./scripts/make-secrets.sh first"; exit 1; }
# shellcheck disable=SC1090
source "$ENV_FILE"

HOST=${LAB_HOST:-um890}
pass=0; fail=0
ok()  { printf '  \033[32mOK\033[0m   %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  \033[31mFAIL\033[0m %s  -> %s\n' "$1" "$2"; fail=$((fail+1)); }
check() { # check <label> <hint> <command...>
  local label=$1 hint=$2; shift 2
  if "$@" >/dev/null 2>&1; then ok "$label"; else bad "$label" "$hint"; fi
}

echo "Cluster"
check "nodes Ready" "kubectl get nodes" \
  bash -c '! kubectl get nodes --no-headers | grep -v " Ready"'
kubectl get nodes --no-headers 2>/dev/null | awk '{print "       " $1, $2}'

echo "Argo CD"
if kubectl -n argocd get applications >/dev/null 2>&1; then
  kubectl -n argocd get applications --no-headers \
    -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status \
    | awk '{printf "       %-14s %-10s %s\n", $1, $2, $3}'
else
  bad "Argo CD" "kubectl apply -f gitops/bootstrap/argocd.yaml"
fi

echo "Data"
check "Postgres + pgvector" "kubectl -n data get cluster pg" \
  bash -c "kubectl -n data exec pg-1 -c postgres -- psql -U postgres -d app -tAc \"select extversion from pg_extension where extname='vector'\" | grep -q ."
check "Postgres databases litellm, mlflow" "kubectl -n data get database" \
  bash -c "kubectl -n data exec pg-1 -c postgres -- psql -U postgres -tAc \"select count(*) from pg_database where datname in ('litellm','mlflow')\" | grep -q 2"
check "Postgres from the Aurora ($HOST:5432)" "kubectl -n data get svc pg-lb" \
  bash -c "timeout 3 bash -c '</dev/tcp/$HOST/5432'"
check "Valkey" "kubectl -n data logs deploy/valkey" \
  bash -c "kubectl -n data exec deploy/valkey -- valkey-cli --no-auth-warning -a '$VALKEY_PASSWORD' ping | grep -q PONG"
check "Qdrant" "kubectl -n data logs statefulset/qdrant" \
  curl -fsS -m 5 -H "api-key: $QDRANT_API_KEY" "http://$HOST:6333/collections"
check "Neo4j browser" "kubectl -n data logs statefulset/neo4j" \
  curl -fsS -m 5 "http://$HOST:7474"

echo "Models"
K="Authorization: Bearer $LITELLM_MASTER_KEY"
check "LiteLLM lists models" "kubectl -n models logs deploy/litellm" \
  bash -c "curl -fsS -m 10 http://$HOST:4000/v1/models -H '$K' | grep -q local-chat"
check "embed returns 768 numbers" "kubectl -n models logs deploy/ollama-embed" \
  bash -c "curl -fsS -m 60 http://$HOST:4000/v1/embeddings -H '$K' -H 'Content-Type: application/json' -d '{\"model\":\"embed\",\"input\":\"hello\"}' | jq -e '.data[0].embedding | length == 768'"
check "local-chat answers (Aurora GPU)" "is 'ollama pull qwen3:8b' done on the Aurora?" \
  bash -c "curl -fsS -m 150 http://$HOST:4000/v1/chat/completions -H '$K' -H 'Content-Type: application/json' -d '{\"model\":\"local-chat\",\"messages\":[{\"role\":\"user\",\"content\":\"Say hi in three words\"}]}' | jq -e '.choices[0].message.content'"

echo "Observability"
check "MLflow" "kubectl -n observability logs deploy/mlflow (first start takes 1-2 min)" \
  curl -fsS -m 5 "http://$HOST:5000/health"
check "Uptime Kuma (needs pi4 joined)" "kubectl -n observability get pods -o wide" \
  curl -fsS -m 5 -o /dev/null "http://$HOST:3001"

echo "Apps"
check "rag-starter" "needs its first GitHub Actions build (README step 7)" \
  curl -fsS -m 5 "http://$HOST:8081/health"

echo
echo "$pass OK, $fail FAIL"
