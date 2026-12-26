#!/usr/bin/env bash
# check-lab.sh — one command to see whether every lab service works.
#   Run on the Aurora:  ./scripts/check-lab.sh
# Each line prints OK or FAIL with a hint. Safe to run any time.
set -uo pipefail

# The LiteLLM key the checks need comes from the live Secret and is never printed.
secret_value() { kubectl -n "$1" get secret "$2" -o json | jq -er --arg k "$3" '.data[$k] | @base64d'; }
LITELLM_MASTER_KEY=$(secret_value models litellm-env LITELLM_MASTER_KEY) \
  || { echo "Cannot read the lab secrets — is the cluster up? If so: ./scripts/apply-secrets.sh"; exit 1; }

HOST=${LAB_HOST:-um890}
TS=tail5d6999.ts.net   # UIs behind the Tailscale operator (Phase 2 W1): https://<name>.$TS
LITELLM=https://litellm.$TS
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

echo "Pod network"
# A node can be Ready while its pods cannot reach other nodes (lost flannel routes), and the service
# checks below all go through um890. So connect from a pod on inspiron straight to pod IPs.
# The probe is a throwaway busybox pod pinned to the "from" node (same image and restricted settings as the
# Kuma path check below). It used to be Traefik's svclb pod, which disappears once Traefik is off (Finding 17).
# NetworkPolicies: the label lab/probe=net is what the allow lists name. The pod waits 5 s before its one try,
# because k3s adds a new pod's IP to the policy rules a moment AFTER the pod starts.
probe_pod() { # [PROBE_NS=data] [PROBE_LABEL=net] probe_pod <node> <command...>: run the command in a throwaway pod on <node>; exit code = the command's
  local node=$1; shift
  local cmd; cmd=$(printf '"%s",' "$@"); cmd=${cmd%,}
  kubectl -n "${PROBE_NS:-data}" run "net-probe-$node-$RANDOM" --labels="lab/probe=${PROBE_LABEL:-net}" --rm -i --quiet --restart=Never --image=busybox:1.37 \
    --overrides='{"spec":{"nodeSelector":{"kubernetes.io/hostname":"'"$node"'"},"priorityClassName":"lab-batch","automountServiceAccountToken":false,"enableServiceLinks":false,"securityContext":{"appArmorProfile":{"type":"Localhost","localhostProfile":"lab-container"}},"containers":[{"name":"p","image":"busybox:1.37","command":["sh","-c","sleep 5; exec \"$@\"","sh",'"$cmd"'],"securityContext":{"runAsNonRoot":true,"runAsUser":1000,"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]},"seccompProfile":{"type":"RuntimeDefault"}},"resources":{"requests":{"memory":"16Mi"},"limits":{"memory":"32Mi"}}}]}}'
}
negate() { ! "$@"; }   # a negative check: passes only if the command fails
pod_to_pod() { # pod_to_pod <from node> <to node> <namespace> <label> <port>
  local ip
  ip=$(kubectl -n "$3" get pods -l "$4" --field-selector "spec.nodeName=$2,status.phase=Running" -o jsonpath='{.items[0].status.podIP}')
  [[ -n $ip ]] && probe_pod "$1" nc -z -w 3 "$ip" "$5"
}
check "pod on inspiron -> pod on um890 (Postgres)" "ssh inspiron 'ip route | grep flannel' (1 route expected since pi4 left k3s; none: restart k3s-agent)" \
  pod_to_pod inspiron um890 data cnpg.io/cluster=pg 5432

echo "Network policies (negative)"
# Each check starts a pod that no allow list names and tries one connection. The pod must print "blocked": a pod
# that never ran prints nothing and fails the check. Ingress checks start in "default", which has no policies,
# so it is the target's own policy that refuses.
pod_ip() { kubectl -n "$1" get pods -l "$2" --field-selector status.phase=Running -o jsonpath='{.items[0].status.podIP}'; }
blocked() { # blocked <from namespace> <target ip> <port>
  [[ -n $2 ]] && PROBE_NS=$1 PROBE_LABEL=none probe_pod um890 sh -c "nc -z -w 3 $2 $3 && echo reached || echo blocked" | grep -qx blocked
}
check "apps: an unknown pod can't reach Postgres" "kubectl -n apps get networkpolicy" \
  blocked apps "$(pod_ip data cnpg.io/cluster=pg)" 5432
