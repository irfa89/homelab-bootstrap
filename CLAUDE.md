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

## Ansible

- Run from `ansible/`, so that `ansible.cfg` is picked up.
- Keep `become_exe = sudo.ws`: Ubuntu 26.04's default sudo is sudo-rs, whose password prompt
  Ansible doesn't recognise.
- Reboots go through `patch.yml` (drains agents, um890 last). Nothing else may reboot a node.
- SSH keys are pinned in `ansible/roles/base/files/authorized_keys`. Don't use
  `ssh-import-id gh:`. The scripts in `~/code/lab` still do, so re-run the base role after them.

## kubectl

Pinned to `K8S_VERSION` in `~/code/lab/aurora-setup.sh`, which must equal the k3s version on
um890. Bump both together; don't install kubectl from snap or apt.

## Secrets

- Secrets are SOPS-encrypted in `secrets/*.sops.yaml`. Keep them out of `gitops/`: Argo CD would
  apply the ciphertext.
- Never print, `cat`, or commit `~/.config/sops/age/keys.txt`, `~/.lab-secrets.env` or
  `apps/rag-starter/.env`, and never print `sops decrypt` output.
- Never print or commit a `postgresql://` connection string (they contain passwords). That includes
  output from `kubectl get secret -o yaml`, `kubectl exec ... env` and logs.
- `secrets/hosts/` is for Ansible only (backup passwords). Never load it into the cluster.
- `scripts/apply-secrets.sh` loads them into the cluster (the user runs it; preview with `--check`).
  Don't use `kubectl diff` on Secrets. `--check` and `check-lab.sh` output is safe to show.

## Backups

- No real app or data until the backups run nightly and `scripts/restore-test.sh` has passed.
- The REST server on pi4 stays append-only. Only `ansible/prune_backups.yml` removes backups, and the user runs it.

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
