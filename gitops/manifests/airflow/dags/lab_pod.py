"""One way to start a task's pod, with the lab's rules built in (CLAUDE.md, "Pods").

Every task runs in its own pod in the namespace "batch" and is gone afterwards. Airflow itself only waits for it,
so a heavy job can't take memory from the scheduler.
"""
from airflow.providers.cncf.kubernetes.operators.pod import KubernetesPodOperator


def lab_pod(task_id, image, command, *, memory="256Mi", memory_limit=None, cpu_limit="1", env=None, secrets=(),
            uid=1000, **kwargs):
    """command is a list. memory is reserved; memory_limit (default: the same) and cpu_limit are hard limits.

    secrets: names of Secrets in "batch"; every key in them becomes an environment variable of the pod.
    """
    return KubernetesPodOperator(
        task_id=task_id,
        name=task_id.replace("_", "-"),
        namespace="batch",
        kubernetes_conn_id=None,
        in_cluster=True,
        get_logs=True,
        log_events_on_failure=True,
        do_xcom_push=False,
        on_finish_action="delete_pod",
        startup_timeout_seconds=600,      # a first image download takes a while
        pod_template_dict={
            "apiVersion": "v1",
            "kind": "Pod",
            "metadata": {"labels": {"lab/job": task_id.replace("_", "-")}},
            "spec": {
                "restartPolicy": "Never",
                "priorityClassName": "lab-batch",
                "automountServiceAccountToken": False,
                "enableServiceLinks": False,
                "nodeSelector": {"lab/tier": "main"},
                "securityContext": {
                    "appArmorProfile": {"type": "Localhost", "localhostProfile": "lab-container"},
                    "fsGroup": uid,
                },
                "containers": [{
                    "name": "base",
                    "image": image,
                    "command": command,
                    "env": [{"name": k, "value": str(v)} for k, v in (env or {}).items()],
                    "envFrom": [{"secretRef": {"name": s}} for s in secrets],
                    "securityContext": {
                        "runAsNonRoot": True,
                        "runAsUser": uid,
                        "runAsGroup": uid,
                        "allowPrivilegeEscalation": False,
                        "readOnlyRootFilesystem": True,
                        "capabilities": {"drop": ["ALL"]},
                        "seccompProfile": {"type": "RuntimeDefault"},
                    },
                    "resources": {
                        "requests": {"memory": memory, "cpu": "50m"},
                        "limits": {"memory": memory_limit or memory, "cpu": cpu_limit},
                    },
                    "volumeMounts": [{"name": "tmp", "mountPath": "/tmp"}],
                }],
                "volumes": [{"name": "tmp", "emptyDir": {"sizeLimit": "1Gi"}}],
            },
        },
        **kwargs,
    )
