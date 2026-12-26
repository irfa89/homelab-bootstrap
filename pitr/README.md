# PITR: restore Postgres to any minute

Nothing in this folder reaches the cluster: Argo CD doesn't read it. Design and steps: project doc 28.

- `store.yaml`, `policies.yaml`: will move to `gitops/manifests/` when PITR goes live (step D)
- `garage.toml`: Garage on pi4 (step B)
- `drill/`, `scripts/pitr-drill.sh`: the rehearsal, a throwaway k3s in Docker on the Aurora
- `scripts/pitr-test.sh`: the restore test. The rehearsal runs the same script as the live cluster
