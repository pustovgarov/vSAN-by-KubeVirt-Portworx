#!/usr/bin/env python3
"""Generate Portworx StorageCluster YAML from live, read-only node discovery.

The discovery report is produced by short-lived scanner pods pinned to each
Kubernetes node. No CSV or manually entered device path is used.
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path
from urllib.parse import parse_qsl, urlencode, urlsplit, urlunsplit

import yaml

NODES = ("k8s-01", "k8s-02", "k8s-03")
EXPECTED_NSID = {"system": 1, "data": 2, "metadata": 3}
BY_ID_RE = re.compile(r"^/dev/disk/by-id/nvme-eui\.([0-9a-f]{32})$", re.IGNORECASE)
MIN_METADATA_BYTES = 64_000_000_000


def fail(message: str) -> None:
    raise SystemExit(f"ERROR: {message}")


def load_discovery(path: Path) -> dict[str, dict]:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        fail(f"Cannot read live discovery JSON {path}: {exc}")
    if data.get("schema_version") != 1:
        fail("Live discovery JSON has an unsupported schema_version")
    nodes = data.get("nodes")
    if not isinstance(nodes, dict) or set(nodes) != set(NODES):
        fail(f"Discovery must contain exactly these nodes: {', '.join(NODES)}")

    global_wwns: set[str] = set()
    for node in NODES:
        record = nodes[node]
        if record.get("node") != node:
            fail(f"Discovery node identity mismatch for {node}")
        checks = record.get("checks") or {}
        required_checks = {
            "root_disk_excluded",
            "exactly_three_nvme_disks",
            "data_has_no_partition_filesystem_mount_or_wipefs_signature",
            "metadata_has_no_partition_filesystem_mount_or_wipefs_signature",
            "data_metadata_eui_unique",
            "metadata_minimum_64_gb",
        }
        if not required_checks.issubset(checks) or not all(checks.get(k) is True for k in required_checks):
            fail(f"{node}: one or more live disk safety checks are missing/false: {checks}")

        for role in ("system", "data", "metadata"):
            dev = record.get(role) or {}
            if dev.get("role") != role:
                fail(f"{node}/{role}: role label mismatch")
            if dev.get("namespace_id") != EXPECTED_NSID[role]:
                fail(f"{node}/{role}: expected NVMe namespace ID {EXPECTED_NSID[role]}, found {dev.get('namespace_id')}")
            path = dev.get("by_id")
            match = BY_ID_RE.fullmatch(path or "")
            if not match or match.group(1).lower() != str(dev.get("eui", "")).lower():
                fail(f"{node}/{role}: invalid or inconsistent stable EUI by-id path: {path!r}")
            wwn = str(dev.get("wwn") or "").lower()
            if wwn != f"eui.{match.group(1).lower()}":
                fail(f"{node}/{role}: WWN and EUI path do not match")
            if wwn in global_wwns:
                fail(f"Duplicate EUI across nodes: {wwn}")
            global_wwns.add(wwn)
            if not isinstance(dev.get("size_bytes"), int) or dev["size_bytes"] < MIN_METADATA_BYTES:
                fail(f"{node}/{role}: device is smaller than the 64 GB lab minimum")
            if not str(dev.get("device", "")).startswith("/dev/nvme"):
                fail(f"{node}/{role}: discovered current device path is not an NVMe block device")

        euis = {record[r]["eui"] for r in ("system", "data", "metadata")}
        if len(euis) != 3:
            fail(f"{node}: system/Data/Metadata EUI identities are not unique")
    return nodes


def update_install_source(sc: dict, data_path: str, metadata_path: str) -> None:
    annotations = sc.setdefault("metadata", {}).setdefault("annotations", {})
    source = annotations.get("portworx.io/install-source")
    if not isinstance(source, str) or not source.startswith("https://"):
        return
    parts = urlsplit(source)
    params = parse_qsl(parts.query, keep_blank_values=True)
    updated = []
    seen_s = seen_md = False
    for key, value in params:
        if key == "s":
            updated.append((key, f'"{data_path}"'))
            seen_s = True
        elif key == "md":
            updated.append((key, metadata_path))
            seen_md = True
        else:
            updated.append((key, value))
    if not seen_s:
        updated.append(("s", f'"{data_path}"'))
    if not seen_md:
        updated.append(("md", metadata_path))
    annotations["portworx.io/install-source"] = urlunsplit(
        (parts.scheme, parts.netloc, parts.path, urlencode(updated), parts.fragment)
    )


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--template", required=True, type=Path)
    parser.add_argument("--discovery-json", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()

    discovered = load_discovery(args.discovery_json)
    with args.template.open(encoding="utf-8") as handle:
        docs = [doc for doc in yaml.safe_load_all(handle) if doc]
    sc = next((doc for doc in docs if doc.get("kind") == "StorageCluster"), None)
    if sc is None:
        fail("Central template has no kind: StorageCluster")

    meta = sc.setdefault("metadata", {})
    if meta.get("namespace") != "portworx":
        fail("Central template namespace must be portworx")
    annotations = meta.setdefault("annotations", {})
    required_annotations = {
        "portworx.io/run-on-master": "true",
        "portworx.io/pvc-controller-port": "10261",
        "portworx.io/pvc-controller-secure-port": "10262",
    }
    for key, value in required_annotations.items():
        annotations[key] = value

    spec = sc.setdefault("spec", {})
    if spec.get("image") != "docker.io/portworx/oci-monitor:3.7.2":
        fail(f"Central template image is not the expected Portworx 3.7.2 image: {spec.get('image')!r}")
    kvdb = spec.get("kvdb", {})
    if kvdb.get("internal") is not True or kvdb.get("enableTLS") is not True:
        fail("Central template must retain built-in etcd and TLS KVDB")
    network = spec.get("network", {})
    if network.get("dataInterface") != "bond-storage" or network.get("mgmtInterface") != "bond-lan":
        fail("Central template network interfaces must be bond-storage / bond-lan")
    for section, key in (("stork", "enabled"), ("autopilot", "enabled"), ("csi", "enabled")):
        if spec.get(section, {}).get(key) is not True:
            fail(f"Central template must retain {section}.{key}=true")
    monitoring = spec.get("monitoring", {})
    if monitoring.get("telemetry", {}).get("enabled") is not True or monitoring.get("prometheus", {}).get("enabled") is not True:
        fail("Central template must retain Telemetry and Portworx Managed Prometheus")
    if spec.get("certManager", {}).get("enabled") is not True:
        fail("Central template must retain certManager.enabled=true")
    if "-T px-storev2" not in str(annotations.get("portworx.io/misc-args", "")):
        fail("Central template must retain PX-StoreV2 misc args")

    global_storage = spec.setdefault("storage", {})
    global_storage["devices"] = []
    global_storage["useAll"] = False
    global_storage["forceUseDisks"] = False

    existing_nodes = {
        entry.get("selector", {}).get("nodeName"): entry
        for entry in spec.get("nodes", [])
        if isinstance(entry, dict)
    }
    new_nodes = []
    for node in NODES:
        data_path = discovered[node]["data"]["by_id"]
        metadata_path = discovered[node]["metadata"]["by_id"]
        entry = existing_nodes.get(node, {})
        entry["selector"] = {"nodeName": node}
        storage = entry.setdefault("storage", {})
        storage["devices"] = [data_path]
        storage["systemMetadataDevice"] = metadata_path
        new_nodes.append(entry)
    spec["nodes"] = new_nodes

    update_install_source(sc, discovered["k8s-01"]["data"]["by_id"], discovered["k8s-01"]["metadata"]["by_id"])

    args.output.parent.mkdir(parents=True, exist_ok=True)
    with args.output.open("w", encoding="utf-8") as handle:
        handle.write("# GENERATED from the retained Portworx Central 3.7.2 spec template.\n")
        handle.write("# Per-node EUI devices were discovered live by temporary read-only scanner pods on all three nodes.\n")
        handle.write("# No CSV or manually entered device path was used. forceUseDisks is explicitly false.\n")
        yaml.safe_dump_all(docs, handle, sort_keys=False, explicit_start=False, allow_unicode=True)

    print(f"Generated StorageCluster: {args.output}")
    print("Automatic disk role rule: root filesystem ancestry -> SYSTEM/NSID 1; NSID 2 -> DATA; NSID 3 -> PX-StoreV2 METADATA.")
    for node in NODES:
        rec = discovered[node]
        print(
            f"{node}: SYSTEM {rec['system']['device']} [{rec['system']['by_id']}] | "
            f"DATA {rec['data']['device']} [{rec['data']['by_id']}] | "
            f"METADATA {rec['metadata']['device']} [{rec['metadata']['by_id']}]"
        )
    print("All six Portworx devices passed live checks: unmounted, no partitions, no filesystem/wipefs signatures, unique EUI.")
    print("No block devices were modified by discovery or generation.")


if __name__ == "__main__":
    try:
        main()
    except (OSError, yaml.YAMLError) as exc:
        fail(str(exc))