check "apps: an unknown pod can't reach the internet" "kubectl -n apps get networkpolicy" \
  blocked apps 1.1.1.1 443
check "models: only Tailscale reaches LiteLLM" "kubectl -n models get networkpolicy" \
  blocked default "$(pod_ip models app=litellm)" 4000
check "data: an unknown pod can't reach Postgres" "kubectl -n data get networkpolicy" \
  blocked default "$(pod_ip data cnpg.io/cluster=pg)" 5432
check "observability: an unknown pod can't reach Prometheus" "kubectl -n observability get networkpolicy" \
  blocked default "$(pod_ip observability app.kubernetes.io/name=prometheus)" 9090
check "observability: an unknown pod can't reach Loki" "kubectl -n observability get networkpolicy" \
  blocked default "$(pod_ip observability app.kubernetes.io/name=loki)" 3100

check "lakehouse: an unknown pod can't reach Lakekeeper" "kubectl -n lakehouse get networkpolicy" \
  blocked default "$(pod_ip lakehouse app=lakekeeper)" 8181
check "lakehouse: an unknown pod can't reach Garage" "kubectl -n lakehouse get networkpolicy" \
  blocked default "$(pod_ip lakehouse app=garage)" 3900
check "lakehouse: a reader can't go around the read-only door" "kubectl -n lakehouse get networkpolicy lakekeeper net-probe" \
  bash -c "$(declare -f probe_pod); PROBE_NS=lakehouse probe_pod um890 sh -c 'nc -z -w 3 $(pod_ip lakehouse app=lakekeeper) 8181 && echo reached || echo blocked' | grep -qx blocked"

check "airflow: an unknown pod can't reach Airflow" "kubectl -n airflow get networkpolicy" \
  blocked default "$(pod_ip airflow app=airflow-api-server)" 8080
check "batch: an unknown pod can't reach Postgres" "kubectl -n batch get networkpolicy" \
  blocked batch "$(pod_ip data cnpg.io/cluster=pg)" 5432

echo "Argo CD"
if kubectl -n argocd get applications >/dev/null 2>&1; then
  kubectl -n argocd get applications --no-headers \
    -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status \
    | awk '{printf "       %-14s %-10s %s\n", $1, $2, $3}'
else
  bad "Argo CD" "kubectl apply -f gitops/bootstrap/argocd.yaml"
fi

echo "Guardrails"
for ns in data models observability apps lakehouse airflow batch; do
  check "$ns: quota + LimitRange" "kubectl -n $ns get resourcequota,limitrange" \
    bash -c "kubectl -n $ns get resourcequota quota && kubectl -n $ns get limitrange defaults"
done
no_priority() { # running pods in the lab namespaces without a lab-* PriorityClass
  for n in data models observability observability-agents apps lakehouse airflow batch; do
    kubectl -n "$n" get pods --field-selector=status.phase=Running \
      -o jsonpath='{range .items[*]}{.metadata.name} {.spec.priorityClassName}{"\n"}{end}'
  done | awk '$2 !~ /^lab-/'
}
check "every lab pod has a lab-* priority" "kubectl get pods -A -o custom-columns=NAME:.metadata.name,PC:.spec.priorityClassName" \
  bash -c "$(declare -f no_priority); [ -z \"\$(no_priority)\" ]"
# negative test: 1800Mi fits the apps LimitRange max (2Gi) but not the quota (1.5Gi), so only the
# quota can refuse it. The probe meets PSA "restricted" (enforced in apps), otherwise Pod Security
# would reject it first. Server-side dry run: nothing is created.
SC='{"runAsNonRoot":true,"runAsUser":1000,"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]},"seccompProfile":{"type":"RuntimeDefault"}}'
check "quota rejects an oversized pod (negative)" "kubectl -n apps describe resourcequota quota" \
  bash -c "kubectl -n apps run quota-probe --image=busybox:1.37 --restart=Never --dry-run=server --overrides='{\"spec\":{\"containers\":[{\"name\":\"quota-probe\",\"image\":\"busybox:1.37\",\"securityContext\":$SC,\"resources\":{\"requests\":{\"memory\":\"1800Mi\"},\"limits\":{\"memory\":\"1800Mi\"}}}]}}' 2>&1 | grep -q 'exceeded quota'"
