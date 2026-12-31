#!/usr/bin/env python3
"""Read-only per-node NVMe discovery for the Klever Portworx lab.

This script runs inside a short-lived privileged Kubernetes pod because the
container runtime's default seccomp/device policy may block read-only probing
of host block devices. The host root, /dev, /proc, and /sys are mounted
read-only under /host; host utilities are invoked through chroot. The scanner
only invokes read-only inspection commands (including wipefs --no-act) and
never writes to a block device. The pod has no hostPID, hostNetwork, or API token.
"""
from __future__ import annotations

import json
import os
import re
import stat
import subprocess
import shutil
import sys
from pathlib import Path
from typing import Any

EXPECTED_NODE = os.environ.get("EXPECTED_NODE", "").strip()
SCHEDULED_NODE = os.environ.get("K8S_NODE_NAME", "").strip()
MIN_METADATA_BYTES = 64_000_000_000  # Portworx documentation minimum: 64 GB.
EUI_RE = re.compile(r"^eui\.([0-9a-f]{32})$", re.IGNORECASE)


def fail(message: str) -> None:
    raise SystemExit(f"DISK_SCAN_ERROR: {message}")


def host_run(*args: str) -> str:
    """Run a read-only command from the host root filesystem."""
    command = ["chroot", "/host", *args]
    result = subprocess.run(command, text=True, capture_output=True, check=False)
    if result.returncode != 0:
        fail(
            f"host command failed ({result.returncode}): {' '.join(args)}; "
            f"stderr={result.stderr.strip()}"
        )
    return result.stdout.strip()


def flatten_lsblk(node: dict[str, Any]) -> list[dict[str, Any]]:
    result = [node]
    for child in node.get("children") or []:
        result.extend(flatten_lsblk(child))
    return result


def get_nsid(kname: str) -> int:
    path = Path("/host/sys/class/block") / kname / "nsid"
    if not path.is_file():
        fail(f"NVMe namespace id is not exposed in sysfs for {kname}: {path}")
    try:
        value = int(path.read_text(encoding="ascii").strip(), 0)
    except (OSError, ValueError) as exc:
        fail(f"Cannot read NVMe namespace id for {kname}: {exc}")
    if value <= 0:
        fail(f"Invalid NVMe namespace id for {kname}: {value}")
    return value


def check_clean_unmounted_disk(disk: dict[str, Any]) -> None:
    path = str(disk.get("path") or "")
    kname = Path(str(disk.get("kname") or path)).name
    tree_raw = host_run(
        "/usr/bin/lsblk", "--json", "--bytes", "--paths", "--tree",
        "--output", "PATH,KNAME,TYPE,FSTYPE,MOUNTPOINTS", path,
    )
    tree_doc = json.loads(tree_raw)
    roots = tree_doc.get("blockdevices") or []
    if len(roots) != 1:
        fail(f"Cannot inspect block-device tree for {path}")
    tree = flatten_lsblk(roots[0])
    if len(tree) != 1:
        children = [str(x.get("path") or x.get("kname")) for x in tree[1:]]
        fail(f"{path} has child block devices/partitions: {children}")

    filesystems = [str(x.get("fstype")) for x in tree if x.get("fstype")]
    mountpoints = [
        str(mount)
        for item in tree
        for mount in (item.get("mountpoints") or [])
        if mount
    ]
    if filesystems:
        fail(f"{path} has filesystem signatures reported by lsblk: {filesystems}")
    if mountpoints:
        fail(f"{path} or its children are mounted: {mountpoints}")

    wipefs_types = host_run(
        "/usr/sbin/wipefs", "--no-act", "--noheadings", "--output", "TYPE", path
    )
    if wipefs_types.strip():
        fail(f"{path} has wipefs signatures: {wipefs_types.strip()}")

    holders_dir = Path("/host/sys/class/block") / kname / "holders"
    if holders_dir.exists():
        holders = sorted(item.name for item in holders_dir.iterdir())
        if holders:
            fail(f"{path} is held by device-mapper/RAID holders: {holders}")


