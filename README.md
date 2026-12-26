# homelab-bootstrap (irfa89)

Everything that runs on the k3s cluster, kept in Git. You change a file, push, and Argo CD makes the
cluster match within about 3 minutes. Passwords are in Git only encrypted (SOPS + age, in `secrets/`);
the age key that opens them is on the Aurora and in Bitwarden, never in Git or the cluster.

## What you get

| Service | Address | What it's for |
| --- | --- | --- |
| Argo CD | https://argocd.tail5d6999.ts.net | Deploys everything from this repo |
| Postgres 18 + pgvector | in-cluster only: `pg-rw.data.svc.cluster.local:5432` (db `app`); from the Aurora `kubectl -n data port-forward svc/pg-rw 5432:5432` | App data and RAG vectors |
| Valkey | in-cluster only: `valkey.data.svc.cluster.local:6379`; from the Aurora `kubectl -n data port-forward svc/valkey 6379:6379` | Cache, queues, LangGraph checkpoints |
| ~~Qdrant~~ | parked 2026-12-07 | Vector database (pgvector covers it) |
| ~~Neo4j~~ | parked 2026-12-07 | Knowledge graphs / GraphRAG (Phase 5 option) |
| LiteLLM | https://litellm.tail5d6999.ts.net/v1 | One address for all models: `local-chat`, `cloud-chat`, `embed` |
| MLflow | https://mlflow.tail5d6999.ts.net | Traces of every AI call, experiments |
| Airflow | https://airflow.tail5d6999.ts.net | Runs everything scheduled; each task is a short-lived pod in `batch`. Login: shariq, password in Bitwarden / `secrets/airflow.sops.yaml` |
| Lakehouse | no UI: `scripts/lake.sh` on the Aurora; small gold tables in the Postgres database `lake_gold` | History of the lab beyond Prometheus' 7 days: Iceberg tables (Garage + Lakekeeper), filled every night at 01:00 by the DAG `lake_nightly` (code: `lakehouse/jobs/`) |
| Uptime Kuma | https://kuma.tail5d6999.ts.net | Status of every service and backup (17 monitors, incl. `prometheus-watchdog`); checked each morning, no notifications (Docker on pi4, outside k3s) |
| Grafana | https://grafana.tail5d6999.ts.net | Dashboards for all three machines and every pod, logs (Explore → Loki), the 9 lab alert rules. Login: admin, password in Bitwarden / `secrets/grafana.sops.yaml` |
| Prometheus + Alertmanager | no UI on the network: `kubectl -n observability port-forward svc/kps-prometheus 9090:9090` | Metrics, 7 days. Alertmanager notifies no one; it only sends the Watchdog to Kuma every minute |
| Loki + Alloy | through Grafana (`loki.observability.svc.cluster.local:3100`) | Pod logs, k3s/ssh/backup journal and Kubernetes events from both nodes, 7 days |
| ~~rag-starter~~ | parked 2026-12-07 | Demo app; code in `apps/rag-starter/`, manifests in `gitops/optional/` |

Chat models run on the GPUs (Aurora `192.168.68.204`, laptop `100.83.96.0`); embeddings run on
the UM890 CPU; Gemini is the fallback when both GPUs are off.

```
gitops/bootstrap/   Argo CD itself + the root "app of apps" (applied once by hand)
gitops/apps/        one file per service; Argo CD deploys whatever is in here
gitops/manifests/   the Kubernetes files for each service (observability/: Grafana Ingress, pi4 scrape, alert rules)
ansible/            the machines themselves: base, firewall, tailscale, k3s, appliance (pi4), patch.yml
terraform/          tailnet policy + this repo's settings (run only through scripts/tf.sh)
secrets/            encrypted Kubernetes Secrets, loaded by hand (Argo CD does not read this folder)
scripts/            apply-secrets.sh (secrets/ -> cluster), check-lab.sh (is it all working? 89 checks),
                    restore-test.sh, new-*-secret*.sh (make secrets without printing them)
apps/rag-starter/   the starter app (code, tests, Dockerfile) — parked; runs locally only
pitr/               rehearsal of the Postgres restore to a chosen minute; how to make a full copy by hand
lakehouse/          the nightly jobs (jobs/, image ghcr.io/irfa89/lake-jobs), query tools (tools/), restore drill (drill/)
.github/workflows/  lake-jobs (tests, builds and pushes that image), rag-starter build (manual only while parked)
```