# negative test: Pod Security must REJECT a privileged pod in an enforced namespace (dry run).
check "Pod Security rejects a privileged pod (negative)" "kubectl get ns models --show-labels" \
  bash -c "kubectl -n models run psa-probe --image=busybox:1.37 --restart=Never --dry-run=server --overrides='{\"spec\":{\"containers\":[{\"name\":\"psa-probe\",\"image\":\"busybox:1.37\",\"securityContext\":{\"privileged\":true}}]}}' 2>&1 | grep -q 'violates PodSecurity'"

echo "Data"
check "Postgres pod reaches the Kubernetes API (CNPG needs it)" "kubectl -n data get networkpolicy postgres -o yaml" \
  kubectl -n data exec pg-1 -c postgres -- timeout 5 bash -c '</dev/tcp/$KUBERNETES_SERVICE_HOST/$KUBERNETES_SERVICE_PORT'
check "Postgres + pgvector" "kubectl -n data get cluster pg" \
  bash -c "kubectl -n data exec pg-1 -c postgres -- psql -U postgres -d app -tAc \"select extversion from pg_extension where extname='vector'\" | grep -q ."
check "Postgres backup plugin (PITR) runs" "kubectl -n cnpg-system get deploy,pods" \
  kubectl -n cnpg-system wait --for=condition=Available deploy/cnpg-barman-plugin-barman-cloud --timeout=5s
check "Postgres databases litellm, mlflow, lakekeeper, airflow, lake_gold" "kubectl -n data get database" \
  bash -c "kubectl -n data exec pg-1 -c postgres -- psql -U postgres -tAc \"select count(*) from pg_database where datname in ('litellm','mlflow','lakekeeper','airflow','lake_gold')\" | grep -q 5"
check "Postgres NOT on the LAN ($HOST:5432 closed)" "kubectl get svc -A --field-selector spec.type=LoadBalancer" \
  bash -c "! timeout 3 bash -c '</dev/tcp/$HOST/5432' 2>/dev/null"
check "Valkey NOT on the LAN ($HOST:6379 closed)" "kubectl get svc -A --field-selector spec.type=LoadBalancer" \
  bash -c "! timeout 3 bash -c '</dev/tcp/$HOST/6379' 2>/dev/null"
check "platform-probe pushed Postgres + Valkey to Kuma in the last 15 min" "kubectl -n data get cronjob,job -l app=platform-probe" \
  bash -c "kubectl -n data get cronjob platform-probe -o json | jq -e 'now - (.status.lastSuccessfulTime | fromdateiso8601) < 900'"
check "Valkey" "kubectl -n data logs deploy/valkey" \
  kubectl -n data exec deploy/valkey -- sh -c 'REDISCLI_AUTH=$VALKEY_PASSWORD valkey-cli ping | grep -qx PONG'   # the pod's own variable: the password never leaves it
check "Valkey refuses a client without the password (negative)" "the requirepass line in gitops/manifests/valkey/valkey.yaml" \
  kubectl -n data exec deploy/valkey -- sh -c 'valkey-cli ping 2>&1 | grep -q NOAUTH'

echo "Lakehouse"
DOOR=http://lakekeeper-read.lakehouse.svc.cluster.local:8181
check "Garage is healthy" "kubectl -n lakehouse logs deploy/garage" \
  bash -c "kubectl get --raw /api/v1/namespaces/lakehouse/services/garage:admin/proxy/health | grep -q operational"
check "Lakekeeper answers through the read-only door" "kubectl -n lakehouse logs deploy/lakekeeper; kubectl -n lakehouse logs deploy/lakekeeper-read" \
  env PROBE_NS=lakehouse bash -c "$(declare -f probe_pod); probe_pod um890 wget -q -T 10 -O /dev/null '$DOOR/catalog/v1/config?warehouse=lake'"
