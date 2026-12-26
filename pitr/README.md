# PITR: restore Postgres to any minute

Live parts: `gitops/manifests/postgres/pitr.yaml` (store, nightly full copy), `plugins` in `postgres.yaml`, policies in
`network-policies/data.yaml`, rules in `observability/lab-rules.yaml`. Argo CD doesn't read this folder. Design: project doc 28.
Garage on pi4 (step B) is in `ansible/roles/appliance` (`garage.yml`); its secrets come from `scripts/new-pitr-secrets.sh`.

- `garage.toml`: Garage in the rehearsal. pi4 uses the same settings, from `ansible/roles/appliance/templates/garage.toml.j2`
- `drill/`, `scripts/pitr-drill.sh`: the rehearsal, a throwaway k3s in Docker on the Aurora
- `scripts/pitr-test.sh`: the restore test. The rehearsal runs the same script as the live cluster

A full copy right now (the first one after switching PITR on, or before something risky):

```bash
kubectl create -f - <<'EOF'
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata: {generateName: pg-manual-, namespace: data}
spec:
  cluster: {name: pg}
  method: plugin
  pluginConfiguration: {name: barman-cloud.cloudnative-pg.io}
EOF
kubectl -n data get backups.postgresql.cnpg.io -w      # until "completed", then Ctrl+C
```
