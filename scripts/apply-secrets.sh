#!/usr/bin/env bash
# apply-secrets.sh — decrypt secrets/*.sops.yaml and load them into Kubernetes.
#   ./scripts/apply-secrets.sh --check            compare only, change nothing
#   ./scripts/apply-secrets.sh                    apply, and write apps/rag-starter/.env
#   ./scripts/apply-secrets.sh [--check] FILE...  only these files (the way to load secrets/optional/)
#
# Prints key names, never values. --check exits 1 if anything differs.
# Edit a secret:  sops secrets/litellm.sops.yaml
# Needs the age key in ~/.config/sops/age/keys.txt (backup: Bitwarden).
set -euo pipefail

die() { echo "$*" >&2; exit 1; }

CHECK=false
if [[ ${1:-} == --check ]]; then CHECK=true; shift; fi
[[ ${1:-} != -* ]] || die "Unknown option $1 (usage: apply-secrets.sh [--check] [FILE...])"

for t in sops kubectl jq; do command -v "$t" >/dev/null || die "$t not found"; done

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
ALL=false
files=("$@")
if (( ${#files[@]} == 0 )); then
  ALL=true
  files=("$REPO_DIR"/secrets/*.sops.yaml)
fi
for f in "${files[@]}"; do [[ -f $f ]] || die "No such file: $f"; done
kubectl get nodes >/dev/null || die "kubectl cannot reach the cluster (check ~/.kube/config)"

# Decrypt everything before touching the cluster. One Secret per line, values as base64 in .data.
desired=""
for f in "${files[@]}"; do
  docs=$(sops decrypt "$f" | kubectl create --dry-run=client -o json -f - \
    | jq -c 'if .kind != "Secret" or (.metadata.namespace | not) then error("expected Secrets with a namespace") else . end
             | .data = ((.data // {}) + ((.stringData // {}) | map_values(@base64)))
             | del(.stringData) | .type //= "Opaque"') || die "Cannot read $f"
  desired+="$docs"$'\n'
done

# Values reach jq through stdin or a pipe, never as arguments (those show up in ps).
differs=0
while IFS= read -r want; do
  [[ -n $want ]] || continue
  read -r ns name < <(jq -r '"\(.metadata.namespace) \(.metadata.name)"' <<<"$want")
  live=$(kubectl -n "$ns" get secret "$name" --ignore-not-found -o json) || die "Cannot read $ns/$name"

  echo "$ns/$name"
  report=$(jq -rn --slurpfile w <(printf '%s' "$want") --slurpfile l <(printf '%s' "${live:-null}") '
    $w[0] as $w | ($l[0] // {}) as $l | ($l.data // {}) as $ld
    | (($w.data + $ld) | keys[]) as $k
    | if   ($ld | has($k) | not)     then "missing  \($k)"
      elif ($w.data | has($k) | not) then "extra    \($k) (in the cluster, not in Git)"
      elif $w.data[$k] == $ld[$k]    then "same     \($k)"
      else                                "changed  \($k)" end,
      (if $l.type and $l.type != $w.type then "changed  (type: delete the Secret first, it cannot be changed)" else empty end),
      (if $l.metadata and (($w.metadata.labels // {}) | to_entries | any(.value != $l.metadata.labels[.key]))
       then "changed  (labels)" else empty end)' | sort -u)
  sed 's/^/  /' <<<"$report"
  if grep -qv '^same ' <<<"$report"; then differs=1; fi

  if ! $CHECK; then
    kubectl get namespace "$ns" >/dev/null 2>&1 || kubectl create namespace "$ns" >/dev/null
    # A failed apply can print the whole patch, values included: show the first line only.
    if ! err=$(kubectl apply -f - <<<"$want" 2>&1 >/dev/null); then
      die "  apply failed: ${err%%$'\n'*}"
    fi
    echo "  applied"
  fi
done <<<"$desired"

if $CHECK; then
  if (( differs )); then echo "Differences found."; else echo "Everything is the same."; fi
  exit "$differs"
fi

if $ALL; then
  # Local .env for running rag-starter on the Aurora. Postgres is ClusterIP only: first run
  #   kubectl -n data port-forward svc/pg-rw 5432:5432
  APP_ENV="$REPO_DIR/apps/rag-starter/.env"
  git -C "$REPO_DIR" check-ignore -q "$APP_ENV" || die "$APP_ENV is not git-ignored: not writing it"
  app_env=$(jq -rs '
    def val($ns; $name; $key): map(select(.metadata.namespace == $ns and .metadata.name == $name))[0].data[$key]
      // error("\($ns)/\($name) has no \($key)") | @base64d;
    "DATABASE_URL=postgresql://app:\(val("data"; "pg-app"; "password"))@localhost:5432/app",
    "LITELLM_BASE_URL=https://litellm.tail5d6999.ts.net/v1",
    "LITELLM_API_KEY=\(val("models"; "litellm-env"; "LITELLM_MASTER_KEY"))",
    "MLFLOW_TRACKING_URI=https://mlflow.tail5d6999.ts.net"' <<<"$desired")
  # A new file under umask 077 is mode 600 from the start; an old one would keep its mode.
  rm -f "$APP_ENV"
  (umask 077; printf '%s\n' "$app_env" > "$APP_ENV")
  echo "Wrote $APP_ENV (mode 600)"
fi

if (( differs )); then
  echo "Pods read secrets at start. Restart what uses a changed one, e.g. kubectl -n models rollout restart deploy/litellm"
fi