check "the read-only door refuses a write (negative)" "limit_except in gitops/manifests/lakekeeper/config/nginx.conf" \
  env PROBE_NS=lakehouse bash -c "$(declare -f probe_pod); probe_pod um890 sh -c 'wget -T 10 -O /dev/null --post-data={} $DOOR/catalog/v1/lake/namespaces 2>&1 | grep -q 403'"

echo "Airflow"
check "Airflow: database, scheduler and DAG processor are healthy" "https://airflow.$TS/api/v2/monitor/health; kubectl -n airflow get pods" \
  bash -c "curl -fsS -m 10 https://airflow.$TS/api/v2/monitor/health | jq -e '[.metadatabase, .scheduler, .dag_processor] | all(.status == \"healthy\")'"   # no triggerer by design
check "Airflow refuses an API call without a login (negative: 401)" "AIRFLOW__CORE__AUTH_MANAGER in gitops/manifests/airflow/env.properties" \
  bash -c "[ \"\$(curl -s -m 10 -o /dev/null -w '%{http_code}' https://airflow.$TS/api/v2/dags)\" = 401 ]"
airflow_sql() { kubectl -n data exec pg-1 -c postgres -- psql -U postgres -d airflow -XtAc "$1"; }
check "Airflow: no DAG file has an error" "Airflow UI -> Dags (red banner)" \
  bash -c "$(declare -f airflow_sql); airflow_sql 'select count(*) from import_error' | grep -qx 0"
check "Airflow: the last lab_smoke run succeeded (last 26 h)" "Airflow UI -> lab_smoke" \
  bash -c "$(declare -f airflow_sql); airflow_sql \"select state = 'success' and end_date > now() - interval '26 hours' from dag_run where dag_id = 'lab_smoke' and state not in ('running', 'queued') order by start_date desc limit 1\" | grep -qx t"
check "Airflow: the last lake_nightly run succeeded (last 26 h)" "Airflow UI -> lake_nightly; doc 27" \
  bash -c "$(declare -f airflow_sql); airflow_sql \"select state = 'success' and end_date > now() - interval '26 hours' from dag_run where dag_id = 'lake_nightly' and state not in ('running', 'queued') order by start_date desc limit 1\" | grep -qx t"
check "gold has yesterday for all 3 machines (copy in Postgres)" "Airflow UI -> lake_nightly -> lake_publish" \
  bash -c "kubectl -n data exec pg-1 -c postgres -- psql -U postgres -d lake_gold -XtAc \"select count(*) from machine_daily where day = (now() at time zone 'America/New_York' - interval '26 hours')::date and up_pct is not null\" | grep -qx 3"
check "batch: a pod that isn't a lake job can't reach Lakekeeper (negative)" "kubectl -n batch get networkpolicy" \
  blocked batch "$(pod_ip lakehouse app=lakekeeper)" 8181
check "Airflow's scheduler may not read secrets or leave batch (negative)" "gitops/manifests/airflow/rbac.yaml" \
  bash -c "as='--as=system:serviceaccount:airflow:airflow-scheduler'; kubectl auth can-i create pods -n batch \$as -q && ! kubectl auth can-i get secrets -n batch \$as -q && ! kubectl auth can-i create pods -n data \$as -q && ! kubectl auth can-i create pods --subresource=exec -n batch \$as -q"

echo "Models"
K="Authorization: Bearer $LITELLM_MASTER_KEY"
check "LiteLLM lists models" "kubectl -n models logs deploy/litellm" \
  bash -c "curl -fsS -m 10 $LITELLM/v1/models -H '$K' | grep -q local-chat"
check "embed returns 768 numbers" "kubectl -n models logs deploy/ollama-embed" \
  bash -c "curl -fsS -m 60 $LITELLM/v1/embeddings -H '$K' -H 'Content-Type: application/json' -d '{\"model\":\"embed\",\"input\":\"hello\"}' | jq -e '.data[0].embedding | length == 768'"