def make_device_record(disk: dict[str, Any], role: str) -> dict[str, Any]:
    path = str(disk.get("path") or "")
    kname = Path(str(disk.get("kname") or path)).name
    wwn = str(disk.get("wwn") or "").strip().lower()
    match = EUI_RE.fullmatch(wwn)
    if not match:
        fail(f"{path} does not expose a supported EUI WWN (lsblk WWN={wwn!r})")
    eui = match.group(1).lower()
    by_id = f"/dev/disk/by-id/nvme-eui.{eui}"
    host_link = Path("/host") / by_id.lstrip("/")
    if not host_link.is_symlink():
        fail(f"Stable EUI symlink does not exist on host: {by_id}")
    resolved_link = os.path.realpath(host_link)
    expected_target = os.path.realpath(Path("/host") / path.lstrip("/"))
    if resolved_link != expected_target:
        fail(f"EUI symlink mismatch: {by_id} -> {resolved_link}, expected {expected_target}")
    if not stat.S_ISBLK(os.stat(host_link).st_mode):
        fail(f"EUI path is not a block device: {by_id}")

    size_bytes = int(disk.get("size") or 0)
    if size_bytes < MIN_METADATA_BYTES:
        fail(f"{path} is too small for Portworx system metadata (size={size_bytes} bytes; minimum 64 GB)")

    return {
        "role": role,
        "device": path,
        "by_id": by_id,
        "eui": eui,
        "wwn": wwn,
        "namespace_id": get_nsid(kname),
        "size_bytes": size_bytes,
        "model": disk.get("model"),
        "serial": disk.get("serial"),
    }


def parse_root_source_from_mountinfo(mountinfo_text: str) -> str:
    """Parse the root filesystem source from a mountinfo document."""
    roots: list[tuple[str, str]] = []
    for line in mountinfo_text.splitlines():
        fields = line.split()
        try:
            separator = fields.index("-")
        except ValueError:
            continue
        if len(fields) <= separator + 2 or len(fields) < 5 or fields[4] != "/":
            continue
        # mountinfo escapes whitespace and special characters as octal sequences.
        source = re.sub(r"\\([0-7]{3})", lambda m: chr(int(m.group(1), 8)), fields[separator + 2])
        roots.append((fields[2], source))

    block_sources = [source for _, source in roots if source.startswith("/dev/")]
    if len(block_sources) != 1:
        fail(f"Expected exactly one host root mount backed by /dev; found {roots!r}")
    return block_sources[0]


def root_source_from_host_mountinfo() -> str:
    """Read PID 1's host mount namespace to identify the real host root source.

    A chroot does not enter the host mount namespace; therefore running
    findmnt / inside chroot can accidentally report the scanner container's
    root filesystem. The host /proc is mounted read-only at /host/proc.
    """
    mountinfo = Path("/host/proc/1/mountinfo")
    try:
        document = mountinfo.read_text(encoding="utf-8")
    except OSError as exc:
        fail(f"Cannot read host PID 1 mountinfo at {mountinfo}: {exc}")
    return parse_root_source_from_mountinfo(document)


