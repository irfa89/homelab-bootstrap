"""Make the bucket and the keys in Garage. Runs after every sync; safe to repeat. Prints no secrets.

One key per user of the lake, so each can be limited or replaced alone:
  lakekeeper  read + write   the catalog (writes metadata, deletes files of dropped tables)
  writer      read + write   the nightly jobs (doc 23 step 3) and the test row
  reader      read           queries from the Aurora, later opsai
  backup      read           the nightly copy to pi4
"""
import json
import os
import sys
import time
import urllib.error
import urllib.request

ADMIN = os.environ["GARAGE_ADMIN_URL"]
TOKEN = os.environ["GARAGE_ADMIN_TOKEN"]
BUCKET = "lake"
KEYS = {"lakekeeper": True, "writer": True, "reader": False, "backup": False}  # name: may write


def call(method, path, body=None):
    req = urllib.request.Request(ADMIN + path, method=method,
                                 data=None if body is None else json.dumps(body).encode(),
                                 headers={"Authorization": f"Bearer {TOKEN}", "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            return r.status, json.loads(r.read() or "null")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()


# NetworkPolicy rules learn this pod's IP a moment after it starts, so the first tries can fail.
for _ in range(30):
    try:
        code, health = call("GET", "/v2/GetClusterHealth")
        if code == 200 and health["status"] == "healthy":
            break
    except OSError:
        pass
    time.sleep(2)
else:
    sys.exit("Garage is not healthy after 1 minute")

code, bucket = call("GET", f"/v2/GetBucketInfo?globalAlias={BUCKET}")
if code == 404:
    code, bucket = call("POST", "/v2/CreateBucket", {"globalAlias": BUCKET})
    print(f"bucket {BUCKET}: created")
if code != 200:
    sys.exit(f"bucket {BUCKET}: {code}")

for name, may_write in KEYS.items():
    key_id = os.environ[f"{name.upper()}_KEY_ID"]
    code, _ = call("GET", f"/v2/GetKeyInfo?id={key_id}")
    if code == 404:
        code, _ = call("POST", "/v2/ImportKey", {"accessKeyId": key_id, "name": name,
                                                  "secretAccessKey": os.environ[f"{name.upper()}_SECRET_KEY"]})
    if code != 200:
        sys.exit(f"key {name}: {code}")
    grant = {"bucketId": bucket["id"], "accessKeyId": key_id}
    allow = {"read": True, "write": may_write, "owner": False}
    code, _ = call("POST", "/v2/AllowBucketKey", {**grant, "permissions": allow})
    # Allow only adds rights, so also take away what the key must not have.
    code2, _ = call("POST", "/v2/DenyBucketKey", {**grant, "permissions": {k: not v for k, v in allow.items()}})
    if code != 200 or code2 != 200:
        sys.exit(f"rights of {name}: {code} {code2}")
    print(f"key {name}: {'read + write' if may_write else 'read only'}")