check "local-chat answers (Aurora GPU)" "is 'ollama pull qwen3:8b' done on the Aurora?" \
  bash -c "curl -fsS -m 150 $LITELLM/v1/chat/completions -H '$K' -H 'Content-Type: application/json' -d '{\"model\":\"local-chat\",\"messages\":[{\"role\":\"user\",\"content\":\"Say hi in three words\"}]}' | jq -e '.choices[0].message.content'"

echo "Observability"
check "MLflow (https://mlflow.$TS)" "kubectl -n observability logs deploy/mlflow (first start takes 1-2 min)" \
  curl -fsS -m 10 "https://mlflow.$TS/health"
# /health skips MLflow's Host check (Finding 26), so also call the API: through Tailscale, from a pod by Service
# name, and — negative — from a pod with a foreign Host header, which must be refused.
MLFLOW_API=/api/2.0/mlflow/experiments/search?max_results=1
check "MLflow API answers through Tailscale (Host check passes)" "--allowed-hosts in gitops/manifests/mlflow/mlflow.yaml" \
  curl -fsS -m 10 -o /dev/null "https://mlflow.$TS$MLFLOW_API"
check "MLflow API answers a pod by Service name" "--allowed-hosts in gitops/manifests/mlflow/mlflow.yaml" \
  probe_pod um890 wget -q -T 10 -O /dev/null "http://mlflow.observability.svc.cluster.local:5000$MLFLOW_API"
check "MLflow refuses a foreign Host header (negative)" "--allowed-hosts must not be \"*\"" \
  negate probe_pod um890 wget -q -T 10 -O /dev/null --header "Host: rebind.example" "http://mlflow.observability.svc.cluster.local:5000$MLFLOW_API"
# Prometheus (doc 19): every scrape target UP, read through the API server's service proxy (no port-forward).
check "Prometheus: every scrape target is up" "kubectl -n observability port-forward svc/kps-prometheus 9090:9090 -> http://localhost:9090/targets" \
  bash -c "kubectl get --raw '/api/v1/namespaces/observability/services/kps-prometheus:9090/proxy/api/v1/targets?state=active' | jq -e '(.data.activeTargets | length) > 0 and all(.data.activeTargets[]; .health == \"up\")'"
check "Prometheus scrapes node-exporter on um890, inspiron and pi4" "pi4: ssh -t pi4 'sudo docker compose -f /etc/lab-node-exporter/compose.yaml ps'; kubectl -n observability get scrapeconfig" \
  bash -c "kubectl get --raw '/api/v1/namespaces/observability/services/kps-prometheus:9090/proxy/api/v1/targets?state=active' | jq -e '[.data.activeTargets[] | select(.labels.job == \"node-exporter\")] | length == 3 and all(.[]; .health == \"up\")'"
# Loki (doc 19 step 4): ready, and logs from both k3s nodes for pods and for the journal (Alloy on each node).
LOKI=/api/v1/namespaces/observability/services/loki:3100/proxy
check "Loki is ready" "kubectl -n observability logs loki-0 -c loki --tail=50" \
  bash -c "kubectl get --raw $LOKI/ready | grep -q ready"
for job in pods journal; do
  check "Loki has $job logs from um890 and inspiron (last hour)" "kubectl -n observability-agents logs ds/alloy -c alloy --tail=50" \
    bash -c "kubectl get --raw '$LOKI/loki/api/v1/label/node/values?query=%7Bjob%3D%22$job%22%7D&since=1h' | jq -e '(.data | index(\"um890\")) and (.data | index(\"inspiron\"))'"
done
# Rules + Watchdog (doc 19 step 5). prom_query <PromQL>: instant query through the API server's service proxy.
prom_query() { kubectl get --raw "/api/v1/namespaces/observability/services/kps-prometheus:9090/proxy/api/v1/query?query=$(jq -rn --arg q "$1" '$q|@uri')"; }
check "Prometheus: the 9 lab rules are loaded" "kubectl -n observability get prometheusrule lab" \
  bash -c "kubectl get --raw '/api/v1/namespaces/observability/services/kps-prometheus:9090/proxy/api/v1/rules' | jq -e '[.data.groups[] | select(.name == \"lab\") | .rules[]] | length == 9'"