## Setup (all commands on the Aurora)

**0. Before you start:** `kubectl get nodes` works on the Aurora, and you have a Gemini API key
from aistudio.google.com (optional; you can add it later).

**1. Unpack and put it on GitHub**

```bash
mkdir -p ~/code && cd ~/code
unzip ~/Downloads/homelab-bootstrap.zip && cd homelab-bootstrap
chmod +x scripts/*.sh
git init -b main && git add . && git commit -m "homelab-bootstrap"
```

On github.com create an **empty public** repo named `homelab-bootstrap` (no README), then:

```bash
git remote add origin git@github.com:irfa89/homelab-bootstrap.git
git push -u origin main
```

Public is fine: every secret in this repo is encrypted, and Argo CD can read it without a password.

**2. Passwords into the cluster**

Put the age key back from Bitwarden (secure note "homelab age key (SOPS)") as
`~/.config/sops/age/keys.txt`, mode 600. `age-keygen -y ~/.config/sops/age/keys.txt` must print the
public key in `.sops.yaml`. Then:

```bash
pre-commit install            # blocks commits with unencrypted secrets
./scripts/apply-secrets.sh
```

**3. Install Argo CD**

```bash
kubectl apply -f gitops/bootstrap/argocd.yaml
kubectl -n argocd get pods -w          # wait until all are Running, then Ctrl-C (2-4 min)
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo
```

Open https://argocd.tail5d6999.ts.net, sign in as `admin` with that password,
then User Info -> Update Password (save it). Then remove the first password:
`kubectl -n argocd delete secret argocd-initial-admin-secret`.

**4. Hand the cluster to Git**

```bash
kubectl apply -f gitops/bootstrap/root-app.yaml
kubectl -n argocd get applications     # run again every minute or so
```

The first sync takes 5-10 minutes. Red errors at the start are normal (for example postgres says
"no matches for kind Cluster" until the operator is up); they retry by themselves. Expect:

- **uptime-kuma**: Kuma itself runs in Docker on pi4 (`ansible/appliance.yml`); this app only holds its
  in-cluster address. Argo CD does not create the EndpointSlice — apply it once by hand:
  `kubectl apply -f gitops/manifests/uptime-kuma/uptime-kuma.yaml -l kubernetes.io/service-name=uptime-kuma`.
- **loki, alloy**: created without auto-sync the first time; sync them once by hand
  (`kubectl -n argocd patch application <app> --type merge -p '{"operation":{"sync":{}}}'`) if they wait.
- **rag-starter**: Degraded until step 7 builds its first image.
- Everything else: **Synced / Healthy**.

**5. Pull the chat model** (if not done yet): `ollama pull qwen3:8b`

**6. Check everything**

```bash
./scripts/check-lab.sh
```

**7. Ship your first app** (rag-starter is parked since 2026-12-07 — local runs below still work)

```bash
cd apps/rag-starter
uv sync && uv run pytest -q
uv run uvicorn app.main:app --reload --port 8000     # local run, uses .env -> um890 services
```