def main() -> None:
    if EXPECTED_NODE not in {"k8s-01", "k8s-02", "k8s-03"}:
        fail(f"Unexpected EXPECTED_NODE value: {EXPECTED_NODE!r}")
    if SCHEDULED_NODE != EXPECTED_NODE:
        fail(f"Scanner expected node {EXPECTED_NODE!r}, but Kubernetes downward API reports {SCHEDULED_NODE!r}")
    if shutil.which("chroot") is None:
        fail("The scanner image does not contain chroot (coreutils); cannot inspect host block devices safely")

    root_source = root_source_from_host_mountinfo()

    root_chain = host_run(
        "/usr/bin/lsblk", "--inverse", "--noheadings", "--raw", "--paths",
        "--output", "PATH,TYPE", root_source,
    )
    root_disks = [
        fields[0] for line in root_chain.splitlines()
        if len(fields := line.split()) >= 2 and fields[1] == "disk"
    ]
    root_disks = list(dict.fromkeys(root_disks))
    if len(root_disks) != 1:
        fail(f"Expected exactly one physical root disk; root source={root_source}; ancestry={root_chain!r}")
    root_disk_path = root_disks[0]

    raw = host_run(
        "/usr/bin/lsblk", "--json", "--bytes", "--nodeps", "--paths",
        "--output", "PATH,KNAME,TYPE,TRAN,SIZE,MODEL,SERIAL,WWN",
    )
    inventory = json.loads(raw)
    nvme_disks = [
        d for d in (inventory.get("blockdevices") or [])
        if d.get("type") == "disk" and str(d.get("tran") or "").lower() == "nvme"
    ]
    if len(nvme_disks) != 3:
        found = [d.get("path") for d in nvme_disks]
        fail(f"Expected exactly three NVMe disks on {EXPECTED_NODE}; found {len(nvme_disks)}: {found}")

    by_path = {str(d.get("path")): d for d in nvme_disks}
    if root_disk_path not in by_path:
        fail(f"Root disk {root_disk_path} is not among the three NVMe disks: {list(by_path)}")
    root_record = make_device_record(by_path[root_disk_path], "system")
    if root_record["namespace_id"] != 1:
        fail(f"System/root NVMe disk must have namespace ID 1 in this VMware lab; found {root_record['namespace_id']}")

    candidates = [d for d in nvme_disks if str(d.get("path")) != root_disk_path]
    if len(candidates) != 2:
        fail(f"Expected exactly two non-root NVMe disks on {EXPECTED_NODE}; found {len(candidates)}")

    candidate_records: list[tuple[int, dict[str, Any]]] = []
    for disk in candidates:
        check_clean_unmounted_disk(disk)
        candidate_records.append((get_nsid(Path(str(disk.get("kname") or disk.get("path"))).name), disk))
    candidate_records.sort(key=lambda item: item[0])
    candidate_nsids = [nsid for nsid, _ in candidate_records]
    if candidate_nsids != [2, 3]:
        fail(f"Expected non-root NVMe namespace IDs [2, 3] for this VMware lab; found {candidate_nsids}")

    # Fixed lab convention validated against all three actual VM inventories:
    # NVMe NSID 2 = Data, NSID 3 = dedicated PX-StoreV2 system metadata.
    data_record = make_device_record(candidate_records[0][1], "data")
    metadata_record = make_device_record(candidate_records[1][1], "metadata")
    if data_record["eui"] == metadata_record["eui"] or root_record["eui"] in {data_record["eui"], metadata_record["eui"]}:
        fail("System, Data, and Metadata EUI identities are not unique")

    result = {
        "node": EXPECTED_NODE,
        "root_source": root_source,
        "system": root_record,
        "data": data_record,
        "metadata": metadata_record,
        "selection_rule": "root filesystem ancestry -> system NSID 1; NSID 2 -> Data; NSID 3 -> PX-StoreV2 systemMetadataDevice",
        "checks": {
            "root_disk_excluded": True,
            "exactly_three_nvme_disks": True,
            "data_has_no_partition_filesystem_mount_or_wipefs_signature": True,
            "metadata_has_no_partition_filesystem_mount_or_wipefs_signature": True,
            "data_metadata_eui_unique": True,
            "metadata_minimum_64_gb": metadata_record["size_bytes"] >= MIN_METADATA_BYTES,
        },
    }
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    try:
        main()
    except SystemExit:
        raise
    except Exception as exc:  # Fail closed on any unexpected inspection error.
        fail(f"unexpected scanner error: {type(exc).__name__}: {exc}")