check "Prometheus: nothing firing except the Watchdog" "Grafana -> Alerting -> Alert rules (or the Prometheus /alerts page)" \
  bash -c "kubectl get --raw '/api/v1/namespaces/observability/services/kps-prometheus:9090/proxy/api/v1/alerts' | jq -e '[.data.alerts[] | select(.state == \"firing\") | .labels.alertname] | unique == [\"Watchdog\"]'"
check "Alertmanager delivered the Watchdog to Kuma (last 10 min, no failures)" "kubectl -n observability logs alertmanager-kps-alertmanager-0 -c alertmanager --tail=30" \
  bash -c "$(declare -f prom_query); prom_query 'sum(increase(alertmanager_notifications_total{integration=\"webhook\"}[10m])) > 0 and sum(increase(alertmanager_notifications_failed_total{integration=\"webhook\"}[10m])) == 0' | jq -e '.data.result | length == 1'"
check "Grafana (https://grafana.$TS)" "kubectl -n observability get ingress grafana; kubectl -n observability logs deploy/kps-grafana -c grafana" \
  bash -c "curl -fsS -m 10 https://grafana.$TS/api/health | jq -e '.database == \"ok\"'"
check "Grafana refuses an anonymous API call (negative: 401)" "grafana.ini auth.anonymous must stay disabled" \
  bash -c "[ \"\$(curl -s -m 10 -o /dev/null -w '%{http_code}' https://grafana.$TS/api/search)\" = 401 ]"
check "Uptime Kuma (https://kuma.$TS)" "ssh -t pi4 sudo docker compose -f /etc/lab-kuma/compose.yaml ps" \
  curl -fsS -m 10 -o /dev/null "https://kuma.$TS"
check "Kuma reached through the cluster Service (pods -> pi4 LAN, the pg-backup + probe path)" "ansible-playbook firewall.yml -K --check --diff -l pi4" \
  probe_pod um890 wget -q -T 10 -O /dev/null http://uptime-kuma.observability.svc.cluster.local:3001/
check "pi4 is not a k3s node (appliance outside the cluster)" "doc 17: Pi leaves k3s" \
  bash -c "! kubectl get node pi4 >/dev/null 2>&1"
check "Argo CD (https://argocd.$TS)" "kubectl -n argocd get ingress argocd; kubectl -n tailscale get pods" \
  curl -fsS -m 10 -o /dev/null "https://argocd.$TS/healthz"
check "Homepage (https://home.$TS)" "kubectl -n apps get pods -l app=homepage; kubectl -n apps logs deploy/homepage" \
  curl -fsS -m 10 -o /dev/null "https://home.$TS/api/healthcheck"

echo "LAN exposure (negative)"
# Phase 2 W1 step 6c: the UIs are ClusterIP; no node may answer on their old LAN ports.
LAN_IPS=$(kubectl get nodes -o jsonpath='{range .items[*]}{.status.addresses[?(@.type=="InternalIP")].address}{" "}{end}' 2>/dev/null)
for port in 80 443 3000 3001 3100 4000 5000 8080 8443 9100 12345; do   # 80/443: Traefik, off since Finding 17; 9100: node-exporter (k3s peers only); 3100 Loki, 12345 Alloy (ClusterIP)
  check "port $port closed on every node's LAN IP ($LAN_IPS)" "kubectl get svc -A --field-selector spec.type=LoadBalancer" \
    bash -c "[ -n '$LAN_IPS' ] && for ip in $LAN_IPS; do ! timeout 3 bash -c \"</dev/tcp/\$ip/$port\" 2>/dev/null || exit 1; done"
done
check "no LoadBalancer Service (Traefik off since Finding 17)" "kubectl get svc -A --field-selector spec.type=LoadBalancer" \
  bash -c "[ -z \"\$(kubectl get svc -A --field-selector spec.type=LoadBalancer --no-headers)\" ]"

echo "Backups"
BACKUP_IP=$(tailscale ip -4 pi4 2>/dev/null)
# pi4 is not a node any more: its LAN address is the one the Kuma EndpointSlice points at.
PI4_LAN=$(kubectl -n observability get endpointslice uptime-kuma-pi4 -o jsonpath='{.endpoints[0].addresses[0]}' 2>/dev/null)
check "REST server asks for a login (tailnet)" "ssh pi4 systemctl status lab-rest-server" \
  bash -c "[ \"\$(curl -s -m 5 -o /dev/null -w '%{http_code}' http://$BACKUP_IP:8000/pg/config)\" = 401 ]"
