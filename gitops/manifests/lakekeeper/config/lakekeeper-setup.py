"""Make the warehouse "lake" in Lakekeeper. Runs after every sync; safe to repeat. Prints no secrets."""
import json
import os
import sys
import time
import urllib.error
import urllib.request

BASE = os.environ["LAKEKEEPER_URL"]


def call(method, path, body=None):
    req = urllib.request.Request(BASE + path, method=method, headers={"Content-Type": "application/json"},
                                 data=None if body is None else json.dumps(body).encode())
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return r.status, r.read().decode()
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()


# NetworkPolicy rules learn this pod's IP a moment after it starts, so the first tries can fail.
for _ in range(30):
    try:
        if call("GET", "/health")[0] == 200:
            break
    except OSError:
        pass
    time.sleep(2)
else:
    sys.exit("Lakekeeper does not answer after 1 minute")

# The first call on an empty catalog; later ones are refused, which is fine: the next call decides.
print("bootstrap:", call("POST", "/management/v1/bootstrap", {"accept-terms-of-use": True})[0])

code, text = call("GET", "/management/v1/warehouse")
if code != 200:
    sys.exit(f"cannot list warehouses: {code}")
if any(w["name"] == "lake" for w in json.loads(text)["warehouses"]):
    print("warehouse lake: already there")
    sys.exit()

# Garage can't issue temporary keys, so Lakekeeper hands out none (doc 23 §5.3): clients use their own key.
code, text = call("POST", "/management/v1/warehouse", {
    "warehouse-name": "lake",
    "delete-profile": {"type": "hard"},
    "storage-credential": {"type": "s3", "credential-type": "access-key",
                           "aws-access-key-id": os.environ["LAKEKEEPER_KEY_ID"],
                           "aws-secret-access-key": os.environ["LAKEKEEPER_SECRET_KEY"]},
    "storage-profile": {"type": "s3", "flavor": "s3-compat", "bucket": "lake", "region": "garage",
                        "endpoint": os.environ["GARAGE_URL"], "path-style-access": True,
                        "sts-enabled": False, "remote-signing-enabled": False},
})
if code >= 300:
    sys.exit(f"warehouse lake not created: {code} {text[:500]}")
print("warehouse lake: created")
