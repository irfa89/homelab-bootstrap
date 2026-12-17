"""Remove old table versions and the files only they used.

PyIceberg forgets old versions but leaves their files behind, so this does both:
  1. expire versions older than --keep-days. The current version and tagged ones always stay.
  2. delete files that no remaining version uses, if they are also older than --keep-days.

Nothing is changed without --apply.
  python cleanup.py lake.gold.service_health_daily --keep-days 7 [--apply]
Run it when nothing is writing to the table.
"""
import argparse
import os
from datetime import datetime, timedelta, timezone

from pyarrow import fs
from pyiceberg.catalog.rest import RestCatalog


def catalog():
    e = os.environ
    return RestCatalog("lake", uri=e["CATALOG_URL"], warehouse="lake", **{
        "s3.endpoint": "http://" + e["S3_ENDPOINT"], "s3.access-key-id": e["S3_KEY"],
        "s3.secret-access-key": e["S3_SECRET"], "s3.region": "garage"})


def load(name):
    return catalog().load_table(name.removeprefix("lake."))


def storage():
    e = os.environ
    return fs.S3FileSystem(access_key=e["S3_KEY"], secret_key=e["S3_SECRET"], region="garage",
                           endpoint_override=e["S3_ENDPOINT"], scheme="http")


def key(path):
    return path.split("://", 1)[1]


def used_files(table):
    """Every file any remaining version needs. An error here must stop the cleanup."""
    md = table.metadata
    used = {table.metadata_location, *(m.metadata_file for m in md.metadata_log)}
    used |= {s.statistics_path for s in [*md.statistics, *md.partition_statistics]}
    seen = set()
    for snap in md.snapshots:
        used.add(snap.manifest_list)
        for manifest in snap.manifests(table.io):
            if manifest.manifest_path in seen:
                continue
            seen.add(manifest.manifest_path)
            used.add(manifest.manifest_path)
            used |= {e.data_file.file_path for e in manifest.fetch_manifest_entry(table.io, discard_deleted=False)}
    return {key(p) for p in used}


def cleanup(name, keep_days, apply=False):
    cutoff = datetime.now(timezone.utc) - timedelta(days=keep_days)
    table = load(name)
    protected = {r.snapshot_id for r in table.metadata.refs.values()}
    old = [s.snapshot_id for s in table.metadata.snapshots
           if s.snapshot_id not in protected and s.timestamp_ms < cutoff.timestamp() * 1000]
    if apply and old:
        table.maintenance.expire_snapshots().by_ids(old).commit()
        table = load(name)
        if {s.snapshot_id for s in table.metadata.snapshots} & set(old):
            raise RuntimeError("the catalog still lists expired versions; no files were deleted")

    root = key(table.location()).rstrip("/") + "/"
    s3, used = storage(), used_files(table)
    found = [f for f in s3.get_file_info(fs.FileSelector(root, recursive=True)) if f.type == fs.FileType.File]
    missing = used - {f.path for f in found}
    # Old metadata files may already be gone; anything else missing means something is wrong.
    if any(not p.endswith(".metadata.json") for p in missing):
        raise RuntimeError(f"{len(missing)} files in use were not found under {root}; nothing was deleted")
    unused = [f for f in found if f.path not in used and f.mtime < cutoff]
    if apply:
        for f in unused:
            s3.delete_file(f.path)
    result = {"versions_expired": len(old), "versions_left": len(table.metadata.snapshots) - (0 if apply else len(old)),
              "files_unused": len(unused), "files_total": len(found), "bytes_unused": sum(f.size for f in unused)}
    print(f"{name}: {'removed' if apply else 'DRY RUN, would remove'} {len(old)} versions"
          f"{'' if apply or not old else ' (and then the files only they use)'}, {len(unused)} unused files "
          f"({result['bytes_unused'] / 1024:.0f} KiB) of {len(found)}; {result['versions_left']} versions left", flush=True)
    return result


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("table")
    p.add_argument("--keep-days", type=float, default=7)
    p.add_argument("--apply", action="store_true")
    a = p.parse_args()
    if a.keep_days < 1:
        p.error("--keep-days must be at least 1")
    cleanup(a.table, a.keep_days, a.apply)