check "REST server NOT on the LAN (pi4:8000 closed)" "ansible-playbook firewall.yml -K --check --diff -l pi4" \
  bash -c "[ -n '$PI4_LAN' ] && ! timeout 3 bash -c '</dev/tcp/$PI4_LAN/8000' 2>/dev/null"
check "Kuma NOT open to the LAN (pi4:3001 closed to the Aurora)" "ansible-playbook firewall.yml -K --check --diff -l pi4" \
  bash -c "[ -n '$PI4_LAN' ] && ! timeout 3 bash -c '</dev/tcp/$PI4_LAN/3001' 2>/dev/null"
check "node-exporter NOT open to the LAN (pi4:9100 closed to the Aurora)" "ansible-playbook firewall.yml -K --check --diff -l pi4" \
  bash -c "[ -n '$PI4_LAN' ] && ! timeout 3 bash -c '</dev/tcp/$PI4_LAN/9100' 2>/dev/null"
check "PITR store (Garage on pi4) answers um890 and refuses a request without a key" "ssh pi4 sudo docker logs --tail 20 lab-garage; scripts/tf.sh tailscale plan" \
  bash -c "[ \"\$(ssh -o BatchMode=yes -o ConnectTimeout=5 um890 curl -s -m 5 -o /dev/null -w '%{http_code}' http://$BACKUP_IP:3900/pitr)\" = 403 ]"
check "PITR store NOT on the LAN (pi4:3900 closed)" "ssh pi4 ss -ltn" \
  bash -c "[ -n '$PI4_LAN' ] && ! timeout 3 bash -c '</dev/tcp/$PI4_LAN/3900' 2>/dev/null"
check "Postgres backup succeeded in the last 26 h" "kubectl -n data get cronjob,job" \
  bash -c "kubectl -n data get cronjob pg-backup -o json | jq -e 'now - (.status.lastSuccessfulTime | fromdateiso8601) < 93600'"
# PITR (doc 28). Airflow writes to Postgres all the time, so a change file leaves every 5 minutes.
check "PITR: changes reach pi4 (last 15 min, at most 3 files waiting)" "kubectl -n data logs pg-1 -c plugin-barman-cloud --tail=20" \
  bash -c "kubectl -n data get cluster.postgresql.cnpg.io pg -o json | jq -e 'any(.spec.plugins[]?; .isWALArchiver) and any(.status.conditions[]?; .type == \"ContinuousArchiving\" and .status == \"True\")' && kubectl -n data exec pg-1 -c postgres -- psql -U postgres -XtAc \"select last_archived_time > now() - interval '15 minutes' and (select count(*) from pg_ls_archive_statusdir() where name like '%.ready') <= 3 from pg_stat_archiver\" | grep -qx t"
check "PITR: full copy finished in the last 26 h" "kubectl -n data get backups.postgresql.cnpg.io" \
  bash -c "kubectl -n data get backups.postgresql.cnpg.io -o json | jq -e 'any(.items[]; .spec.cluster.name == \"pg\" and .spec.method == \"plugin\" and .status.phase == \"completed\" and (now - (.status.stoppedAt | fromdateiso8601) < 93600))'"
check "lake backup succeeded in the last 26 h" "kubectl -n lakehouse get cronjob,job" \
  bash -c "kubectl -n lakehouse get cronjob lake-backup -o json | jq -e 'now - (.status.lastSuccessfulTime | fromdateiso8601) < 93600'"
for job in um890:k3s pi4:kuma; do
  check "${job#*:} backup succeeded in the last 26 h" "ssh ${job%:*} systemctl status lab-backup-${job#*:}" \
    bash -c "ssh -o BatchMode=yes -o ConnectTimeout=5 ${job%:*} find /var/lib/lab-backup/${job#*:}.last-success -mmin -1560 | grep -q ."
done

echo
echo "$pass OK, $fail FAIL"
