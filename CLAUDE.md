# homelab-bootstrap

k3s home lab. `gitops/` is deployed by Argo CD from `main` (a push is a deploy); `ansible/`
configures the machines. This repo is **public**.

## Hosts

| Name | LAN IP | Role |
| --- | --- | --- |
| um890 | 192.168.68.201 | k3s server; runs Postgres and most services |
| inspiron | 192.168.68.202 | k3s agent (amd64) |
| pi4 | 192.168.68.203 | k3s agent (arm64, tainted `lab/arch=arm64:NoSchedule`); Uptime Kuma, `/srv/backups` |
| aurora | 192.168.68.204 | Control node: Ansible, kubectl, Claude Code, GPU/Ollama. Not in the cluster |

- Reach every host by name (`ssh um890`) via Tailscale MagicDNS, user `irfa`. Don't hardcode IPs
  in new Ansible code.
- Ansible manages aurora over a local connection.
- Machine setup scripts live outside this repo, in `~/code/lab`.

## Rule for every change to a machine or the cluster

1. Claude prepares the change and gives the preview command (`--check --diff`).
2. The user reviews the preview and approves.
3. **The user** runs the apply, with `-K`. Claude never applies and never handles the sudo password.
4. Claude verifies with `./scripts/check-lab.sh`: it must end in `0 FAIL` (the exit code is
   always 0, so read the last line).

- Try a new role on inspiron first, then pi4, then um890.
- Don't commit or push until the user says so.
- Don't `kubectl edit/apply` what Argo CD manages; change Git instead.
- Live status is the project doc `lab/17-execution-plan.md` (not in this repo). End each session
  with a short "For doc 17" note for the user.

## SSH

- `ansible/roles/base/files/authorized_keys` is the pinned list: aurora and irfa89-windows. A key
  added on GitHub does not grant access.
- Never use `ssh-import-id` on the nodes. The old scripts in `~/code/lab` still do, so re-run
  `base.yml` after them.
- Root login is off everywhere.

## Ansible

- Run from `ansible/`, so that `ansible.cfg` is picked up.
- Keep `become_exe = sudo.ws`: Ubuntu 26.04's default sudo is sudo-rs, whose password prompt
  Ansible doesn't recognise.
- `-K` sends one sudo password to all hosts.
- Reboots go through `patch.yml` (drains agents, um890 last). Nothing else may reboot a node.
  Never run it unless `check-lab.sh` shows `0 FAIL`.
- needrestart must never restart k3s: keep `90-lab-k3s.conf` (base role), and set
  `NEEDRESTART_MODE: l` on tasks that install packages.
- Tasks delegated to localhost must use `inventory_hostname`, not `ansible_host` or
  `ansible_connection`: those can be localhost's.

## kubectl and Uptime Kuma

kubectl talks to `https://um890:6443` over Tailscale. UIs (laptop + Aurora only, `tag:lab-ui:443`):
`https://{kuma,mlflow,litellm,argocd,grafana,airflow,home}.tail5d6999.ts.net`. Nothing is served on the LAN: Traefik is off and there is no
LoadBalancer Service.

kubectl is pinned to `K8S_VERSION` in `~/code/lab/aurora-setup.sh`, which must equal the k3s
version on um890. Bump both together; don't install kubectl from snap or apt.

## Secrets

- SOPS + age only: `secrets/*.sops.yaml`. `~/.lab-secrets.env` and `make-secrets.sh` are gone.
- Keep the encrypted files out of `gitops/`: Argo CD would apply the ciphertext.
- Never print, `cat`, or commit `~/.config/sops/age/keys.txt` or `apps/rag-starter/.env`, and never
  print `sops decrypt` output.
- Never print or commit a Kuma push URL or a `postgresql://` string (they contain a token or
  password). That includes output from `kubectl get secret -o yaml`, `kubectl exec ... env` and logs.
- `secrets/hosts/` is for Ansible only (backup passwords). Never load it into the cluster.
- To change a secret: `sops <file>` → `scripts/apply-secrets.sh --check` → `scripts/apply-secrets.sh`
  (the user runs it) → restart whatever uses the secret → commit.
- Don't use `kubectl diff` on Secrets. `--check` and `check-lab.sh` output is safe to show.

## Backups

- No real app or data until the backups run nightly and `scripts/restore-test.sh` has passed.
- The REST server on pi4 stays append-only. Only `ansible/prune_backups.yml` removes backups, and the user runs it.
- PITR: never create the secrets in `secrets/pitr.sops.yaml` again; a new `SSE_KEY` makes the existing files unreadable. That key
  must never reach pi4. A Postgres rebuilt from the archive writes to a new folder (`serverName`), never to the old one.
- Adding or removing `plugins` in `gitops/manifests/postgres/postgres.yaml` restarts Postgres.

## Pods

Every pod in `apps` (PSA `restricted` is enforced) needs these five settings on each container,
init containers included:

```yaml
securityContext:
  runAsNonRoot: true
  runAsUser: 1000                  # any non-zero UID the image works with
  allowPrivilegeEscalation: false
  capabilities: {drop: [ALL]}
  seccompProfile: {type: RuntimeDefault}
```

plus the AppArmor profile on the pod (installed on the nodes by the `apparmor_lab` role):

```yaml
securityContext:
  appArmorProfile: {type: Localhost, localhostProfile: lab-container}
```

Never use `Unconfined`. Also set a `lab-*` priorityClassName and memory requests/limits: each
namespace has a quota and a LimitRange (`gitops/manifests/namespaces/guardrails.yaml`).