Open http://localhost:8000/docs (VS Code forwards the port), try `/ingest` then `/ask`, and see the
trace in MLflow (https://mlflow.tail5d6999.ts.net -> experiment rag-starter -> Traces).

Ship it: commit and push any change under `apps/rag-starter/`. GitHub Actions tests it, builds
`ghcr.io/irfa89/rag-starter`, and updates the tag in `gitops/manifests/rag-starter/`. Argo CD
deploys it. **Once, after the first build:** github.com -> your profile -> Packages ->
rag-starter -> Package settings -> Change visibility -> Public. Then `git pull` on the Aurora
(the workflow committed to `main`), and `curl http://um890:8081/health`.

## Day-to-day rules

- Change things by editing files here, then `git pull --rebase && git push`. Don't `kubectl edit`
  anything Argo CD manages: it puts it back the way Git says.
- Turn a service off: move its file out of `gitops/apps/`. Postgres and the namespaces are marked
  `Prune=false`, so a mistake in Git never deletes your data.
- Before pushing a change to `litellm` or `rag-starter`, check it renders:
  `kubectl kustomize gitops/manifests/litellm`.
- Change the chat model: `ollama pull <tag>` on the Aurora (and laptop), edit the two
  `ollama_chat/...` lines in `gitops/manifests/litellm/config.yaml`, push.
- Change a secret, such as the Gemini key: `sops secrets/litellm.sops.yaml`,
  `./scripts/apply-secrets.sh --check`, `./scripts/apply-secrets.sh`, then
  `kubectl -n models rollout restart deploy/litellm`. Commit the encrypted file. A Postgres password
  appears twice in its file: on its own and inside the connection URL.
- Argo CD does not restore a deleted Secret: run `./scripts/apply-secrets.sh` again.
- If the age key leaks, make a new key **and** change every password: old encrypted files stay
  readable in this repo's public history.
- Gemini free tier may use your prompts to improve Google's products: keep work and personal
  data on `local-chat`.
- Your Claude Pro plan covers Claude Code, not API calls from your apps.

## Python snippets for your next apps

```python
from langchain_openai import ChatOpenAI, OpenAIEmbeddings
llm = ChatOpenAI(model="local-chat", base_url="https://litellm.tail5d6999.ts.net/v1", api_key=KEY)
emb = OpenAIEmbeddings(model="embed", base_url="https://litellm.tail5d6999.ts.net/v1", api_key=KEY,
                       check_embedding_ctx_length=False)

from langchain_neo4j import Neo4jGraph
graph = Neo4jGraph(url="bolt://um890:7687", username="neo4j", password=NEO4J_PASSWORD)

from qdrant_client import QdrantClient
qdrant = QdrantClient(url="http://um890:6333", api_key=QDRANT_API_KEY)
```

Inside the cluster use the service names instead of `um890`:
`litellm.models.svc.cluster.local:4000`, `pg-rw.data.svc.cluster.local:5432`,
`qdrant.data.svc.cluster.local:6333`, `neo4j.data.svc.cluster.local:7687`,
`mlflow.observability.svc.cluster.local:5000`.

## Backups

Every night, to a restic REST server on pi4 (`/srv/backups/restic`, append-only, Tailscale only):

| Time | What | Runs on | Files |
| --- | --- | --- | --- |
| 03:10 | k3s state: `state.db`, `cred/`, `tls/`, `token` | um890, systemd timer | `ansible/k3s_state_backup.yml` |
| 03:30 | `pg_dump` of every database | CronJob in `data` | `gitops/manifests/backup/` |
| 04:10 | Files of the lakehouse (Garage bucket `lake`; its catalog is in `pg_dump`) | CronJob in `lakehouse` | `gitops/manifests/lake-backup/` |
| 03:50 | Uptime Kuma | pi4, systemd timer | `ansible/appliance.yml` |

Each job has its own repo and passwords, and tells Uptime Kuma when it succeeds; Kuma shows the job down after 26 hours
of silence (no notifications — check Kuma each morning). The runs also show in Grafana → Explore → Loki:
`{job="journal", unit=~"lab-backup.*"}`. Passwords: `secrets/backup.sops.yaml` (CronJob) and `secrets/hosts/backup.sops.yaml` (everything
else), both made once by `scripts/new-backup-secrets.sh`. Don't change a restic password there by hand: the
old backups would no longer open.

Besides that, Postgres sends every change to its own Garage on pi4 (`/srv/backups/garage-pitr`, encrypted, Tailscale only)
about every 5 minutes, plus a full copy at 10:00 UTC. That allows a restore to any minute of the last 14 days
(`gitops/manifests/postgres/pitr.yaml`, `pitr/README.md`). It doesn't replace the nightly dump.

- Test a restore to a chosen minute: `./scripts/pitr-test.sh`
- Test a restore: `./scripts/restore-test.sh`; the lakehouse: `./scripts/lake-drill.sh restore`
- Once a month, remove old backups (keeps 7 daily, 4 weekly, 6 monthly) and verify the rest:
  `ansible-playbook prune_backups.yml -K --check`, then without `--check`.

Not backed up: MLflow artifacts (empty so far), Valkey, Prometheus and Loki data (7 days, disposable), and
Qdrant/Neo4j (parked). Grafana keeps nothing: it is rebuilt from this repo. The Aurora keeps a daily second
copy of every nightly backup (`scripts/aurora-backup-copy.sh`); the PITR store has no second copy.
