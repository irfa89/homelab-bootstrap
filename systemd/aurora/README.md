# Aurora user units

Daily second copy of the pi4 restic repos (k3s, pg, kuma) into `~/backups/restic/<job>`.

Install on a (rebuilt) Aurora:

    cp systemd/aurora/aurora-backup-copy.{service,timer} ~/.config/systemd/user/
    sudo loginctl enable-linger irfa
    systemctl --user daemon-reload
    systemctl --user enable --now aurora-backup-copy.timer

Check: `systemctl --user list-timers aurora-backup-copy.timer` and
`journalctl --user -u aurora-backup-copy -n 20`. Last success per job: `~/backups/restic/.last-success-<job>`.
Restore from this copy: same repo passwords as pi4 (`secrets/hosts/backup.sops.yaml`, Bitwarden).
